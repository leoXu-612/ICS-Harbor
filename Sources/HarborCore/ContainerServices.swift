import Foundation

public enum ContainerDiscovery {
    public static func discover(home: String = NSHomeDirectory()) -> [ContainerRecord] {
        let fm = FileManager.default
        let roots = [home + "/Applications/Sikarugir", home + "/Applications"]
        var found = Set<String>()
        return roots.flatMap { root -> [ContainerRecord] in
            (try? fm.contentsOfDirectory(atPath: root))?.compactMap { entry in
                let path = root + "/" + entry
                guard entry.hasSuffix(".app"), found.insert(path).inserted else { return nil }
                let layout = WrapperLayout(wrapperPath: path)
                guard layout.hasSteam, layout.hasExecutableLauncher else { return nil }
                return ContainerRecord(name: String(entry.dropLast(4)), wrapperPath: path)
            } ?? []
        }
    }
    public static func validateWrapper(_ url: URL) throws -> ContainerRecord {
        let path = url.standardizedFileURL.path
        let layout = WrapperLayout(wrapperPath: path)
        guard url.pathExtension == "app", layout.hasExecutableLauncher, layout.wineExists else {
            throw HarborError.invalid("请选择 Sikarugir Wine 容器 .app，而不是 Mac 原生 Steam。")
        }
        return ContainerRecord(name: url.deletingPathExtension().lastPathComponent, wrapperPath: path)
    }
}

public struct RuntimeInfo: Equatable, Sendable {
    public var engine: String
    public var renderer: String
    public var hasSteam: Bool
    public var initialized: Bool
    public var applicationReady: Bool
    public var usesConfiguredWineLog = false
    public static func read(_ container: ContainerRecord) -> RuntimeInfo {
        let fm = FileManager.default
        let layout = container.layout
        let dict = (try? Data(contentsOf: layout.infoPlist))
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] } ?? [:]
        let version = (try? String(contentsOfFile: layout.wineRoot + "/version", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let initialized = fm.fileExists(atPath: layout.prefix + "/system.reg")
        let ready = container.origin == .managed && initialized
            && layout.hasExecutableLauncher
            && fm.isExecutableFile(atPath: layout.wineExecutable)
            && fm.isReadableFile(atPath: layout.driveC + "/windows/system32/cmd.exe")
            && RuntimeControl.hasManagedOwnership(container)
            && RuntimeControl.markerMatches(at: layout.prefix + "/.harbor-profile-ready", expected: "profile-ready-v1")
            && win32ProbeCompleted(at: layout.driveC + "/harbor-ready.txt")
            && (container.purpose != .applications || RuntimeControl.markerMatches(at: layout.driveC + "/harbor-cjk-ready.txt", expected: "harbor-cjk-v1"))
        return RuntimeInfo(engine: version ?? "引擎尚未准备", renderer: dict.isEmpty ? "尚未配置" : RuntimeControl.rendererName(dict), hasSteam: layout.hasSteam, initialized: initialized, applicationReady: ready,
                           usesConfiguredWineLog: (dict["Debug Mode"] as? NSNumber)?.boolValue == true)
    }

    private static func win32ProbeCompleted(at path: String) -> Bool {
        guard let output = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return false }
        let marker = "HARBOR_WIN32_OK".utf8
        // The version banner can use a Windows OEM code page.
        if output.split(separator: 0x0a).contains(where: { line in
            let content = line.last == 0x0d ? line.dropLast() : line
            return content.elementsEqual(marker)
        }) { return true }

        guard let legacy = String(data: output, encoding: .utf8) else { return false }
        return legacy.trimmingCharacters(in: .whitespacesAndNewlines).utf8.elementsEqual(marker)
    }
}

public struct ProcessEntry: Sendable { public var pid: Int32; public var command: String }
public enum ProcessProbe {
    public static func entries() -> [ProcessEntry] {
        guard let result = try? readProcessList(options: ["-axo"]) else { return [] }
        return parseBestEffortEntries(String(decoding: result.bytes, as: UTF8.self))
    }

    package static func strictEntries() throws -> [ProcessEntry] {
        let result = try readProcessList(options: ["-Aww", "-o"])
        guard result.reason == .exit, result.status == 0,
              let output = String(data: result.bytes, encoding: .utf8) else {
            throw HarborError.unavailable("无法读取系统进程列表。")
        }
        return try parseStrictEntries(output)
    }

