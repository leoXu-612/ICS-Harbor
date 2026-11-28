import Darwin
import Foundation

public struct CatalogLiveProcess: Equatable, Sendable {
    public let hostPID: Int32
    /// Observed absolute Windows executable, not the native Wine loader path.
    public let executable: String
    public let startedAt: Date
    public let hasWindow: Bool

    public init(hostPID: Int32, executable: String, startedAt: Date, hasWindow: Bool) {
        self.hostPID = hostPID
        self.executable = executable
        self.startedAt = startedAt
        self.hasWindow = hasWindow
    }
}

public struct CatalogProcessMatcher {
    private struct Target {
        let key: String
        let owner: UUID
        let paths: Set<String>
        /// nil for an exact local executable; Steam paths are install directories.
        let gameNames: Set<String>?

        func contains(_ path: String) -> Bool {
            gameNames == nil ? paths.contains(path) : paths.contains { path.hasPrefix($0 + "\\") }
        }
    }

    private struct LoaderFile: Hashable {
        let device: dev_t
        let inode: ino_t

        init?(_ path: String) {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            device = info.st_dev
            inode = info.st_ino
        }
    }

    // realpath gives the same spelling for drive symlinks and kernel paths
    // (/tmp vs /private/tmp). Preserve missing leaf components for offline files.
    private static func nativePath(_ path: String) -> String {
        if let resolved = realpath(path, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent().path
        guard parent != path, !parent.isEmpty else { return path }
        return (nativePath(parent) as NSString).appendingPathComponent(url.lastPathComponent)
    }

    private var targets: [Target] = []
    private var loaderOwners: [LoaderFile: Set<UUID>] = [:]
    private var engines: [UUID: String] = [:]
    private var unresolved = Set<String>()
    private var duplicateInstalls = Set<String>()

    public init(games: [GameRecord], applications: [WindowsApplication], containers: [ContainerRecord]) {
        for container in containers {
            let engine = Self.nativePath(container.wrapperPath + "/Contents/SharedSupport/wine")
            guard engine.hasPrefix("/"), engine != "/" else { continue }
            engines[container.id] = engine
            // Some wrappers link the loader rather than the entire engine.
            // Its inode can veto attribution, but never establishes ownership.
            for name in ["wine", "wine64", "wine-preloader", "wine64-preloader"] {
                if let file = LoaderFile(engine + "/bin/" + name) {
                    loaderOwners[file, default: []].insert(container.id)
                }
            }
        }
        // Resolve all drive aliases once per container: an external launch may
        // use Z: while Harbor's launcher normally selects C: or a library drive.
        var drives: [UUID: [(String, String)]] = [:]
        func aliases(_ hostPath: String, in owner: UUID) -> Set<String> {
            guard hostPath.hasPrefix("/"), let container = containers.first(where: { $0.id == owner }) else { return [] }
            if drives[owner] == nil {
                let dos = URL(fileURLWithPath: container.prefix + "/dosdevices")
                drives[owner] = ((try? FileManager.default.contentsOfDirectory(atPath: dos.path)) ?? []).compactMap { entry in
                    guard entry.count == 2, entry.last == ":", let letter = entry.first,
                          letter.isASCII && letter.isLetter else { return nil }
                    let mount = Self.nativePath(dos.appendingPathComponent(entry).path)
                    return (entry, mount)
                }
            }
            let path = Self.nativePath(hostPath)
            return Set((drives[owner] ?? []).compactMap { drive, root in
                guard root == "/" || path.hasPrefix(root + "/") else { return nil }
                let suffix = root == "/" ? path : String(path.dropFirst(root.count))
                return Self.windowsPath(drive + suffix)
            })
        }
        for app in applications {
            let paths = aliases(app.executablePath, in: app.containerID)
            targets.append(Target(key: app.catalogKey, owner: app.containerID, paths: paths, gameNames: nil))
        }
        for game in games {
            var paths = Set([game.windowsGamePath.flatMap(Self.windowsPath)].compactMap { $0 })
            if let directory = game.installDirectory { paths.formUnion(aliases(directory, in: game.containerID)) }
            var names = Set([game.name, game.installDirectory.map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""]
                .map(Self.nameKey).filter { !$0.isEmpty })
            // This title's Steam directory/display name vary by locale.
            if game.appID == "883710" { names.insert("re2") }
            targets.append(Target(key: game.id, owner: game.containerID, paths: paths, gameNames: names))
        }
        for (key, group) in Dictionary(grouping: targets, by: \.key) {
            if group.contains(where: { $0.paths.isEmpty || engines[$0.owner] == nil }) { unresolved.insert(key) }
            if Set(group.map(\.paths)).count > 1 { duplicateInstalls.insert(key) }
        }
    }

    /// Missing = no observation; present [] = unsafe/unknown. Never promote a
    /// visible process over another matching process, including a minimized one.
    public func match(_ entries: [ProcessEntry], windowPIDs: Set<Int32>,
                      identity: (Int32) -> (engineExecutable: String, startedAt: Date)?) -> [String: [CatalogLiveProcess]] {
        var result: [String: [CatalogLiveProcess]] = [:]
        var unsafe = unresolved
        for entry in entries {
            guard let path = Self.windowsPath(entry.command), path.hasSuffix(".exe") else { continue }
            let matches = targets.filter { $0.contains(path) }
            guard !matches.isEmpty else { continue }
            let helper = Self.isInfrastructure(path)
            // Ignore Steam's support programs, even if they own windows. An
            // explicitly registered local helper is never a safe Close target.
            let plausible = matches.filter { !helper || $0.gameNames == nil }
            guard !plausible.isEmpty else { continue }
            guard let process = identity(entry.pid) else {
                unsafe.formUnion(plausible.map(\.key)); continue
            }
            // Include engines of containers with NO matching catalog entries.
            let native = Self.nativePath(process.engineExecutable)
            let bounded = Set(engines.filter { native.hasPrefix($0.value + "/") }.keys)
            let owners = bounded.union(LoaderFile(native).flatMap { loaderOwners[$0] } ?? [])
            let scoped = plausible.filter { owners.contains($0.owner) }
            let keys = Set(scoped.map(\.key))
            guard bounded.count == 1, owners.count == 1, keys.count == 1, let target = scoped.first,
                  !duplicateInstalls.contains(target.key), !helper else {
                unsafe.formUnion(keys); continue
            }
            if let names = target.gameNames {
                var stem = String(path.split(separator: "\\").last!.dropLast(4))
                for suffix in ["-win64-shipping", "-win32-shipping"] where stem.hasSuffix(suffix) {
                    stem.removeLast(suffix.count)
                }
                // A lone EXE anywhere in a Steam tree (even with a window)
                // could be a sidecar. Require the title/install executable stem.
                guard names.contains(Self.nameKey(stem)) else { unsafe.insert(target.key); continue }
            }
            result[target.key, default: []].append(CatalogLiveProcess(hostPID: entry.pid, executable: entry.command,
                startedAt: process.startedAt, hasWindow: windowPIDs.contains(entry.pid)))
        }
        for key in unsafe { result[key] = [] }
        return result.mapValues { $0.sorted { $0.hostPID < $1.hostPID } }
    }

    /// Strict drive-absolute paths; no basename, command-line arguments,
    /// device namespaces, NTFS streams or parent-directory traversal.
    private static func windowsPath(_ raw: String) -> String? {
        let path = raw.replacingOccurrences(of: "/", with: "\\").lowercased()
        guard let letter = path.first, letter.isASCII, letter.isLetter,
              path.dropFirst().hasPrefix(":\\"), !path.hasSuffix("\\") else { return nil }
        let parts = path.dropFirst(3).split(separator: "\\")
        guard !parts.isEmpty, parts.allSatisfy({ part in
            !part.hasSuffix(".") && !part.hasSuffix(" ") && !part.contains(where: { "\"<>|:*?".contains($0) })
                && !part.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        }) else { return nil }
        return String(letter) + ":\\" + parts.joined(separator: "\\")
    }

    private static func nameKey(_ name: String) -> String {
        name.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func isInfrastructure(_ path: String) -> Bool {
        let parts = path.split(separator: "\\")
        let name = String(parts.last!.dropLast(4))
        if parts.dropLast().contains(where: { ["_commonredist", "redist", "redistributables", "easyanticheat", "battleye", "crashpad", "crashreporter"].contains($0) }) { return true }
        if ["crashpad", "crashreport", "crashhandler", "helper", "launcher", "anticheat", "overlay", "subprocess"]
            .contains(where: name.contains) { return true }
        return ["steam", "steamservice", "gameoverlayui", "origin", "eadesktop", "ealink", "eabackgroundservice",
                "ubisoftconnect", "upc", "uplay", "galaxyclient", "socialclubhelper", "setup", "install", "uninstall",
                "msiexec", "winedbg", "cmd", "wscript", "rundll32", "explorer", "services", "start"].contains(name)
            || name.hasPrefix("unins0") || name.hasPrefix("vc_redist") || name.hasPrefix("dxsetup")
    }

    public static func parseProcessList(_ output: String) throws -> [ProcessEntry] {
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
}
