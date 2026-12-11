import Darwin
import Foundation
import HarborCore
import Observation
import OSLog

@MainActor @Observable
final class SteamLibraryPrewarm {
    enum Phase: String {
        case starting, loading = "W", checkingLibrary = "C", ready = "R", visible = "V"
        case wrongDrive = "P", refused = "I", launchFailed = "E", timedOut = "T", windowLost = "L", ended = "X"

        var isActive: Bool {
            switch self {
            case .starting, .loading, .checkingLibrary, .ready, .visible: return true
            default: return false
            }
        }

        var hasLibrary: Bool { self == .ready || self == .visible }

        var title: String {
            switch self {
            case .starting, .loading, .checkingLibrary: return "正在预热 Steam 游戏库"
            case .ready: return "Steam 游戏库已在后台就绪"
            case .visible: return "Steam 游戏库已就绪"
            case .wrongDrive: return "预热组件未能确认 Wine 盘符。"
            case .refused: return "预热组件未能确认 Steam 已退出或启动器不可用。"
            case .launchFailed: return "预热组件未能启动 Steam。"
            case .timedOut: return "未能确认游戏库就绪。请打开 Steam 检查更新或登录。"
            case .windowLost: return "预热的 Steam 窗口已关闭。"
            case .ended: return "Steam 预热会话已结束。"
            }
        }
    }

    enum Reveal: String {
        case shown, opened, unfocused, unavailable

        var title: String {
            switch self {
            case .shown: return "已显示 Steam 游戏库。"
            case .opened: return "已显示 Steam 窗口。"
            case .unfocused: return "Steam 窗口已请求恢复。请从 Wine 窗口切换到 Steam。"
            case .unavailable: return "未能显示预热窗口。请检查 Steam 的登录或更新提示。"
            }
        }
    }

    private struct Session {
        let container: ContainerRecord
        let directory: URL
        let launched: ContinuousClock.Instant
    }

    private var phase: Phase?
    @ObservationIgnored private var session: Session?
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var sequence: UInt64 = 0
    private let logger = Logger(subsystem: "local.harbor.desktop", category: "steam-prewarm")

    func phase(in container: ContainerRecord) -> Phase? {
        guard let phase, phase.isActive, session?.container.id == container.id,
              session?.container.wrapperPath == container.wrapperPath else { return nil }
        return phase
    }

