import Foundation
import AppKit
import CoreGraphics
import HarborCore
import os

@MainActor enum NierDisplayPreflight {
    private static let repairs = DispatchQueue(label: "local.harbor.nier-display-repair", qos: .userInitiated)
    static func run(container: ContainerRecord, requests: URL, backupRoot: URL, requestID: UUID, cancelled: @escaping @MainActor @Sendable () -> Bool) async throws -> NierDisplayRepair {
        let stopped = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try await preflight(container: container, requests: requests, backupRoot: backupRoot, requestID: requestID) {
                stopped.withLock { $0 } || cancelled()
            }
        } onCancel: { stopped.withLock { $0 = true } }
    }

    private static func preflight(container: ContainerRecord, requests: URL, backupRoot: URL, requestID: UUID,
                                  cancelled: @escaping @MainActor @Sendable () -> Bool) async throws -> NierDisplayRepair {
        // Remember even a disconnect/reconnect that returns to the same final layout.
        let displayChanged = OSAllocatedUnfairLock(initialState: false)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: nil) { _ in
            displayChanged.withLock { $0 = true }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let initialDisplay = CGMainDisplayID()
        let initialScreens = Set(NSScreen.screens.compactMap { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value })
        let (request, process) = try await launchProbe(container: container, requests: requests, requestID: requestID, cancelled: cancelled)
        let display = try await Task.detached(priority: .utility) {
            let deadline = ContinuousClock.now + .seconds(90)
            while true {
                if await cancelled() { throw CancellationError() }
                if FileManager.default.fileExists(atPath: request.completion.path) { return try request.result() }
                if !process.isRunning && process.terminationStatus != 0 {
                    throw HarborError.unavailable("显示预检无法启动，未修改游戏配置。诊断：\(request.directory.path)")
                }
                guard ContinuousClock.now < deadline else {
                    throw HarborError.unavailable("显示预检超时，未修改游戏配置。诊断：\(request.directory.path)")
                }
                try await Task.sleep(for: .milliseconds(200))
            }
        }.value
        guard !cancelled() else { throw CancellationError() }
        let currentScreens = Set(NSScreen.screens.compactMap { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value })
        guard !displayChanged.withLock({ $0 }), CGMainDisplayID() == initialDisplay, currentScreens == initialScreens else {
            throw HarborError.unavailable("检查期间显示器连接发生变化，请再次启动游戏。原配置未修改。")
        }
        // Documents may prompt for access or wait for a file provider. Never open
        // game files on AppKit's main thread. The checkpoint re-enters it briefly
        // to respect Stop tracking and display changes immediately before writes.
        let repair: NierDisplayRepair = try await withCheckedThrowingContinuation { continuation in
            // Several containers can share Documents; never interleave backup,
            // mutation or rollback for this game's files.
            repairs.async {
                do {
                    guard let documents = SteamScanner.resolve(windowsPath: display.documentsPath, prefix: container.prefix) else {
                        throw HarborError.unavailable("无法定位此环境的游戏配置目录，未修改显示设置。")
                    }
                    let result = try NierDisplayConfiguration.repair(
                        directory: URL(fileURLWithPath: documents).appendingPathComponent("My Games/NieR_Automata"),
                        target: display, backupRoot: backupRoot, isGameRunning: {
                            let running = try NierGameProcess.isRunning()
                            // Check after the blocking process scan, immediately
                            // before admitting a write. Already-started writes
                            // finish or roll back; Stop tracking cannot undo them.
                            try DispatchQueue.main.sync {
                                guard !cancelled() else { throw CancellationError() }
                                guard !displayChanged.withLock({ $0 }) else {
                                    throw HarborError.unavailable("检查期间显示器连接发生变化，请再次启动。原配置未修改。")
                                }
                            }
                            return running
                        })
                    continuation.resume(returning: result)
                } catch { continuation.resume(throwing: error) }
            }
        }
        guard !cancelled() else { throw CancellationError() }
        guard !displayChanged.withLock({ $0 }) else {
            throw HarborError.unavailable("预检期间显示器发生变化，请重新启动以再次检查。")
        }
        return repair
    }

    nonisolated private static func launchProbe(container: ContainerRecord, requests: URL, requestID: UUID,
                                               cancelled: @escaping @MainActor @Sendable () -> Bool) async throws
        -> (NierDisplayProbeRequest, Process) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    guard let source = ShippedResource.displayProbe.url() else {
                        throw HarborError.unavailable("显示预检组件缺失，请重新安装完整 Harbor 应用。")
                    }
                    let request = try NierDisplayProbeRequest.prepare(container: container, root: requests, source: source, requestID: requestID)
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: container.launcher)
                    process.arguments = ["WSS-installer", request.launcher.path]
                    process.standardOutput = FileHandle.nullDevice
                    process.standardError = FileHandle.nullDevice
                    // Ask the owner to admit the spawn from this worker after
                    // preparation. The caller holds its container reservation
                    // through the preflight, including Stop tracking.
                    try DispatchQueue.main.sync {
                        guard !cancelled() else { throw CancellationError() }
                    }
                    try process.run()
                    continuation.resume(returning: (request, process))
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}
