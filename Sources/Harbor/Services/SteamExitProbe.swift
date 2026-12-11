import Darwin
import Foundation
import HarborCore

enum SteamExitProbe {
    private static let steam = WrapperLayout.windowsSteamExecutable.lowercased()
    private static let wineLoaders: Set<String> = ["wine", "wine64", "wine-preloader", "wine64-preloader"]
    private static let wineServers: Set<String> = ["wineserver", "wineserver64"]
    private static let systemHelpers: Set<String> = ["winedevice.exe", "services.exe", "plugplay.exe", "rpcss.exe"]

    private struct Image {
        let path: String
        let identity: SteamProcessIdentity
        let info: proc_bsdinfo
    }

    private struct Scope {
        let engine: String
        let launcher: String
        let prefix: String
        let windows: String

        init(_ container: ContainerRecord) {
            engine = SteamExitProbe.canonical(container.layout.wineRoot)
            launcher = SteamExitProbe.canonical(container.launcher)
            prefix = SteamExitProbe.canonical(container.prefix)
            windows = SteamExitProbe.canonical(container.prefix + "/drive_c/windows")
        }
    }

    static func clients(in targets: [ContainerRecord], containers: [ContainerRecord],
                        sampledAt: Date) -> [UUID: SteamClientObservation] {
        guard let entries = try? ProcessProbe.strictEntries() else {
            return Dictionary(uniqueKeysWithValues: targets.map { ($0.id, .inconclusive) })
        }
        return clients(in: targets, containers: containers, entries: entries, sampledAt: sampledAt)
    }

    static func clients(in targets: [ContainerRecord], containers: [ContainerRecord],
                        snapshot: NativeObservationSnapshot) -> [UUID: SteamClientObservation] {
        clients(in: targets, containers: containers, entries: snapshot.entries, sampledAt: snapshot.sampledAt)
    }