    func start(in container: ContainerRecord, onChange: @escaping @MainActor (Phase) -> Void) throws {
        let fm = FileManager.default
        guard session == nil, let resource = ShippedResource.steamLibraryPrewarm.url() else {
            throw HarborError.unavailable("缺少 Steam 游戏库预热组件。")
        }
        let identity = try Self.identity(in: container)
        // The wrapper's compatibility entry receives one generated ASCII filename.
        // No account data, user argv, or prefix mutation is part of the protocol.
        let directory = URL(fileURLWithPath: "/private/tmp/harbor-steam-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let helper = directory.appendingPathComponent(ShippedResource.steamLibraryPrewarm.rawValue)
        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: container.launcher)
        launcher.arguments = ["WSS-installer", helper.path]
        launcher.standardOutput = FileHandle.nullDevice
        launcher.standardError = FileHandle.nullDevice
        do {
            try fm.copyItem(at: resource, to: helper)
            try Self.write(identity, named: "identity", in: directory)
            try Self.renewLease(in: directory)
            try launcher.run()
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
        let started = Session(container: container, directory: directory, launched: .now)
        session = started
        phase = .starting
        logger.info("Started Steam Library prewarm")
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.session?.directory == directory else { return }
                do {
                    let next = Self.readPhase(in: directory)
                    if let next, next != self.phase {
                        self.phase = next
                        let elapsed = Self.milliseconds(since: started.launched)
                        self.logger.info("Prewarm phase \(next.rawValue, privacy: .public) at \(elapsed) ms")
                        onChange(next)
                        if !next.isActive { self.stop(); return }
                    }
                    if self.phase == .starting {
                        if !launcher.isRunning && launcher.terminationStatus != 0 {
                            throw HarborError.unavailable(Phase.refused.title)
                        }
                        if Self.milliseconds(since: started.launched) >= 180_000 {
                            onChange(.timedOut)
                            self.stop()
                            return
                        }
                    } else if !Self.hasRecentPulse(in: directory) {
                        onChange(.ended)
                        self.stop()
                        return
                    }
                    try Self.renewLease(in: directory)
                } catch {
                    onChange(.refused)
                    self.stop()
                    return
                }
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
            }
        }
    }

    func reveal(in container: ContainerRecord) async -> Reveal? {
        guard let phase = phase(in: container), let session else { return nil }
        sequence += 1
        let token = sequence
        let started = ContinuousClock.now
        let wait = phase.hasLibrary ? 2.5 : 30.0
        let deadline = started + .milliseconds(Int64(wait * 1_000))
        do {
            // The click issues only this atomic write. The resident helper already
            // holds the original Steam process and selected window in its prefix.
            try Self.write([token, Self.expires(after: wait)], named: "reveal", in: session.directory)
            while ContinuousClock.now < deadline {
                for outcome in [Reveal.shown, .opened, .unfocused] {
                    if Self.readToken(named: outcome.rawValue, in: session.directory) == token {
                        let elapsed = Self.milliseconds(since: started)
                        logger.info("Steam reveal \(outcome.rawValue, privacy: .public) in \(elapsed) ms")
                        return outcome
                    }
                }
                guard self.session?.directory == session.directory else { break }
                try await Task.sleep(for: .milliseconds(40))
            }
        } catch {
            logger.error("Steam reveal signal failed")
        }
        logger.info("Steam reveal did not receive a foreground acknowledgment")
        return .unavailable
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
        if let session {
            // Removing the lease stops the helper, including when Steam is still
            // running. An unclean Harbor exit is covered by the lease deadline.
            try? FileManager.default.removeItem(at: session.directory)
        }
        phase = nil
        session = nil
    }

    private static func identity(in container: ContainerRecord) throws -> [UInt64] {
        func canonical(_ path: String) -> String {
            URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        }
        func inode(_ path: String, kind: mode_t) -> UInt64? {
            var info = stat()
            guard stat(path, &info) == 0, info.st_mode & S_IFMT == kind, info.st_ino != 0 else { return nil }
            return info.st_ino
        }
        let prefix = canonical(container.prefix)
        let expectedDrive = prefix + "/drive_c"
        let drive = canonical(expectedDrive)
        let steam = canonical(container.steamExecutable)
        guard drive == expectedDrive,
              let mappedDrive = SteamScanner.resolve(windowsPath: "C:\\", prefix: container.prefix),
              canonical(mappedDrive) == drive,
              steam.hasPrefix(drive + "/"), let driveID = inode(drive, kind: S_IFDIR),
              let steamID = inode(steam, kind: S_IFREG) else {
            throw HarborError.unavailable("无法确认 Steam 预热所用的 Wine 盘符。")
        }
        // Wine's FileStatInformation reports st_ino as the Windows file index.
        // Require both the drive directory and Steam image to agree in Win32.
        return [driveID, steamID]
    }

    private static func hasRecentPulse(in directory: URL) -> Bool {
        let file = directory.appendingPathComponent("phase")
        guard let date = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date else { return false }
        return Date().timeIntervalSince(date) < 8
    }

    private static func readPhase(in directory: URL) -> Phase? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("phase")), data.count == 1 else { return nil }
        return Phase(rawValue: String(decoding: data, as: UTF8.self))
    }

    private static func readToken(named name: String, in directory: URL) -> UInt64? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)), data.count == 8 else { return nil }
        return data.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
    }

    private static func expires(after seconds: Double) -> UInt64 {
        UInt64((Date().timeIntervalSince1970 + 11_644_473_600 + seconds) * 10_000_000)
    }

    private static func renewLease(in directory: URL) throws {
        try write([expires(after: 8)], named: "lease", in: directory)
    }

    private static func write(_ words: [UInt64], named name: String, in directory: URL) throws {
        var encoded = words.map(\.littleEndian)
        try encoded.withUnsafeMutableBytes { bytes in
            try Data(bytes).write(to: directory.appendingPathComponent(name), options: .atomic)
        }
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int64 {
        let elapsed = start.duration(to: .now).components
        return elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
    }
}
