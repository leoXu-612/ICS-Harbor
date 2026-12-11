import Foundation
import AppKit
import HarborCore

struct LaunchProbeTarget: Sendable {
    var container: ContainerRecord
    var game: GameRecord?
    var since: Date
    var focusOnWindow = false
    var executable: String?
    var completionPath: String?
}

enum LaunchProbe {
    static func owns(_ pid: Int32, container: ContainerRecord) -> Bool {
        let root = URL(fileURLWithPath: container.layout.wineRoot).resolvingSymlinksInPath().path + "/"
        return NativeProcessEvidence.resolvedExecutablePath(pid)?.hasPrefix(root) == true
    }
    private static func resolvedEnginePath(_ container: ContainerRecord) -> String {
        URL(fileURLWithPath: container.layout.wineRoot).resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func uniqueEngineOwner(at engine: String, in containers: [ContainerRecord]) -> ContainerRecord? {
        let matches = containers.filter { resolvedEnginePath($0) == engine }
        return matches.count == 1 ? matches.first : nil
    }

    static func canActivate(_ pid: Int32, container: ContainerRecord, containers: [ContainerRecord],
                            resolvedExecutablePath: (Int32) -> String? = NativeProcessEvidence.resolvedExecutablePath) -> Bool {
        let engine = resolvedEnginePath(container)
        guard let owner = uniqueEngineOwner(at: engine, in: containers),
              owner.id == container.id, owner.wrapperPath == container.wrapperPath else { return false }
        return resolvedExecutablePath(pid)?.hasPrefix(engine + "/") == true
    }

    static func steamClients(in c: ContainerRecord, containers: [ContainerRecord]) throws -> [Int32] {
        let engine = resolvedEnginePath(c)
        guard uniqueEngineOwner(at: engine, in: containers) != nil else {
            throw HarborError.unavailable("多个环境共用同一引擎路径，无法确定 Steam 会话归属。")
        }
        return try ProcessProbe.strictEntries().filter {
            isSteamClientCommand($0.command, in: c) && owns($0.pid, container: c)
        }.map(\.pid)
    }

    private static func isSteamClientCommand(_ command: String, in container: ContainerRecord) -> Bool {
        if command.hasPrefix("/") {
            return URL(fileURLWithPath: command).resolvingSymlinksInPath() == URL(fileURLWithPath: container.steamExecutable).resolvingSymlinksInPath()
        }
        return command.replacingOccurrences(of: "/", with: "\\").lowercased() == WrapperLayout.windowsSteamExecutable.lowercased()
    }
    static func sample(_ targets: [UUID: LaunchProbeTarget]) -> [UUID: LaunchEvidence] {
        let entries = ProcessProbe.entries()
        let windows = NativeWindowEvidence.ownerPIDs(in: .largeOnScreen)
        var paths: [Int32: String] = [:]
        for entry in entries where entry.command.lowercased().contains(".exe") {
            if let path = NativeProcessEvidence.resolvedExecutablePath(entry.pid) { paths[entry.pid] = path }
        }
        var results: [UUID: LaunchEvidence] = [:]
        for (id, target) in targets {
            let container = target.container
            let engine = URL(fileURLWithPath: container.layout.wineRoot).resolvingSymlinksInPath().path + "/"
            let scoped = entries.filter { entry in paths[entry.pid]?.hasPrefix(engine) == true }
            let steam = scoped.first { isSteamClientCommand($0.command, in: container) }
            let steamFamily = scoped.filter {
                let command = $0.command.lowercased()
                return command.contains("\\steam\\") && (command.hasSuffix("\\steam.exe") || command.hasSuffix("\\steamwebhelper.exe"))
            }
            var evidence = LaunchEvidence()
            evidence.runtimeRunning = ProcessProbe.isBusy(container, entries: entries)
            evidence.steamPID = steam?.pid
            // The updater and service-error dialogs belong to steam.exe too.
            // Count the modern Steam client window, not those bootstrap windows.
            evidence.steamWindowPID = steamFamily.first { $0.command.lowercased().hasSuffix("\\steamwebhelper.exe") && windows.contains($0.pid) }?.pid
            evidence.visibleWindowPIDs = windows
            if let executable = target.executable {
                let normalized = executable.replacingOccurrences(of: "/", with: "\\").lowercased()
                let candidates = scoped.filter { $0.command.replacingOccurrences(of: "/", with: "\\").lowercased() == normalized }
                evidence.gamePID = (candidates.first { windows.contains($0.pid) } ?? candidates.first)?.pid
            }
            if let path = target.completionPath, let bytes = try? Data(contentsOf: URL(fileURLWithPath: path)), bytes.count < 32 {
                evidence.exitCode = Int(String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
            }
            if let root = target.game?.windowsGamePath?.lowercased() {
                let candidates = scoped.filter {
                    let command = $0.command.replacingOccurrences(of: "/", with: "\\").lowercased()
                    return command.hasPrefix(root + "\\") && !command.contains("crashpad_handler") && !command.contains("crashreporter")
                }
                evidence.gamePID = (candidates.first { windows.contains($0.pid) } ?? candidates.first)?.pid
            }
            if let steam {
                let start = processStartedAt(steam.pid) ?? NSRunningApplication(processIdentifier: steam.pid)?.launchDate ?? target.since
                evidence.connection = SteamSignals.connection(in: tail(container.steamRoot + "/logs/connection_log.txt"), since: start.addingTimeInterval(-2))
            }
            if let game = target.game {
                evidence.diskError = SteamSignals.hasDiskFailure(in: tail(container.steamRoot + "/logs/content_log.txt"), appID: game.appID, since: target.since)
                if let library = SteamScanner.resolve(windowsPath: game.libraryWindowsPath, prefix: container.prefix) {
                    let manifest = URL(fileURLWithPath: library + "/steamapps/appmanifest_\(game.appID).acf")
                    if let text = try? String(contentsOf: manifest, encoding: .utf8), let attributes = try? manifest.resourceValues(forKeys: [.contentModificationDateKey]) {
                        evidence.transfer = SteamSignals.transfer(in: text, recordedAt: attributes.contentModificationDate ?? target.since)
                    }
                }
            }
            results[id] = evidence
        }
        return results
    }

    private static func processStartedAt(_ pid: Int32) -> Date? {
        // Wine apps need not be registered with AppKit. Use kernel process time
        // so opening Harbor later still finds this Steam session's login event.
        guard let start = NativeProcessEvidence.startTime(pid) else { return nil }
        return Date(timeIntervalSince1970: Double(start.seconds))
    }
    private static func tail(_ path: String) -> String {
        guard let handle = FileHandle(forReadingAtPath: path) else { return "" }
        defer { try? handle.close() }
        do {
            let size = try handle.seekToEnd()
            try handle.seek(toOffset: size > 128 * 1024 ? size - 128 * 1024 : 0)
            let data = try handle.read(upToCount: 128 * 1024) ?? Data()
            return String(decoding: data, as: UTF8.self)
        } catch { return "" }
    }
}
