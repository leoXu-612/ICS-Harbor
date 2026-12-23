import Darwin
import Foundation
import HarborCore

/// Fresh evidence for mutations. Do not use polling snapshots for these checks.
enum RuntimeMaintenance {
    struct ProcessIdentity: Equatable, Sendable {
        let pid: Int32
        let birth: NativeProcessEvidence.StartTime
        let executable: String

        static func read(_ pid: Int32, before cutoff: Date) -> Self? {
            guard pid > 0, let birth = NativeProcessEvidence.startTime(pid),
                  birth.seconds > 0, birth.microseconds < 1_000_000,
                  Date(timeIntervalSince1970: Double(birth.seconds) + Double(birth.microseconds) / 1_000_000) < cutoff,
                  let path = NativeProcessEvidence.resolvedExecutablePath(pid),
                  NativeProcessEvidence.startTime(pid) == birth else { return nil }
            return Self(pid: pid, birth: birth, executable: path)
        }
    }

    private struct Scope {
        let wrapper: String
        let engine: String
        let prefix: String
        let launcher: String
        let serverDirectory: String?

        init(_ container: ContainerRecord) {
            wrapper = RuntimeMaintenance.canonical(container.wrapperPath)
            engine = RuntimeMaintenance.canonical(container.layout.wineRoot)
            prefix = RuntimeMaintenance.canonical(container.prefix)
            launcher = RuntimeMaintenance.canonical(container.launcher)
            serverDirectory = RuntimeMaintenance.serverDirectory(for: prefix)
        }

        func contains(_ path: String) -> Bool {
            path == launcher || path.hasPrefix(engine + "/") || path.hasPrefix(prefix + "/")
        }
    }

    static func requireIdle(_ container: ContainerRecord, message: String) throws {
        guard try processes(in: Scope(container)).isEmpty else { throw HarborError.protected(message) }
    }

    /// Treat an unknown sample as occupied. LaunchPolicy can still allow
    /// inherited settings when no write is needed.
    static func isBusyForGraphics(_ container: ContainerRecord) -> Bool {
        (try? processes(in: Scope(container)).isEmpty) != true
    }

    static func applyGraphics(_ preset: GamePreset, container: ContainerRecord, backupRoot: URL,
                              leaveBusyConfiguration: Bool = false, shaderCacheDirectory: URL? = nil) throws {
        let engines = UnbeatableEngine(container)
        func checkIdle() throws {
            try requireIdle(container, message: "切换兼容引擎前请先正常退出此环境中的 Steam 及其他 Windows 程序。")
        }
        let switched = try engines.select(compatibility: preset.usesUnbeatableEngine, requireIdle: checkIdle)
        do {
            try LaunchPolicy.apply(preset, container: container, backupRoot: backupRoot, shaderCacheDirectory: shaderCacheDirectory) {
                if leaveBusyConfiguration && !switched { return !isBusyForGraphics(container) }
                try requireIdle(container, message: "切换或恢复预设需要先结束这个容器。运行中的环境未被修改。")
                return true
            }
        } catch {
            if switched { try engines.select(compatibility: !preset.usesUnbeatableEngine, requireIdle: checkIdle) }
            throw error
        }
    }

    static func managedServer(in container: ContainerRecord, among containers: [ContainerRecord]) throws -> ProcessIdentity {
        let scope = Scope(container)
        guard RuntimeControl.hasManagedOwnership(container), let directory = scope.serverDirectory,
              scope.engine.hasPrefix(scope.wrapper + "/"), scope.prefix.hasPrefix(scope.wrapper + "/"),
              !containers.contains(where: { other in
                  guard other.id != container.id else { return false }
                  let otherScope = Scope(other)
                  return otherScope.prefix == scope.prefix || otherScope.serverDirectory == directory
              }) else { throw unverified }
        let servers = try processes(in: scope).filter { candidate in
            candidate.executable.hasPrefix(scope.engine + "/")
                && ["wineserver", "wineserver64"].contains(URL(fileURLWithPath: candidate.executable).lastPathComponent)
                && workingDirectory(candidate.pid) == directory
        }
        guard servers.count == 1, let server = servers.first,
              ProcessIdentity.read(server.pid, before: Date()) == server else { throw unverified }
        return server
    }

    static func endManagedRuntime(_ expected: ProcessIdentity, in container: ContainerRecord,
                                  among containers: [ContainerRecord]) throws {
        // Bind delivery to the kernel's PID generation. A replacement server
        // must not receive the signal, even if it reuses the numeric PID.
        var port: mach_port_name_t = 0
        guard task_name_for_pid(mach_task_self_, expected.pid, &port) == KERN_SUCCESS else { throw unverified }
        defer { mach_port_deallocate(mach_task_self_, port) }
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &token) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(port, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        guard status == KERN_SUCCESS, try managedServer(in: container, among: containers) == expected,
              proc_signal_with_audittoken(&token, SIGINT) == 0 else { throw unverified }
    }

    private static var unverified: HarborError {
        .unavailable("无法确认此环境的进程身份。未修改运行环境，请刷新后重试。")
    }

    private static func processes(in scope: Scope) throws -> [ProcessIdentity] {
        let started = Date()
        let entries = try ProcessProbe.strictEntries()
        return try entries.compactMap { entry in
            let command = entry.command
            let absolute = command.hasPrefix("/") ? canonical(command) : nil
            let reportedInScope = absolute.map(scope.contains) == true
            let name = command.lowercased().split(whereSeparator: { $0 == "/" || $0 == "\\" }).last ?? ""
            let looksLikeWine = reportedInScope || name == "launcher" || name.hasPrefix("wine") || name.hasSuffix(".exe")
            let nativePath = NativeProcessEvidence.executablePath(entry.pid)
            let nativeInScope = nativePath.map { scope.contains(canonical($0)) } == true
            guard looksLikeWine || nativeInScope else { return nil }
            guard let identity = ProcessIdentity.read(entry.pid, before: started) else {
                if kill(entry.pid, 0) == -1, errno == ESRCH { return nil }
                throw unverified
            }
            if scope.contains(identity.executable) { return identity }
            if reportedInScope || nativeInScope { throw unverified }
            // Wine from a different wrapper or an external engine can still use this prefix.
            guard let cwd = workingDirectory(entry.pid) else {
                if kill(entry.pid, 0) == -1, errno == ESRCH { return nil }
                throw unverified
            }
            guard cwd == scope.prefix || cwd.hasPrefix(scope.prefix + "/") || cwd == scope.serverDirectory else { return nil }
            guard ProcessIdentity.read(entry.pid, before: Date()) == identity else { throw unverified }
            return identity
        }
    }

    private static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func serverDirectory(for prefix: String) -> String? {
        var info = stat()
        guard stat(prefix, &info) == 0 else { return nil }
        let device = String(UInt32(bitPattern: info.st_dev), radix: 16)
        let inode = String(info.st_ino, radix: 16)
        return canonical("/tmp/.wine-\(getuid())/server-\(device)-\(inode)")
    }

    private static func workingDirectory(_ pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafeBytes(of: &info.pvi_cdir.vip_path) { bytes in
            let path = String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            return path.hasPrefix("/") ? canonical(path) : nil
        }
    }
}
