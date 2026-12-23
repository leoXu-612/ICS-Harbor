import Darwin
import Foundation
import HarborCore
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
        let containers: [ContainerRecord]
        let workingContainerIDs: Set<UUID>

        /// `requestNames` contains immediate children of LaunchRequests, including bundle names.
        init(taskIDs: Set<UUID> = [], requestNames: Set<String> = [],
             containers: [ContainerRecord] = [], workingContainerIDs: Set<UUID> = []) {
            self.taskIDs = taskIDs
            self.requestNames = Set(requestNames.map { $0.lowercased() })
            self.containers = containers
            self.workingContainerIDs = workingContainerIDs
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
        case inUse, clearing, unsafeShaderCache

        var errorDescription: String? {
            switch self {
            case .inUse: return "缓存正在使用，请等待相关任务结束后再清理。"
            case .clearing: return "正在清理缓存，请稍后再使用缓存。"
            case .unsafeShaderCache: return "无法验证 DXMT 着色器缓存目录或数据库的安全性。"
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
    private static let shaderCacheName = "DXMTShaders"
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
    private let root: URL
    private let requireIdle: @Sendable (ContainerRecord, String) throws -> Void
    private let cacheAccess = OSAllocatedUnfairLock(initialState: CacheAccess())

    init(root: URL, requireIdle: @escaping @Sendable (ContainerRecord, String) throws -> Void = {
        try RuntimeMaintenance.requireIdle($0, message: $1)
    }) {
        self.root = root
        self.requireIdle = requireIdle
    }

    /// Retain the lease through the last cache consumer, including any child of the provisioner.
    func acquireCacheUse() throws -> CacheUse {
        try cacheAccess.withLock { access in
            guard !access.isClearing else { throw CacheError.clearing }
            access.users += 1
        }
        return CacheUse { [self] in cacheAccess.withLock { $0.users -= 1 } }
    }

    /// Keep the lease until launch fails or fresh runtime evidence can cover the consumer.
    /// Use the same storage instance for preparation and clearing.
    func prepareShaderCache(for containerID: UUID) async throws -> (directory: URL, lease: CacheUse) {
        try Task.checkCancellation()
        let lease = try acquireCacheUse()
        let directory = try await Self.run { try self.createShaderCache(for: containerID) }
        try Task.checkCancellation()
        return (directory, lease)
    }

    private func createShaderCache(for containerID: UUID) throws -> URL {
        guard root.isFileURL, root.path.hasPrefix("/"), !root.path.utf8.contains(0), !root.pathComponents.contains(".."),
              !root.pathComponents.contains(".") else { throw CacheError.unsafeShaderCache }
        let rootFD = open(root.path, Self.directoryFlags)
        guard rootFD >= 0 else { throw Self.posixError(errno) }
        defer { close(rootFD) }
        let rootInfo = try Self.metadata(of: rootFD)
        guard Self.isOwnedDirectory(rootInfo) else { throw CacheError.unsafeShaderCache }

        let cacheName = Directory.cache.rawValue
        let cache = try Self.createDirectory(cacheName, in: rootFD, device: rootInfo.st_dev, privateOnly: false)
        defer { close(cache) }
        let shaderRoot = try Self.createDirectory(Self.shaderCacheName, in: cache, device: rootInfo.st_dev)
        defer { close(shaderRoot) }
        let leaf = containerID.uuidString
        let directory = try Self.createDirectory(leaf, in: shaderRoot, device: rootInfo.st_dev)
        defer { close(directory) }
        guard try Self.shaderFiles(in: directory, device: rootInfo.st_dev) != nil else {
            throw CacheError.unsafeShaderCache
        }

        let path = root.appendingPathComponent(cacheName, isDirectory: true)
            .appendingPathComponent(Self.shaderCacheName, isDirectory: true)
            .appendingPathComponent(leaf, isDirectory: true)
        // DXMT consumes a path, so check it still names the validated directory.
        let pathFD = open(path.path, Self.directoryFlags)
        guard pathFD >= 0 else { throw Self.posixError(errno) }
        defer { close(pathFD) }
        guard try Self.sameIdentity(Self.metadata(of: directory), Self.metadata(of: pathFD)) else {
            throw CacheError.unsafeShaderCache
        }
        return path
    }

    /// Capture `cutoff` and `protection` together before suspending. Counts are regular files removed.
    func retainOnStartup(protecting protection: Protection, before cutoff: Date = Date()) async throws -> [Directory: Int] {
        try await Self.run {
            let recent = cutoff.addingTimeInterval(-14 * 24 * 60 * 60)
            var removed: [Directory: Int] = [:]
            for directory in [Directory.logs, .launchRequests] {
                removed[directory] = try self.withDirectory(directory) { fd, info, _ in
                    let entries = try Self.scan(fd, device: info.st_dev) { name in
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
            try self.withDirectory(directory) { fd, info, _ in
                try Self.scan(fd, device: info.st_dev) { _ in true }.reduce(0) { $0 + $1.bytes }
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
            try self.withDirectory(directory) { fd, info, rootInfo in
                let shaderRoot = directory == .cache ? try Self.metadata(of: Self.shaderCacheName, in: fd) : nil
                let entries = try Self.scan(fd, device: info.st_dev, include: { name, entry in
                    guard directory == .cache else { return true }
                    // The filesystem can equate spellings beyond Swift's lowercase mapping.
                    let sameDirectoryEntry = shaderRoot.map { Self.sameIdentity(entry, $0) } ?? false
                    return name.lowercased() != Self.shaderCacheName.lowercased() && !sameDirectoryEntry
                }) { _ in true }
                var count = 0
                for entry in entries where !protection.includes(entry.name, in: directory) {
                    count += try Self.remove(entry, from: fd, before: cutoff)
                }
                if directory == .cache, Self.isOwnedDirectory(rootInfo), Self.isOwnedDirectory(info) {
                    count += try self.clearShaderCaches(in: fd, device: info.st_dev, protecting: protection, before: cutoff)
                }
                return count
            }
        }
    }

    private func clearShaderCaches(in cache: Int32, device: dev_t, protecting protection: Protection,
                                   before cutoff: Date) throws -> Int {
        let name = Self.shaderCacheName
        guard let rootInfo = try Self.metadata(of: name, in: cache), rootInfo.st_dev == device,
              Self.isOwnedDirectory(rootInfo, privateOnly: true),
              let root = try Self.openDirectory(name, in: cache, matching: rootInfo) else { return 0 }
        defer { close(root) }

        let containers = Dictionary(grouping: protection.containers, by: \.id)
        var count = 0
        for name in try Self.names(in: root).compactMap({ $0 }) {
            guard let id = UUID(uuidString: name), !protection.workingContainerIDs.contains(id),
                  let records = containers[id], records.count == 1, let container = records.first,
                  let info = try Self.metadata(of: name, in: root), info.st_dev == device,
                  Self.isOwnedDirectory(info, privateOnly: true),
                  let directory = try Self.openDirectory(name, in: root, matching: info) else { continue }
            defer { close(directory) }
            guard let children = try Self.shaderFiles(in: directory, device: device) else { continue }
            let entry = Entry(name: name, metadata: info, children: children)
            guard entry.treePredates(cutoff) else { continue }
            // A moved or offline prefix cannot establish that a prior consumer exited.
            var prefix = stat()
            guard stat(container.prefix, &prefix) == 0, prefix.st_mode & S_IFMT == S_IFDIR else { continue }
            do {
                try requireIdle(container, "该容器的 DXMT 着色器缓存仍在使用。")
            } catch {
                continue
            }
            count += try Self.remove(entry, from: root, before: cutoff)
        }
        return count
    }

    private static func run<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            worker.async { continuation.resume(with: Result(catching: operation)) }
        }
    }

    private func withDirectory<Value: AdditiveArithmetic>(_ directory: Directory, _ operation: (Int32, stat, stat) throws -> Value) throws -> Value {
        let rootFD = open(root.path, Self.directoryFlags)
        guard rootFD >= 0 else {
            if errno == ENOENT { return .zero }
            throw Self.posixError(errno)
        }
        defer { close(rootFD) }
        let rootMetadata = try Self.metadata(of: rootFD)
        guard let fd = try Self.openDirectory(directory.rawValue, in: rootFD) else { return .zero }
        defer { close(fd) }
        let metadata = try Self.metadata(of: fd)
        guard metadata.st_dev == rootMetadata.st_dev else { return .zero }
        return try operation(fd, metadata, rootMetadata)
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

    private static func names(in fd: Int32) throws -> [String?] {
        // Open a fresh directory stream without advancing the parent's offset.
        let copy = openat(fd, ".", directoryFlags)
        guard copy >= 0 else { throw posixError(errno) }
        guard let stream = fdopendir(copy) else {
            let error = posixError(errno)
            close(copy)
            throw error
        }
        defer { closedir(stream) }
        var names: [String?] = []
        while true {
            errno = 0
            guard let item = readdir(stream) else {
                if errno != 0 { throw posixError(errno) }
                return names
            }
            let name = withUnsafeBytes(of: &item.pointee.d_name) { bytes in
                String(validatingUTF8: bytes.baseAddress!.assumingMemoryBound(to: CChar.self))
            }
            if name != ".", name != ".." { names.append(name) }
        }
    }

    private static func scan(_ fd: Int32, device: dev_t, include: (String, stat) -> Bool = { _, _ in true },
                             descend: (String) -> Bool) throws -> [Entry] {
        var entries: [Entry] = []
        for name in try names(in: fd).compactMap({ $0 }) {
            guard !protectedNames.contains(name.lowercased()), let metadata = try metadata(of: name, in: fd),
                  metadata.st_dev == device, include(name, metadata) else { continue }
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
        return entries
    }

    private static func shaderFiles(in fd: Int32, device: dev_t) throws -> [Entry]? {
        var entries: [Entry] = []
        // SQLite opens the database and its journal/WAL sidecars by pathname.
        for candidate in try names(in: fd) {
            guard let name = candidate, !protectedNames.contains(name.lowercased()),
                  let info = try metadata(of: name, in: fd), info.st_dev == device, info.st_uid == geteuid(),
                  info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o022 == 0, info.st_nlink == 1 else {
                return nil
            }
            entries.append(Entry(name: name, metadata: info, children: nil))
        }
        return entries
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
        let fd = openat(parent, name, directoryFlags)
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

    private static func createDirectory(_ name: String, in parent: Int32, device: dev_t,
                                        privateOnly: Bool = true) throws -> Int32 {
        if mkdirat(parent, name, mode_t(0o700)) != 0, errno != EEXIST { throw posixError(errno) }
        guard let fd = try openDirectory(name, in: parent) else { throw CacheError.unsafeShaderCache }
        do {
            let info = try metadata(of: fd)
            guard info.st_dev == device, isOwnedDirectory(info, privateOnly: privateOnly) else {
                throw CacheError.unsafeShaderCache
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private static func isOwnedDirectory(_ info: stat, privateOnly: Bool = false) -> Bool {
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else { return false }
        if privateOnly { return info.st_mode & 0o7777 == 0o700 }
        return info.st_mode & 0o022 == 0
    }

    private static func metadata(of fd: Int32) throws -> stat {
        var result = stat()
        guard fstat(fd, &result) == 0 else { throw posixError(errno) }
        return result
    }

    private static func metadata(of name: String, in fd: Int32) throws -> stat? {
        var result = stat()
        if fstatat(fd, name, &result, AT_SYMLINK_NOFOLLOW) == 0 { return result }
        if errno == ENOENT { return nil }
        throw posixError(errno)
    }

    private static func sameIdentity(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino && lhs.st_mode == rhs.st_mode && lhs.st_uid == rhs.st_uid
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