    private static func readProcessList(options: [String]) throws -> (bytes: Data, reason: Process.TerminationReason, status: Int32) {
        let process = Process(); let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = options + ["pid=,comm="]
        process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
        try process.run()
        let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (bytes, process.terminationReason, process.terminationStatus)
    }

    static func parseBestEffortEntries(_ output: String) -> [ProcessEntry] {
        output.split(separator: "\n").compactMap { line in
            let parts = line.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard parts.count == 2, let pid = Int32(parts[0]) else { return nil }
            return ProcessEntry(pid: pid, command: String(parts[1]).trimmingCharacters(in: .whitespaces))
        }
    }

    static func parseStrictEntries(_ output: String) throws -> [ProcessEntry] {
        let entries = try output.split(separator: "\n").map { line in
            let fields = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count == 2, let pid = Int32(fields[0]), pid >= 0 else {
                throw HarborError.unavailable("无法完整读取系统进程列表。")
            }
            return ProcessEntry(pid: pid, command: String(fields[1]))
        }
        guard !entries.isEmpty else { throw HarborError.unavailable("无法读取系统进程列表。") }
        return entries
    }

    public static func isBusy(_ container: ContainerRecord, entries: [ProcessEntry]) -> Bool {
        let original = container.wrapperPath + "/Contents/"
        let real = URL(fileURLWithPath: container.wrapperPath).resolvingSymlinksInPath().path + "/Contents/"
        return entries.contains {
            guard $0.command.hasPrefix("/"), $0.command.contains("/SharedSupport/wine/") else { return false }
            let normalized = URL(fileURLWithPath: $0.command).resolvingSymlinksInPath().standardizedFileURL.path
            return $0.command.hasPrefix(original) || $0.command.hasPrefix(real) || normalized.hasPrefix(real)
        }
    }
}

public enum VolumeScanner {
    public static func mounted() -> [MountedVolume] {
        let keys: Set<URLResourceKey> = [.volumeNameKey, .volumeUUIDStringKey, .volumeAvailableCapacityKey]
        return (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: "/Volumes"), includingPropertiesForKeys: Array(keys)))?.compactMap { url in
            guard let info = try? url.resourceValues(forKeys: keys), url.path != "/Volumes/Recovery" else { return nil }
            return MountedVolume(name: info.volumeName ?? url.lastPathComponent, path: url.path, uuid: info.volumeUUIDString, availableBytes: info.volumeAvailableCapacity.map(Int64.init))
        }.sorted { $0.name < $1.name } ?? []
    }
}

public enum DriveMapper {
    public static func restoreBindings(_ bindings: [DriveBinding], containers: [ContainerRecord], volumes: [MountedVolume],
                                       beforeCreate: (ContainerRecord) throws -> Void = { _ in }) -> [String] {
        // Bindings are explicit consent to restore this drive for this volume UUID.
        // Reuse the non-overwriting operation: never redirect an occupied letter,
        // including dangling links, or guess by the disk's display name.
        var warnings: [String] = []
        for binding in bindings {
            guard let container = containers.first(where: { $0.id == binding.containerID }),
                  let target = target(for: binding, volumes: volumes) else { continue }
            do {
                try createMissingLink(container: container, letter: binding.letter, target: target, allowLinkedRepair: true) {
                    try beforeCreate(container)
                }
            } catch {
                warnings.append("\(container.name) · \(binding.letter): 自动恢复未完成：\(error.localizedDescription)")
            }
        }
        return warnings
    }
    public static func createMissingLink(container: ContainerRecord, letter: String, target: URL, allowLinkedRepair: Bool = false,
                                         beforeWrite: () throws -> Void = {}) throws {
        guard container.origin == .managed || allowLinkedRepair else { throw HarborError.protected("关联容器需要单独确认盘符修复。") }
        try setLink(container: container, letter: letter, target: target, replacingExisting: false, beforeWrite: beforeWrite)
    }

    public static func repairBinding(_ binding: DriveBinding, container: ContainerRecord, volumes: [MountedVolume]) throws {
        try repairBinding(binding, container: container, volumes: volumes, beforeWrite: {})
    }

