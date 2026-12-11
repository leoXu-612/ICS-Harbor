import Foundation
import AppKit
import HarborCore

extension AppModel {
    var currentLaunch: LaunchProgress? {
        if let id = focusedLaunchID, let value = launchProgress[id] { return value }
        return launchProgress.values.filter { $0.isPending && $0.automaticDisplay != false }.sorted { $0.startedAt > $1.startedAt }.first
    }
    var pendingLaunchCount: Int { launchProgress.values.filter(\.isPending).count }
    func pendingLaunch(in containerID: UUID) -> LaunchProgress? {
        launchProgress.values.first { $0.containerID == containerID && $0.isPending }
    }
    func progress(for game: GameRecord) -> LaunchProgress? {
        launchProgress.values.filter { $0.containerID == game.containerID && $0.appID == game.appID }.max { $0.startedAt < $1.startedAt }
    }
    nonisolated static func prepareSteamLaunch(_ container: ContainerRecord, game: GameRecord?, preset: GamePreset,
                                              backupRoot: URL, bindings: [DriveBinding], prewarming: Bool = false) throws {
        try LaunchPolicy.validateSteamRuntime(container)
        let volumes = bindings.isEmpty ? [] : VolumeScanner.mounted()
        let libraries = SteamScanner.scan(container, includeGames: false, bindings: bindings, volumes: volumes).libraries
        for binding in bindings {
            let affected = libraries.filter {
                $0.drive == binding.letter.uppercased() && (prewarming || $0.windowsPath == game?.libraryWindowsPath)
            }
            guard !affected.isEmpty else { continue }
            if affected.contains(where: { !$0.isOnline }) ||
                (prewarming && DriveMapper.hasRawMapping(container: container, letter: binding.letter)) {
                throw HarborError.unavailable("\(binding.letter): 的 \(binding.volumeName) 游戏库未就绪。请连接原磁盘，或在运行环境中恢复绑定。")
            }
        }
        if !SteamScanner.nativeLibraryConflicts(libraries).isEmpty {
            throw HarborError.protected("此环境与 Mac 原生 Steam 共用游戏库。请先分开库目录，避免平台文件互相覆盖。")
        }
        let busy = ProcessProbe.isBusy(container, entries: ProcessProbe.entries())
        if let game {
            try LaunchPolicy.validate(game: game, container: container, preset: preset, busy: busy, linkedAuthorized: RuntimeControl.isAuthorized(container, root: backupRoot))
            guard let path = game.installDirectory, FileManager.default.isReadableFile(atPath: path) else { throw HarborError.unavailable("游戏目录暂时不可读。请连接原磁盘并确认权限，未触发重新下载。") }
        }
        // A cold, client-only launch restores the original baseline.
        // Showing an already-running Steam must not reset its session.
        if game != nil || !busy {
            try LaunchPolicy.apply(preset, container: container, backupRoot: backupRoot, busy: busy)
        }
    }

