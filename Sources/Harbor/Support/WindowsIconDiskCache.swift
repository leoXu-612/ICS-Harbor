import Darwin
import Foundation

struct WindowsIconDiskCache {
    let cacheDirectory: URL?
    let entryLimit: Int
    let maxAge: TimeInterval

    func read(_ name: String) -> Data? {
        guard entryLimit > 0, let directory = openDirectory(create: false) else { return nil }
        defer { close(directory) }

        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              (2...Int64(IconPixels.maxBytes)).contains(info.st_size),
              modificationTime(info) >= Date().timeIntervalSince1970 - maxAge
        else { return nil }

        return try? handle.read(upToCount: IconPixels.maxBytes + 1)
    }

    func write(_ bytes: Data, name: String) {
        guard entryLimit > 0, bytes.count <= IconPixels.maxBytes,
              let directory = openDirectory(create: true) else { return }
        defer { close(directory) }

        let temporary = ".v1-\(UUID().uuidString).tmp"
        let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { return }
        defer { unlinkat(directory, temporary, 0) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        guard (try? handle.write(contentsOf: bytes)) != nil,
              renameat(directory, temporary, directory, name) == 0 else { return }
        prune(directory)
    }

    private func openDirectory(create: Bool) -> Int32? {
        let cacheDirectory = cacheDirectory ?? AppPaths(dataRoot: AppPaths.root).cache
        guard cacheDirectory.isFileURL, cacheDirectory.path.hasPrefix("/"),
              cacheDirectory.pathComponents.count > 1,
              !cacheDirectory.pathComponents.contains(".."), !cacheDirectory.pathComponents.contains(".")
        else { return nil }

        var rootPath = cacheDirectory.deletingLastPathComponent().path
        // macOS supplies /var and /tmp as aliases for these canonical paths.
        if ["/tmp", "/var"].contains(where: { rootPath == $0 || rootPath.hasPrefix($0 + "/") }) {
            rootPath = "/private" + rootPath
        }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
        let root = open(rootPath, flags)
        guard root >= 0 else { return nil }
        defer { close(root) }

        // Keep entry I/O relative to opened directories to prevent symlink redirection.
        let leaf = cacheDirectory.lastPathComponent
        if create { mkdirat(root, leaf, mode_t(0o700)) }
        let cache = openat(root, leaf, flags)
        guard cache >= 0 else { return nil }
        defer { close(cache) }
        if create { mkdirat(cache, "Icons", mode_t(0o700)) }
        let icons = openat(cache, "Icons", flags)
        return icons >= 0 ? icons : nil
    }

    private func prune(_ directory: Int32) {
        let listingFD = dup(directory)
        guard listingFD >= 0 else { return }
        guard let listing = fdopendir(listingFD) else {
            close(listingFD)
            return
        }
        defer { closedir(listing) }

        let cutoff = Date().timeIntervalSince1970 - maxAge
        var entries: [(name: String, time: TimeInterval)] = []
        while let record = readdir(listing) {
            let length = Int(record.pointee.d_namlen)
            let name = withUnsafeBytes(of: &record.pointee.d_name) {
                String(decoding: $0.prefix(length), as: UTF8.self)
            }
            let temporary = name.hasPrefix(".v1-") && name.hasSuffix(".tmp")
                && UUID(uuidString: String(name.dropFirst(4).dropLast(4))) != nil
            let entry = name.hasPrefix("v1-") && name.utf8.count == 67 && name.utf8.dropFirst(3).allSatisfy {
                (48...57).contains($0) || (97...102).contains($0)
            }
            guard entry || temporary else { continue }
            var info = stat()
            guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG else { continue }
            let time = modificationTime(info)
            if time < cutoff || (entry && !(2...Int64(IconPixels.maxBytes)).contains(info.st_size)) {
                unlinkat(directory, name, 0)
            } else if entry {
                entries.append((name, time))
            }
        }

        entries.sort { ($0.time, $0.name) > ($1.time, $1.name) }
        for entry in entries.dropFirst(entryLimit) { unlinkat(directory, entry.name, 0) }
    }

    private func modificationTime(_ info: stat) -> TimeInterval {
        Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
    }
}