    package static func repairBinding(_ binding: DriveBinding, container: ContainerRecord, volumes: [MountedVolume],
                                      beforeWrite: () throws -> Void) throws {
        guard binding.containerID == container.id, let target = target(for: binding, volumes: volumes) else {
            throw HarborError.unavailable("没有发现该卷标识对应的磁盘，请先连接原磁盘。")
        }
        try setLink(container: container, letter: binding.letter, target: target, replacingExisting: true, beforeWrite: beforeWrite)
    }

    private static func setLink(container: ContainerRecord, letter: String, target: URL, replacingExisting: Bool,
                                beforeWrite: () throws -> Void = {}) throws {
        guard letter.count == 1, let char = letter.first, char.isASCII, char.isLetter, !["c", "z"].contains(letter.lowercased()) else {
            throw HarborError.invalid("盘符必须为 C、Z 以外的单个英文字母。")
        }
        let resolved = target.standardizedFileURL.resolvingSymlinksInPath()
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard resolved.path != "/", fm.fileExists(atPath: resolved.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw HarborError.unavailable("目标磁盘尚未挂载。")
        }
        let devices = URL(fileURLWithPath: container.layout.dosDevices, isDirectory: true)
        let link = devices.appendingPathComponent(letter.lowercased() + ":")
        let old = try? fm.destinationOfSymbolicLink(atPath: link.path)
        let matches = matchesTarget(resolved, container: container, letter: letter)
        if !replacingExisting {
            if matches { return }
            if let old {
                throw HarborError.protected("\(letter.uppercased()): 已指向 \(old)。请退出 Steam 后在运行环境中恢复绑定。")
            }
        }
        guard old != nil || !fm.fileExists(atPath: link.path) else { throw HarborError.protected("盘符位置已有文件，未覆盖。") }
        guard fm.fileExists(atPath: devices.path) else { throw HarborError.unavailable("容器尚未初始化。") }
        if !replacingExisting {
            try beforeWrite()
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: resolved.path)
            return
        }

        // Wine reuses the raw-device link when BSD disk numbers change. A fixed
        // directory mapping reserves the letter even when its volume is offline.
        let raw = devices.appendingPathComponent(letter.lowercased() + "::")
        let hasRawLink = (try? fm.destinationOfSymbolicLink(atPath: raw.path)) != nil
        guard hasRawLink || !fm.fileExists(atPath: raw.path) else { throw HarborError.protected("原始盘符位置已有文件，未覆盖。") }
        if matches && !hasRawLink { return }
        let staging = devices.appendingPathComponent(".harbor-drive-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        var keepStaging = false
        defer { if !keepStaging { try? fm.removeItem(at: staging) } }
        let newLink = staging.appendingPathComponent("mount")
        let oldRaw = staging.appendingPathComponent("device")
        try fm.createSymbolicLink(atPath: newLink.path, withDestinationPath: resolved.path)
        try beforeWrite()
        if hasRawLink { try fm.moveItem(at: raw, to: oldRaw) }
        if !matches && rename(newLink.path, link.path) != 0 {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            if hasRawLink {
                keepStaging = true
                try fm.moveItem(at: oldRaw, to: raw)
                keepStaging = false
            }
            throw error
        }
    }

    private static func matchesTarget(_ target: URL, container: ContainerRecord, letter: String) -> Bool {
        guard let actual = SteamScanner.resolve(windowsPath: letter + ":\\", prefix: container.prefix) else { return false }
        return URL(fileURLWithPath: actual).resolvingSymlinksInPath().path == target.resolvingSymlinksInPath().path
    }

    public static func hasRawMapping(container: ContainerRecord, letter: String) -> Bool {
        let raw = container.layout.dosDevices + "/" + letter.lowercased() + "::"
        let fm = FileManager.default
        return (try? fm.destinationOfSymbolicLink(atPath: raw)) != nil || fm.fileExists(atPath: raw)
    }
    public static func target(for binding: DriveBinding, volumes: [MountedVolume]) -> URL? {
        guard !binding.volumeUUID.isEmpty, let volume = volumes.first(where: { $0.uuid == binding.volumeUUID }),
              !binding.relativeRoot.split(separator: "/").contains("..") else { return nil }
        return URL(fileURLWithPath: volume.path).appendingPathComponent(binding.relativeRoot).standardizedFileURL
    }
}