    func beginLaunch(container: ContainerRecord, game: GameRecord?) {
        guard steamPowerRequests[container.id] == nil else { notice = "正在切换此环境中的 Steam，请稍候。"; return }
        guard !isWorking else { errorMessage = "请等待组件准备任务完成。"; return }
        if let pending = pendingLaunch(in: container.id) {
            focusedLaunchID = pending.id; notice = "这个环境已有启动请求，已显示其进度，没有重复启动。"; return
        }
        let record = ActivityRecord(title: "启动 \(game?.name ?? "Steam")", detail: "正在检查磁盘与配置", state: .requested)
        let preset = game.map { self.preset($0.id) } ?? GamePreset()
        var progress = LaunchProgress(id: record.id, containerID: container.id, appID: game?.appID, title: game?.name ?? "Steam")
        progress.automaticDisplay = preset.showProgress; progress.warningDelay = TimeInterval(preset.waitThreshold.rawValue)
        let target = LaunchProbeTarget(container: container, game: game, since: progress.startedAt, focusOnWindow: preset.focusOnWindow)
        registerLaunch(progress, for: record, showProgress: preset.showProgress)
        notice = nil; save()
        let backupRoot = AppPaths.backups
        let bindings = state.bindings.filter { $0.containerID == container.id }
        // Feedback is already visible before the first external-disk access.
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> String? in
                do {
                    try Self.prepareSteamLaunch(container, game: game, preset: preset, backupRoot: backupRoot, bindings: bindings)
                    return nil
                } catch { return error.localizedDescription }
            }.value
            guard self.launchProgress[record.id]?.isPending == true else { return }
            if let error = result { self.failLaunch(record.id, reason: error); return }
            self.launchProgress[record.id]?.checkedFiles(at: Date())
            self.saveLaunchSnapshot(record.id)
            let existing = await Task.detached(priority: .utility) { LaunchProbe.sample([record.id: target]) }.value
            guard var progress = self.launchProgress[record.id], progress.isPending else { return }
            let evidence = existing[record.id]
            if let evidence {
                progress.observe(evidence, at: Date())
                self.launchProgress[record.id] = progress
            }
            let action = progress.actionAfterSteamProbe(evidence)
            if action != nil { self.launchTargets[record.id] = target }
            self.saveLaunchSnapshot(record.id)
            guard let action else { return }
            if case .focusExisting = action {
                self.focusLaunch(record.id); return
            }
            if game?.appID == NierDisplayConfiguration.appID {
                do {
                    self.notice = "正在检查 NieR 显示配置…"
                    let repair = try await NierDisplayPreflight.run(container: container, requests: AppPaths.requests, backupRoot: backupRoot) {
                        self.launchProgress[record.id]?.isPending != true
                    }
                    guard self.launchProgress[record.id]?.isPending == true else { return }
                    self.notice = repair.message
                    if let index = self.state.activity.firstIndex(where: { $0.id == record.id }) {
                        self.state.activity[index].log += repair.message + "\n"
                    }
                    self.save()
                } catch {
                    guard self.launchProgress[record.id]?.isPending == true else { return }
                    self.failLaunch(record.id, reason: error.localizedDescription); return
                }
            }
            self.dispatchLaunch(container: container, game: game, activityID: record.id, runtimeEnvironment: preset.runtimeEnvironment)
        }
    }
    func registerLaunch(_ progress: LaunchProgress, for record: ActivityRecord, showProgress: Bool) {
        var historyRecord = record
        historyRecord.launch = progress
        launchProgress[record.id] = progress
        focusedLaunchID = showProgress ? record.id : nil
        state.prependActivity(historyRecord)
    }

    func pollLaunches(includeIdleContainers: Bool = false) async {
        guard !isPollingLaunches else { return }; isPollingLaunches = true
        var targets = launchTargets
        if includeIdleContainers {
            for container in state.containers { targets[container.id] = LaunchProbeTarget(container: container, game: nil, since: Date()) }
        }
        guard !targets.isEmpty else { isPollingLaunches = false; return }
        let capturedTargets = targets
        let sampledAt = Date()
        let sampled = await Task.detached(priority: .utility) { LaunchProbe.sample(capturedTargets) }.value
        let now = Date()
        for (id, evidence) in sampled {
            if let target = targets[id] { publishLaunchEvidence(evidence, in: target.container.id, sampledAt: sampledAt) }
            guard var progress = launchProgress[id], launchTargets[id] != nil else { continue }
            let old = progress
            progress.observe(evidence, at: now); launchProgress[id] = progress
            if old.isPending && progress.isObservedRunning && targets[id]?.focusOnWindow == true { focusLaunch(id) }
            if progress.hasSnapshotChanges(since: old) { saveLaunchSnapshot(id) }
            if !progress.isPending && !progress.isObservedRunning { launchTargets.removeValue(forKey: id) }
        }
        isPollingLaunches = false
    }
    func saveLaunchSnapshot(_ id: UUID) {
        guard let value = launchProgress[id], let index = state.activity.firstIndex(where: { $0.id == id }) else { return }
        state.activity[index].applyLaunchSnapshot(value)
        save()
    }
    func failLaunch(_ id: UUID, reason: String) {
        launchProgress[id]?.fail(reason, at: Date())
        endLaunchTracking(id)
    }
    func stopTracking(_ id: UUID) {
        launchProgress[id]?.stop(at: Date())
        endLaunchTracking(id)
    }
    private func endLaunchTracking(_ id: UUID) {
        launchTargets.removeValue(forKey: id)
        saveLaunchSnapshot(id)
    }
    func focusLaunch(_ id: UUID, preferSteam: Bool = false) {
        guard let progress = launchProgress[id], let container = container(progress.containerID) else { return }
        if let pid = preferSteam ? progress.steamPID : (progress.targetPID ?? progress.steamPID),
           LaunchProbe.canActivate(pid, container: container, containers: state.containers),
           let app = NSRunningApplication(processIdentifier: pid) {
            _ = app.activate(options: [.activateAllWindows])
        } else { notice = "还没有观察到对应窗口。请查看启动阶段或 Steam 的提示。" }
    }
    func presentProgress(_ id: UUID) { focusedLaunchID = id; section = .activity }
    func dismissProgress() { focusedLaunchID = nil }
}
