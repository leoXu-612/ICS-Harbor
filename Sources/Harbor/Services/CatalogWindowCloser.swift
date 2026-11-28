import CryptoKit
import Darwin
import Foundation
import HarborCore

enum CatalogWindowCloser {
    /// The caller revalidates the catalog identity immediately before dispatch.
    /// Success acknowledges ONE queued WM_CLOSE, never process exit.
    static func request(container: ContainerRecord, executable: String, hostPID: Int32, expectedStartedAt: Date) async throws {
        let path = executable.replacingOccurrences(of: "/", with: "\\")
        let parts = path.lowercased().components(separatedBy: "\\")
        guard parts.count >= 2, parts[0].utf8.count == 2, parts[0].last == ":",
              let drive = parts[0].first, drive.isASCII && drive.isLetter,
              parts.dropFirst().allSatisfy({ !$0.isEmpty && !$0.hasSuffix(".") && !$0.hasSuffix(" ") &&
                  $0.rangeOfCharacter(from: CharacterSet(charactersIn: "\"<>|:*?").union(.controlCharacters)) == nil }),
              path.utf16.count < 32767, let name = parts.last, name.hasSuffix(".exe"),
              parts[1] != "windows", !path.lowercased().contains("\\drive_c\\windows\\"), !["steam.exe", "steamwebhelper.exe", "steamservice.exe",
                  "gameoverlayui.exe", "explorer.exe", "services.exe", "wineserver.exe", "winedevice.exe",
                  "wineboot.exe", "winedbg.exe", "start.exe", "cmd.exe", "wscript.exe", "msiexec.exe",
                  "rundll32.exe", "catalog-window-close.exe"].contains(name) else {
            throw HarborError.protected("只能关闭已匹配的游戏或应用主窗口。")
        }
        let engine = URL(fileURLWithPath: container.wrapperPath + "/Contents/SharedSupport/wine")
            .resolvingSymlinksInPath()
        guard hostPID > 1, let birth = startTime(hostPID),
              Date(timeIntervalSince1970: Double(birth / 1_000_000) + Double(birth % 1_000_000) / 1_000_000) == expectedStartedAt,
              owns(hostPID, root: engine) else { throw gone }
        // The Wine server protocol is private. Enable this one read-only query
        // only for the pinned engine, including for linked wrappers.
        let dll = engine.appendingPathComponent("lib/wine/x86_64-windows/ntdll.dll")
        let digest = SHA256.hash(data: try Data(contentsOf: dll)).map { String(format: "%02x", $0) }.joined()
        guard digest == "654a39115c3fad3d57716f664a96ddcf580f1e76e852e85a6d7d42017c741ff2",
              try pinnedUUID(engine.appendingPathComponent("lib/wine/x86_64-unix/ntdll.so"), at: 1696,
                             uuid: "048CDD8F-3878-3F6C-B098-03F92BC732D5"),
              try pinnedUUID(engine.appendingPathComponent("bin/wineserver"), at: 1360,
                             uuid: "E43F00AE-7808-3F75-A8B0-86FBC941C37F") else {
            throw HarborError.unavailable("此 Wine 版本无法核实窗口进程，请从程序窗口退出。")
        }
        let fm = FileManager.default
        let bundles = [Bundle.main.resourceURL, Bundle.main.executableURL?.deletingLastPathComponent()]
        guard let payload = bundles.compactMap({ $0?.appendingPathComponent("Harbor_Harbor.bundle") })
            .compactMap({ Bundle(url: $0)?.url(forResource: "catalog-window-close", withExtension: "exe", subdirectory: "Resources") })
            .first else { throw HarborError.unavailable("缺少窗口关闭组件。") }

        // Fixed ASCII launcher argument. Executable names are UTF-16 DATA,
        // never cmd/VBS/launcher input, including names with % & or non-ASCII.
        let dir = URL(fileURLWithPath: "/private/tmp/harbor-close-" + UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: dir) }
        let helper = dir.appendingPathComponent("catalog-window-close.exe")
        try fm.copyItem(at: payload, to: helper)
        var deadline = ContinuousClock.now + .seconds(40)
        var expires = UInt64((Date().timeIntervalSince1970 + 11644473600 + 40) * 10_000_000).littleEndian
        var pid = UInt32(hostPID).littleEndian
        var bytes = Data(bytes: &expires, count: 8)
        bytes.append(Data(bytes: &pid, count: 4))
        bytes.append(contentsOf: path.data(using: .utf16LittleEndian)!)
        try bytes.write(to: dir.appendingPathComponent("request.bin"))

