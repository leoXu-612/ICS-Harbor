import Darwin
import Foundation
import os

final class StorageMaintenance: Sendable {
    enum Directory: String, CaseIterable, Sendable {
        case cache = "Cache"
        case logs = "Logs"
        case launchRequests = "LaunchRequests"
        case testReports = "TestReports"
    }

    struct Protection: Sendable {
        let taskIDs: Set<UUID>
        let requestNames: Set<String>

        /// `requestNames` contains immediate children of LaunchRequests, including bundle names.
        init(taskIDs: Set<UUID> = [], requestNames: Set<String> = []) {
            self.taskIDs = taskIDs
            self.requestNames = Set(requestNames.map { $0.lowercased() })
        }

        fileprivate func includes(_ name: String, in directory: Directory) -> Bool {
            guard directory == .logs || directory == .launchRequests else { return false }
            if directory == .launchRequests, requestNames.contains(name.lowercased()) { return true }
            let stem = name.prefix { $0 != "." }
            let identifier = directory == .launchRequests && stem.hasPrefix("Display-")
                ? stem.dropFirst("Display-".count) : stem
            return UUID(uuidString: String(identifier)).map(taskIDs.contains) ?? false
        }
    }

    enum CacheError: LocalizedError {
        case inUse, clearing

        var errorDescription: String? {
            switch self {
            case .inUse: return "缓存正在使用，请等待相关任务结束后再清理。"
            case .clearing: return "正在清理缓存，请稍后再使用缓存。"
            }
        }
    }

    final class CacheUse: Sendable {
        private let release: @Sendable () -> Void

        fileprivate init(release: @escaping @Sendable () -> Void) { self.release = release }

        deinit { release() }
    }

    private struct CacheAccess: Sendable {
        var users = 0
        var isClearing = false
    }

    private static let worker = DispatchQueue(label: "local.harbor.storage-maintenance", qos: .utility)
    private let root: URL
    private let cacheAccess = OSAllocatedUnfairLock(initialState: CacheAccess())

    init(root: URL) { self.root = root }

    /// Retain the lease through the last cache consumer, including any child of the provisioner.
    func acquireCacheUse() throws -> CacheUse {
        try cacheAccess.withLock { access in
            guard !access.isClearing else { throw CacheError.clearing }
            access.users += 1
        }
        return CacheUse { [self] in cacheAccess.withLock { $0.users -= 1 } }
    }

    /// Capture `cutoff` and `protection` together before suspending. Counts are regular files removed.
    func retainOnStartup(protecting protection: Protection, before cutoff: Date = Date()) async throws -> [Directory: Int] {
        try await Self.run {
            let recent = cutoff.addingTimeInterval(-14 * 24 * 60 * 60)
            var removed: [Directory: Int] = [:]
            for directory in [Directory.logs, .launchRequests] {
                removed[directory] = try self.withDirectory(directory) { fd, device in
                    let entries = try Self.scan(fd, device: device) { name in
                        directory == .launchRequests && name.hasPrefix("Display-") &&
                            UUID(uuidString: String(name.dropFirst("Display-".count))) != nil
                    }
                    let newestFirst = entries.sorted {
                        if $0.modified == $1.modified { return $0.name < $1.name }
                        return $0.modified > $1.modified
                    }
                    var count = 0
                    for entry in newestFirst.dropFirst(40) where entry.modified < recent {
                        guard !protection.includes(entry.name, in: directory), entry.treePredates(cutoff) else { continue }
                        count += try Self.remove(entry, from: fd, before: cutoff)
                    }
                    return count
                }
            }
            return removed
        }
    }

    /// Logical bytes of eligible regular files. Missing directories have size zero.
    func size(of directory: Directory) async throws -> Int64 {
        try await Self.run {
            try self.withDirectory(directory) { fd, device in
                try Self.scan(fd, device: device) { _ in true }.reduce(0) { $0 + $1.bytes }
            }
        }
    }

    /// Remove eligible contents, keeping the directory itself. Returns the number of regular files removed.
    func clear(_ directory: Directory, protecting protection: Protection, before cutoff: Date = Date()) async throws -> Int {
        if directory == .cache {
            try cacheAccess.withLock { access in
                guard !access.isClearing else { throw CacheError.clearing }
                guard access.users == 0 else { throw CacheError.inUse }
                access.isClearing = true
            }
        }
        defer {
            if directory == .cache { cacheAccess.withLock { $0.isClearing = false } }
        }
        return try await Self.run {
            try self.withDirectory(directory) { fd, device in
                let entries = try Self.scan(fd, device: device) { _ in true }
                var count = 0
                for entry in entries where !protection.includes(entry.name, in: directory) {
                    count += try Self.remove(entry, from: fd, before: cutoff)
                }
                return count
            }
        }
    }