    private static func clients(in targets: [ContainerRecord], containers: [ContainerRecord],
                                entries: [ProcessEntry], sampledAt: Date) -> [UUID: SteamClientObservation] {
        let scopes = containers.map(Scope.init)
        let matches = entries.filter {
            let name = normalized($0.command)
            return name == "steam.exe" || name.hasSuffix(#"\steam.exe"#)
        }.map { entry in (entry, image(of: entry.pid, sampledAt: sampledAt)) }
        return Dictionary(uniqueKeysWithValues: targets.map { container in
            let scope = Scope(container)
            guard scopes.filter({ $0.engine == scope.engine || $0.prefix == scope.prefix }).count == 1 else {
                return (container.id, .inconclusive)
            }
            let steamPath = canonical(container.steamExecutable)
            var clients: [SteamProcessIdentity] = []
            for (entry, image) in matches {
                guard let image else {
                    if isGoneOrOtherUser(entry.pid) { continue }
                    return (container.id, .inconclusive)
                }
                guard image.info.pbi_uid == getuid() else { continue }
                let nativeSteam = entry.command.hasPrefix("/") && steamPath.hasPrefix(scope.prefix + "/")
                    && canonical(entry.command) == steamPath
                if image.path.hasPrefix(scope.engine + "/") {
                    guard nativeSteam || normalized(entry.command) == steam else { return (container.id, .inconclusive) }
                    clients.append(image.identity)
                } else if nativeSteam {
                    return (container.id, .inconclusive)
                }
            }
            if let client = clients.first { return (container.id, clients.count == 1 ? .running(client) : .inconclusive) }
            return (container.id, .absent)
        })
    }

    static func clientExecutable(_ client: SteamProcessIdentity) -> String? {
        guard let current = image(of: client.pid, sampledAt: Date()), current.identity == client,
              current.info.pbi_uid == getuid() else { return nil }
        return current.path
    }

    static func clientCommand(in container: ContainerRecord, client: SteamProcessIdentity, action: SteamClientCommand.Action,
                              expectedExecutable: String? = nil, requestID: UUID, requests: URL) throws
        -> (executable: String, arguments: [String]) {
        try verifyClient(in: container, client: client, expectedExecutable: expectedExecutable)
        return try SteamClientCommand.command(action, in: container, requestID: requestID, requests: requests)
    }

    static func verifyClient(in container: ContainerRecord, client: SteamProcessIdentity, expectedExecutable: String?) throws {
        let scope = Scope(container)
        let steamPath = canonical(container.steamExecutable)
        guard
              steamPath.hasPrefix(scope.prefix + "/"), FileManager.default.isReadableFile(atPath: steamPath),
              let original = image(of: client.pid, sampledAt: Date()), original.identity == client,
              original.path.hasPrefix(scope.engine + "/"), original.info.pbi_uid == getuid(),
              expectedExecutable == nil || expectedExecutable == original.path,
              prefixContainsClient(scope, steamPath: steamPath, pid: client.pid),
              hasWineServerSocket(in: scope.prefix),
              clientExecutable(client) == original.path else {
            throw HarborError.unavailable("无法确认原 Steam 客户端和正在运行的 Wine 环境，请稍后重试。")
        }
    }

    private static func hasWineServerSocket(in prefix: String) -> Bool {
        guard let directory = serverDirectory(for: prefix) else { return false }
        let socket = directory + "/socket"
        var info = stat()
        return lstat(socket, &info) == 0 && info.st_uid == getuid() && (info.st_mode & S_IFMT) == S_IFSOCK
    }

    private static func prefixContainsClient(_ scope: Scope, steamPath: String, pid: Int32) -> Bool {
        if let cwd = workingDirectory(pid), cwd == scope.prefix || cwd.hasPrefix(scope.prefix + "/") { return true }
        // Steam can inherit a launcher directory on Z:. Its mapped Windows
        // image can still establish the prefix without relying on argv or env.
        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        task.arguments = ["-nP", "-a", "-p", String(pid), "-d", "txt", "-Fn"]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return false }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { return false }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").contains {
            $0.hasPrefix("n/") && String($0.dropFirst()) == steamPath
        }
    }

    static func residuals(in container: ContainerRecord, containers: [ContainerRecord],
                          before cutoff: Date, includeIdleServer: Bool = true)
        -> (snapshot: SteamResidualSnapshot, executables: [SteamProcessIdentity: String]) {
        let scope = Scope(container)
        let others = containers.filter { $0.id != container.id }.map(Scope.init)
        guard scope.windows.hasPrefix(scope.prefix + "/"),
              let directory = serverDirectory(for: scope.prefix),
              !others.contains(where: {
                  $0.engine == scope.engine || directory == serverDirectory(for: $0.prefix)
              }) else { return (.inconclusive, [:]) }
        let sampledAt = Date()
        guard let entries = try? ProcessProbe.strictEntries() else { return (.inconclusive, [:]) }
        var executables: [SteamProcessIdentity: String] = [:]
        for entry in entries {
            let name = normalized(entry.command)
            let basename = name.split(separator: "\\").last.map(String.init) ?? name
            let looksLikeWine = wineLoaders.contains(basename) || wineServers.contains(basename)
                || basename == "launcher" || basename.hasSuffix(".exe") || name.contains(#"\sharedsupport\wine\"#)
            guard let image = image(of: entry.pid, sampledAt: sampledAt) else {
                if looksLikeWine, !isGoneOrOtherUser(entry.pid) { return (.inconclusive, [:]) }
                continue
            }
            guard image.info.pbi_uid == getuid() else { continue }
            if image.path == scope.launcher { return (.busy, [:]) }
            if !image.path.hasPrefix(scope.engine + "/") {
                // A foreign wrapper can outlive its own Steam. Its activity only
                // matters here if it is using this prefix or server.
                if looksLikeWine, let cwd = workingDirectory(entry.pid),
                   cwd == directory || cwd == scope.prefix || cwd.hasPrefix(scope.prefix + "/") {
                    return (.busy, [:])
                }
                continue
            }

            // A replacement client, game, or new runtime is outside this exit.
            guard image.identity.startedAt < cutoff, basename != "steam.exe" else { return (.superseded, [:]) }
            let executable = URL(fileURLWithPath: image.path).lastPathComponent
            let server = wineServers.contains(executable)
            guard server || (wineLoaders.contains(executable)
                             && isSystemHelper(name, basename: basename)) else { return (.busy, [:]) }
            guard isOrphan(image, in: scope, serverDirectory: directory, server: server) else { return (.busy, [:]) }
            if includeIdleServer || !server { executables[image.identity] = image.path }
        }
        return (.idle(Set(executables.keys)), executables)
    }

    // The kernel token is a value copy tied to the original PID generation.
    struct VerifiedResidualSignal: @unchecked Sendable {
        fileprivate let token: audit_token_t

        func deliver(_ stage: SteamResidualSignal) -> Bool {
            var token = self.token
            return proc_signal_with_audittoken(&token, stage == .terminate ? SIGTERM : SIGKILL) == 0
        }
    }

    static func prepareResidualSignal(_ candidate: SteamProcessIdentity, executable: String,
                                      in container: ContainerRecord) -> VerifiedResidualSignal? {
        // Bind delivery to the kernel's PID generation even if the process
        // exits and the numeric PID is reused after the final check.
        var port: mach_port_name_t = 0
        guard task_name_for_pid(mach_task_self_, candidate.pid, &port) == KERN_SUCCESS else { return nil }
        defer { mach_port_deallocate(mach_task_self_, port) }
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &token) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(port, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        let scope = Scope(container)
        guard result == KERN_SUCCESS, let current = image(of: candidate.pid, sampledAt: Date()),
              current.identity == candidate, current.path == executable, current.path.hasPrefix(scope.engine + "/"),
              scope.windows.hasPrefix(scope.prefix + "/"), let directory = serverDirectory(for: scope.prefix) else { return nil }
        let basename = URL(fileURLWithPath: current.path).lastPathComponent
        let server = wineServers.contains(basename)
        guard server || wineLoaders.contains(basename),
              isOrphan(current, in: scope, serverDirectory: directory, server: server) else { return nil }
        return VerifiedResidualSignal(token: token)
    }

    private static func isSystemHelper(_ name: String, basename: String) -> Bool {
        systemHelpers.contains(basename)
            && (name == #"c:\windows\system32\"# + basename || name == #"c:\windows\syswow64\"# + basename)
    }

    private static func serverDirectory(for prefix: String) -> String? {
        var info = stat()
        guard stat(prefix, &info) == 0 else { return nil }
        // Wine 11 keys the Unix listener's directory by the prefix device/inode.
        let device = String(UInt32(bitPattern: info.st_dev), radix: 16)
        let inode = String(info.st_ino, radix: 16)
        return canonical("/tmp/.wine-\(getuid())/server-\(device)-\(inode)")
    }

    private static func isOrphan(_ process: Image, in scope: Scope, serverDirectory: String, server: Bool) -> Bool {
        let pid = process.identity.pid
        let info = process.info
        guard info.pbi_ppid == 1, info.pbi_uid == getuid(), let cwd = workingDirectory(pid) else { return false }
        if server {
            guard cwd == serverDirectory else { return false }
        } else if cwd != scope.windows {
            guard cwd.hasPrefix(scope.windows + "/"),
                  ["system32", "syswow64"].contains(cwd.dropFirst(scope.windows.count + 1).lowercased()) else { return false }
        }
        guard hasNoLiveSockets(pid, fdCount: info.pbi_nfiles, listenerIn: server ? serverDirectory : nil),
              let current = image(of: pid, sampledAt: Date()),
              current.identity == process.identity, current.path == process.path, current.info.pbi_ppid == 1,
              current.info.pbi_uid == getuid(), current.info.pbi_nfiles == info.pbi_nfiles else { return false }
        return true
    }

    private static func isGoneOrOtherUser(_ pid: Int32) -> Bool {
        if let info = processInfo(pid) { return info.pbi_status == SZOMB || info.pbi_uid != getuid() }
        return errno == ESRCH
    }

    static func isGone(_ candidate: SteamProcessIdentity) -> Bool {
        guard let info = processInfo(candidate.pid) else { return errno == ESRCH }
        if info.pbi_status == SZOMB { return true }
        errno = 0
        guard let birth = NativeProcessEvidence.startTime(candidate.pid) else { return errno == ESRCH }
        guard let current = identity(pid: candidate.pid, birth: birth) else { return false }
        return current != candidate
    }

    private static func image(of pid: Int32, sampledAt: Date) -> Image? {
        // Bracket the executable read and reject a PID born during the ps sample.
        guard let birth = NativeProcessEvidence.startTime(pid),
              let process = identity(pid: pid, birth: birth), process.startedAt < sampledAt,
              let path = NativeProcessEvidence.executablePath(pid),
              let info = processInfo(pid), info.pbi_status != SZOMB,
              NativeProcessEvidence.startTime(pid) == birth else { return nil }
        return Image(path: canonical(path), identity: process, info: info)
    }

    private static func processInfo(_ pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        errno = 0
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info
    }

    private static func identity(pid: Int32, birth: NativeProcessEvidence.StartTime) -> SteamProcessIdentity? {
        guard birth.seconds > 0, birth.microseconds < 1_000_000 else { return nil }
        return SteamProcessIdentity(pid: pid, startedAt: Date(timeIntervalSince1970:
            Double(birth.seconds) + Double(birth.microseconds) / 1_000_000))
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

    private static func hasNoLiveSockets(_ pid: Int32, fdCount: UInt32, listenerIn directory: String?) -> Bool {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let count = Int(fdCount) + 16
        guard count <= Int(Int32.max) / stride else { return false }
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: count)
        let capacity = count * stride
        errno = 0
        let bytes = descriptors.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32(capacity))
        }
        guard bytes >= 0, bytes < capacity, Int(bytes).isMultiple(of: stride),
              bytes > 0 || (fdCount == 0 && errno == 0) else { return false }
        var disconnectedWineSocket = false
        for descriptor in descriptors.prefix(Int(bytes) / stride) where descriptor.proc_fdtype == PROX_FDTYPE_SOCKET {
            var socket = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, &socket, size) == size else { return false }
            if directory == nil, isNetworkSourceControl(socket.psi) { continue }
            guard socket.psi.soi_family == AF_UNIX, socket.psi.soi_qlen == 0, socket.psi.soi_incqlen == 0 else { return false }
            let unix = socket.psi.soi_proto.pri_un
            // Wine keeps a Unix message socket for each client. Even an
            // unnamed socketpair blocks cleanup if it still has a peer.
            let liveStates = Int16(SOI_S_ISCONNECTED | SOI_S_ISCONNECTING | SOI_S_ISDISCONNECTING)
            guard socket.psi.soi_state & liveStates == 0, unix.unsi_conn_so == 0, unix.unsi_conn_pcb == 0,
                  unix.unsi_caddr.ua_sun.sun_len == 0 else { return false }
            let listening = socket.psi.soi_options & Int16(SO_ACCEPTCONN) != 0
            if listening {
                guard let directory else { return false }
                var address = unix.unsi_addr.ua_sun
                let path = withUnsafeBytes(of: &address.sun_path) { bytes in
                    String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
                }
                guard path == "socket" || (path.hasPrefix("/") && canonical(path) == directory + "/socket") else { return false }
            } else {
                guard unix.unsi_addr.ua_sun.sun_len == 0 else { return false }
                if socket.psi.soi_state & Int16(SOI_S_ISDISCONNECTED) != 0 { disconnectedWineSocket = true }
            }
        }
        return directory != nil || disconnectedWineSocket
    }

    private static func isNetworkSourceControl(_ socket: socket_info) -> Bool {
        // macOS keeps this local address-selection control open even after the Wine peer is gone.
        guard socket.soi_family == AF_SYSTEM, socket.soi_kind == SOCKINFO_KERN_CTL else { return false }
        var control = socket.soi_proto.pri_kern_ctl
        return withUnsafeBytes(of: &control.kcsi_name) { bytes in
            bytes.prefix { $0 != 0 }.elementsEqual("com.apple.netsrc".utf8)
        }
    }

    private static func normalized(_ command: String) -> String {
        command.replacingOccurrences(of: "/", with: "\\").lowercased()
    }

    private static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }
}