        let lease = try connectRunningServer(prefix: container.prefix)
        defer { Darwin.close(lease) }
        try Task.checkCancellation()
        guard startTime(hostPID) == birth, owns(hostPID, root: engine) else { throw gone }
        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: container.launcher)
        launcher.arguments = ["WSS-installer", helper.path]
        launcher.standardOutput = FileHandle.nullDevice
        launcher.standardError = FileHandle.nullDevice
        try launcher.run()

        var granted = false
        while ContinuousClock.now < deadline {
            if let byte = (try? Data(contentsOf: dir.appendingPathComponent("status")))?.first {
                switch byte {
                case 81 where granted: return // Q: PostMessageW returned TRUE
                case 65: throw HarborError.unavailable("有多个主窗口，请从程序窗口退出。")
                case 66: throw HarborError.unavailable("窗口已变化、被禁用或正在等待对话框，请在程序内操作。")
                case 78: throw gone
                default: throw HarborError.unavailable("无法核实窗口或发送关闭请求。")
                }
            }
            if !granted {
                if !launcher.isRunning && launcher.terminationStatus != 0 {
                    throw HarborError.unavailable("启动器未能运行窗口关闭组件。")
                }
                if (try? Data(contentsOf: dir.appendingPathComponent("ready"))) == Data([82]) {
                    try Task.checkCancellation()
                    guard owns(hostPID, root: engine), startTime(hostPID) == birth else { throw gone }
                    var until = UInt64((Date().timeIntervalSince1970 + 11644473600 + 2) * 10_000_000).littleEndian
                    try Data(bytes: &until, count: 8).write(to: dir.appendingPathComponent("go"), options: .atomic)
                    deadline = min(deadline, ContinuousClock.now + .seconds(3))
                    granted = true
                }
            }
            // Once dispatched, even if the target exits or the caller cancels,
            // keep the server warm until the helper arrives or the budget ends.
            // Cancellation before a grant is checked at readiness above.
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(50)) { continuation.resume() }
            }
        }
        try Task.checkCancellation()
        throw HarborError.unavailable("未及时收到窗口关闭回执；请检查程序窗口。")
    }

    private static var gone: HarborError { .unavailable("目标进程或主窗口已不存在，请刷新后重试。") }

    // Match the complete LC_UUID load command at its offset in the audited
    // x64 image. Wrapper re-signing changes the signature, not its build UUID.
    private static func pinnedUUID(_ url: URL, at offset: UInt64, uuid: String) throws -> Bool {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        try file.seek(toOffset: offset)
        var id = UUID(uuidString: uuid)!.uuid
        var command = Data([0x1b, 0, 0, 0, 24, 0, 0, 0])
        withUnsafeBytes(of: &id) { command.append(contentsOf: $0) }
        return try file.read(upToCount: command.count) == command
    }

    private static func startTime(_ pid: Int32) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_start_tvsec > 0 else { return nil }
        return info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
    }
    private static func owns(_ pid: Int32, root: URL) -> Bool {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
        return URL(fileURLWithPath: String(cString: buffer)).resolvingSymlinksInPath().path.hasPrefix(root.path + "/")
    }

    // Wine 11 accepts each socket client as a user process. Wait for its
    // initial request-fd message, then hold the connection until the ack. A
    // last-window exit cannot cause normal idle shutdown during dispatch.
    private static func connectRunningServer(prefix: String) throws -> Int32 {
        var st = stat()
        guard stat(prefix, &st) == 0 else { throw gone }
        let socketPath = "/tmp/.wine-\(getuid())/server-" + String(UInt32(bitPattern: st.st_dev), radix: 16) +
            "-" + String(st.st_ino, radix: 16) + "/socket"
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let path = Array(socketPath.utf8CString)
        guard path.count <= MemoryLayout.size(ofValue: addr.sun_path) else { throw gone }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: path.map { UInt8(bitPattern: $0) }) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw gone }
        let len = socklen_t(MemoryLayout.size(ofValue: addr))
        addr.sun_len = UInt8(len)
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              withUnsafePointer(to: &addr, { ptr in ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                  connect(fd, $0, len)
              } }) == 0 else { Darwin.close(fd); throw gone }
        var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&event, 1, 500) == 1, event.revents == POLLIN else { Darwin.close(fd); throw gone }
        return fd
    }
}