    private static func run<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            worker.async { continuation.resume(with: Result(catching: operation)) }
        }
    }

    private func withDirectory<Value: AdditiveArithmetic>(_ directory: Directory, _ operation: (Int32, dev_t) throws -> Value) throws -> Value {
        let rootFD = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard rootFD >= 0 else {
            if errno == ENOENT { return .zero }
            throw Self.posixError(errno)
        }
        defer { close(rootFD) }
        var rootMetadata = stat()
        guard fstat(rootFD, &rootMetadata) == 0 else { throw Self.posixError(errno) }
        guard let fd = try Self.openDirectory(directory.rawValue, in: rootFD) else { return .zero }
        defer { close(fd) }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0 else { throw Self.posixError(errno) }
        guard metadata.st_dev == rootMetadata.st_dev else { return .zero }
        return try operation(fd, metadata.st_dev)
    }

    private struct Entry {
        let name: String
        let metadata: stat
        let children: [Entry]?
        let modified: Date

        init(name: String, metadata: stat, children: [Entry]?) {
            self.name = name
            self.metadata = metadata
            self.children = children
            let ownModification = Self.date(metadata.st_mtimespec)
            modified = max(ownModification, children?.lazy.map(\.modified).max() ?? ownModification)
        }

        var bytes: Int64 { children?.reduce(0) { $0 + $1.bytes } ?? metadata.st_size }

        func predates(_ cutoff: Date) -> Bool {
            Self.date(metadata.st_birthtimespec) < cutoff && Self.date(metadata.st_ctimespec) < cutoff &&
                Self.date(metadata.st_mtimespec) < cutoff
        }

        func treePredates(_ cutoff: Date) -> Bool {
            predates(cutoff) && (children?.allSatisfy { $0.treePredates(cutoff) } ?? true)
        }

        private static func date(_ time: timespec) -> Date {
            Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000)
        }
    }

    private static let protectedNames: Set<String> = ["containers", "state.json", "backups", "configurationbackups"]

    private static func scan(_ fd: Int32, device: dev_t, descend: (String) -> Bool) throws -> [Entry] {
        let copy = fcntl(fd, F_DUPFD_CLOEXEC, 0)
        guard copy >= 0 else { throw posixError(errno) }
        guard let stream = fdopendir(copy) else {
            let error = posixError(errno)
            close(copy)
            throw error
        }
        defer { closedir(stream) }
        var entries: [Entry] = []
        while true {
            errno = 0
            guard let item = readdir(stream) else {
                if errno != 0 { throw posixError(errno) }
                return entries
            }
            let name = withUnsafeBytes(of: &item.pointee.d_name) { bytes in
                String(validatingUTF8: bytes.baseAddress!.assumingMemoryBound(to: CChar.self))
            }
            guard let name, name != ".", name != "..", !protectedNames.contains(name.lowercased()),
                  let metadata = try metadata(of: name, in: fd), metadata.st_dev == device else { continue }
            switch metadata.st_mode & S_IFMT {
            case S_IFREG where metadata.st_nlink == 1:
                entries.append(Entry(name: name, metadata: metadata, children: nil))
            case S_IFDIR where descend(name):
                guard let child = try openDirectory(name, in: fd, matching: metadata) else { continue }
                defer { close(child) }
                let children = try scan(child, device: device) { _ in true }
                entries.append(Entry(name: name, metadata: metadata, children: children))
            default: break
            }
        }
    }

    private static func remove(_ entry: Entry, from fd: Int32, before cutoff: Date) throws -> Int {
        // Recheck identity and timestamps relative to the opened parent. A replaced
        // path, backdated write, or symlink observed since enumeration is skipped.
        guard entry.predates(cutoff),
              let current = try metadata(of: entry.name, in: fd), sameVersion(current, entry.metadata) else { return 0 }
        guard let children = entry.children else {
            if unlinkat(fd, entry.name, 0) == 0 { return 1 }
            let code = errno
            if code == ENOENT || code == EISDIR { return 0 }
            if code == EPERM, let replacement = try metadata(of: entry.name, in: fd),
               !sameIdentity(replacement, current) { return 0 }
            throw posixError(code)
        }
        guard let child = try openDirectory(entry.name, in: fd, matching: current) else { return 0 }
        defer { close(child) }
        var count = 0
        for nested in children { count += try remove(nested, from: child, before: cutoff) }
        // rmdir is atomic and refuses a directory that still contains entries.
        guard let remaining = try metadata(of: entry.name, in: fd), sameIdentity(remaining, current) else { return count }
        if unlinkat(fd, entry.name, AT_REMOVEDIR) == 0 { return count }
        if errno == ENOTEMPTY || errno == ENOENT || errno == ENOTDIR { return count }
        throw posixError(errno)
    }

    private static func openDirectory(_ name: String, in parent: Int32, matching expected: stat? = nil) throws -> Int32? {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT || errno == ELOOP || errno == ENOTDIR { return nil }
            throw posixError(errno)
        }
        if let expected {
            var current = stat()
            guard fstat(fd, &current) == 0 else {
                let error = posixError(errno)
                close(fd)
                throw error
            }
            guard sameVersion(current, expected) else { close(fd); return nil }
        }
        return fd
    }

    private static func metadata(of name: String, in fd: Int32) throws -> stat? {
        var result = stat()
        if fstatat(fd, name, &result, AT_SYMLINK_NOFOLLOW) == 0 { return result }
        if errno == ENOENT { return nil }
        throw posixError(errno)
    }

    private static func sameIdentity(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino && lhs.st_mode == rhs.st_mode
    }

    private static func sameVersion(_ lhs: stat, _ rhs: stat) -> Bool {
        sameIdentity(lhs, rhs) && lhs.st_nlink == rhs.st_nlink && lhs.st_size == rhs.st_size &&
            sameTime(lhs.st_ctimespec, rhs.st_ctimespec) && sameTime(lhs.st_mtimespec, rhs.st_mtimespec) &&
            sameTime(lhs.st_birthtimespec, rhs.st_birthtimespec)
    }

    private static func sameTime(_ lhs: timespec, _ rhs: timespec) -> Bool {
        lhs.tv_sec == rhs.tv_sec && lhs.tv_nsec == rhs.tv_nsec
    }

    private static func posixError(_ code: Int32) -> POSIXError { POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
}
