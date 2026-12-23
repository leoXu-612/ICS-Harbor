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
        try validateSteamLaunchFiles(container, game: game, preset: preset, backupRoot: backupRoot,
                                     bindings: bindings, prewarming: prewarming)
        try applySteamLaunchGraphics(container, game: game, preset: preset, backupRoot: backupRoot)
    }

    private nonisolated static func validateSteamLaunchFiles(_ container: ContainerRecord, game: GameRecord?, preset: GamePreset,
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
        if let game {
            try LaunchPolicy.validate(game: game, container: container, preset: preset, busy: false,
                                      linkedAuthorized: RuntimeControl.isAuthorized(container, root: backupRoot))
            guard let path = game.installDirectory, FileManager.default.isReadableFile(atPath: path) else { throw HarborError.unavailable("游戏目录暂时不可读。请连接原磁盘并确认权限，未触发重新下载。") }
        }
    }

    private nonisolated static func applySteamLaunchGraphics(_ container: ContainerRecord, game: GameRecord?, preset: GamePreset,
                                                              backupRoot: URL, observedRunning: Bool? = nil, shaderCacheDirectory: URL? = nil) throws {
        // A cold, client-only launch restores the original baseline.
        // Showing an already-running Steam must not reset its session.
        if game == nil, observedRunning ?? RuntimeMaintenance.isBusyForGraphics(container) { return }
        if preset.modifiesRuntime {
            try RuntimeMaintenance.requireIdle(container, message: "此容器仍有后台进程。先在游戏内保存并退出 Steam，再应用预设。Harbor 不会中断正在运行的游戏。")
        }
        try RuntimeMaintenance.applyGraphics(preset, container: container, backupRoot: backupRoot,
                                             leaveBusyConfiguration: game == nil, shaderCacheDirectory: shaderCacheDirectory)
    }

    nonisolated static func observeLaunch(_ target: LaunchProbeTarget, id: UUID,
                                          admission: CatalogLaunchAdmission?) throws -> LaunchEvidence {
        let snapshot = try NativeObservationSnapshot.capture()
        try admission?.requireAbsent(in: snapshot)
        guard let evidence = LaunchProbe.sample([id: target], snapshot: snapshot)[id] else {
            throw HarborError.unavailable("无法确认启动目标，请刷新后重试。")
        }
        if admission != nil { try CatalogLaunchAdmission.requireAbsent(nil, evidence: evidence) }
        return evidence
    }

    func launchRequestIsCurrent(_ owner: TaskOwner, container: ContainerRecord, record: CatalogRecord?,
                                admission: CatalogLaunchAdmission?) -> Bool {
        owner.containerID == container.id && taskRegistry.owns(owner)
            && launchProgress[owner.id]?.isPending == true && self.container(container.id) == container
            && record.map(stillRegistered) != false
            && admission.map { $0.containers == state.containers && liveCatalogProcesses[$0.key] == nil } != false
    }

    func beginLaunch(container: ContainerRecord, game: GameRecord?, catalogAdmission: CatalogLaunchAdmission? = nil) {
        guard steamPowerRequests[container.id] == nil else { notice = "正在切换此环境中的 Steam，请稍候。"; return }
        guard self.container(container.id) == container else { return }
        if let pending = pendingLaunch(in: container.id) {
            focusedLaunchID = pending.id; notice = "这个环境已有启动请求，已显示其进度，没有重复启动。"; return
        }
        let preset = game.map { self.preset($0.id) } ?? GamePreset()
        if let game, game.appID == LaunchPolicy.unbeatableAppID, game.containerID == container.id,
           game.availability == .ready, container.origin == .managed, preset.unbeatableCompatibility == nil, canPersist {
            guard let choice = Panels.chooseUnbeatableCompatibility() else { return }
            var selected = preset
            selected.unbeatableCompatibility = choice
            Task {
                guard await savePreset(selected, for: game, replacing: preset),
                      self.preset(game.id) == selected, !self.terminating else { return }
                self.beginLaunch(container: container, game: game, catalogAdmission: catalogAdmission)
            }
            return
        }
        let record = ActivityRecord(title: "启动 \(game?.name ?? "Steam")", detail: "正在检查磁盘与配置", state: .requested)
        guard let owner = reserveTask(in: container.id, id: record.id, title: record.title) else {
            errorMessage = "请等待组件准备任务完成。"; return
        }
        var progress = LaunchProgress(id: record.id, containerID: container.id, appID: game?.appID, title: game?.name ?? "Steam")
        progress.automaticDisplay = preset.showProgress; progress.warningDelay = TimeInterval(preset.waitThreshold.rawValue)
        let target = LaunchProbeTarget(container: container, game: game, since: progress.startedAt, focusOnWindow: preset.focusOnWindow)
        registerLaunch(progress, for: record, showProgress: preset.showProgress)
        notice = nil; save()
        let backupRoot = self.paths.backups
        let bindings = state.bindings.filter { $0.containerID == container.id }
        let catalogRecord = game.map(CatalogRecord.steam)
        // Feedback is already visible before the first external-disk access.
        Task {
            defer { taskRegistry.release(owner) }
            let isCurrent: @MainActor @Sendable () -> Bool = {
                !self.terminating && self.launchRequestIsCurrent(owner, container: container, record: catalogRecord, admission: catalogAdmission)
                    && self.state.bindings.filter { $0.containerID == container.id } == bindings
                    && (game?.appID != LaunchPolicy.unbeatableAppID || game.map { self.preset($0.id) } == preset)
            }
            @MainActor func checkRequest() throws {
                guard isCurrent() else {
                    throw HarborError.unavailable("启动目标或运行环境已改变，请重新选择。")
                }
            }
            do {
                let evidence = try await Task.detached(priority: .userInitiated) {
                    try Self.validateSteamLaunchFiles(container, game: game, preset: preset, backupRoot: backupRoot, bindings: bindings)
                    return try Self.observeLaunch(target, id: record.id, admission: catalogAdmission)
                }.value
                try checkRequest()
                guard var progress = self.launchProgress[record.id] else { return }
                let now = Date()
                progress.checkedFiles(at: now)
                progress.observe(evidence, at: now)
                self.launchProgress[record.id] = progress
                self.saveLaunchSnapshot(record.id)
                guard let action = progress.actionAfterSteamProbe(evidence) else { return }
                if case .focusExisting = action {
                    self.launchTargets[record.id] = target
                    self.focusLaunch(record.id)
                    return
                }
                if preset.usesUnbeatableEngine,
                   try await self.prepareUnbeatableEngine(in: container, owner: owner, authorized: isCurrent) {
                    try checkRequest()
                    // The initial download may have taken minutes. Check the
                    // selected disk and game again before changing the session.
                    try await Task.detached(priority: .userInitiated) {
                        try Self.validateSteamLaunchFiles(container, game: game, preset: preset, backupRoot: backupRoot, bindings: bindings)
                        try catalogAdmission?.requireAbsent(in: NativeObservationSnapshot.capture())
                    }.value
                    try checkRequest()
                }
                let cache: (directory: URL, lease: StorageMaintenance.CacheUse)?
                if preset.dxmtShaderCache == .enabled {
                    cache = try await storage.prepareShaderCache(for: container.id)
                } else {
                    cache = nil
                }
                // Bridge preparation to dispatch, even while the display preflight is suspended.
                // Afterward the task registry and a fresh Wine check protect the session's cache.
                defer { withExtendedLifetime(cache?.lease) {} }
                try checkRequest()
                let directory = cache?.directory
                let environment = try await Task.detached(priority: .userInitiated) {
                    try Self.applySteamLaunchGraphics(container, game: game, preset: preset, backupRoot: backupRoot,
                                                       observedRunning: evidence.runtimeRunning || evidence.steamPID != nil,
                                                       shaderCacheDirectory: directory)
                    return try preset.runtimeEnvironment(shaderCacheDirectory: directory)
                }.value
                try checkRequest()
                if let game, game.appID == NierDisplayConfiguration.appID {
                    self.notice = "正在检查 NieR 显示配置…"
                    let repair = try await NierDisplayPreflight.run(container: container, requests: self.paths.requests, backupRoot: backupRoot, requestID: record.id) {
                        !isCurrent()
                    }
                    try checkRequest()
                    self.notice = repair.message
                    if let index = self.state.activity.firstIndex(where: { $0.id == record.id }) {
                        self.state.activity[index].log += repair.message + "\n"
                    }
                    self.save()
                    // The display probe can await user permission. Only refresh process
                    // admission after that wait. File validation already ran for this request.
                    let finalAdmission = catalogAdmission ?? CatalogLaunchAdmission(
                        key: game.id, games: games, applications: applications, containers: state.containers)
                    try await Task.detached(priority: .userInitiated) {
                        try finalAdmission.requireAbsent(in: NativeObservationSnapshot.capture())
                    }.value
                    try checkRequest()
                }
                await self.dispatchLaunch(container: container, game: game, activityID: record.id, owner: owner,
                                          target: target, runtimeEnvironment: environment,
                                          unbeatableCompatibility: preset.usesUnbeatableEngine, authorized: isCurrent)
            } catch {
                guard self.launchProgress[record.id]?.isPending == true else { return }
                self.failLaunch(record.id, reason: error.localizedDescription)
            }
        }
    }
    func registerLaunch(_ progress: LaunchProgress, for record: ActivityRecord, showProgress: Bool) {
        var historyRecord = record
        historyRecord.launch = progress
        launchProgress[record.id] = progress
        focusedLaunchID = showProgress ? record.id : nil
        state.prependActivity(historyRecord)
    }

    func publishLaunchObservations(_ sampled: [UUID: LaunchEvidence], targets: [UUID: LaunchProbeTarget], sampledAt: Date) {
        let now = Date()
        for (id, evidence) in sampled {
            if let target = targets[id], id == target.container.id { publishLaunchEvidence(evidence, in: id, sampledAt: sampledAt) }
            guard var progress = launchProgress[id], launchTargets[id] != nil else { continue }
            let old = progress
            progress.observe(evidence, at: now); launchProgress[id] = progress
            if old.isPending && progress.isObservedRunning && targets[id]?.focusOnWindow == true { focusLaunch(id) }
            if progress.hasSnapshotChanges(since: old) { saveLaunchSnapshot(id) }
            if !progress.isPending && !progress.isObservedRunning { launchTargets.removeValue(forKey: id) }
        }
    }
    func saveLaunchSnapshot(_ id: UUID) {
        guard let value = launchProgress[id], let index = state.activity.firstIndex(where: { $0.id == id }) else { return }
        state.activity[index].applyLaunchSnapshot(value)
        save()
    }
    func failLaunch(_ id: UUID, reason: String) {
        _ = taskRegistry.revokeSpawn(for: id)
        launchProgress[id]?.fail(reason, at: Date())
        endLaunchTracking(id)
    }
    func canStopTracking(_ id: UUID) -> Bool {
        guard let progress = launchProgress[id], progress.isPending else { return false }
        return !progress.isInstaller || (launchTargets[id] == nil && !taskRegistry.hasCommittedSpawn(for: id))
    }

    func stopTracking(_ id: UUID) {
        guard canStopTracking(id) else { return }
        let revoked = taskRegistry.revokeSpawn(for: id)
        guard revoked || launchProgress[id]?.isInstaller != true else { return }
        launchProgress[id]?.stop(at: Date())
        endLaunchTracking(id)
    }
    private func endLaunchTracking(_ id: UUID) {
        launchTargets.removeValue(forKey: id)
        saveLaunchSnapshot(id)
    }
    func focusLaunch(_ id: UUID, preferSteam: Bool = false) {
        guard let progress = launchProgress[id], progress.isPending || progress.isObservedRunning,
              let container = container(progress.containerID) else { return }
        let containers = state.containers
        let focusingSteam = preferSteam || progress.targetPID == nil
        guard let pid = focusingSteam ? progress.steamPID : progress.targetPID,
              let seenAt = focusingSteam ? progress.checkedAt : progress.lastProcessSeenAt else {
            notice = "还没有观察到对应窗口。请查看启动阶段或 Steam 的提示。"
            return
        }
        Task {
            let identity = await Task.detached(priority: .userInitiated) { () -> RuntimeMaintenance.ProcessIdentity? in
                // The PID must have existed when this launch observed it.
                guard let identity = RuntimeMaintenance.ProcessIdentity.read(pid, before: seenAt),
                      NativeWindowEvidence.ownerPIDs(in: .all).contains(pid),
                      LaunchProbe.canActivate(pid, container: container, containers: containers,
                                              resolvedExecutablePath: { _ in identity.executable }),
                      RuntimeMaintenance.ProcessIdentity.read(pid, before: seenAt) == identity else { return nil }
                return identity
            }.value
            guard !Task.isCancelled, state.containers == containers, let current = launchProgress[id],
                  current.startedAt == progress.startedAt, current.containerID == container.id,
                  current.isPending || current.isObservedRunning,
                  (preferSteam ? current.steamPID : (current.targetPID ?? current.steamPID)) == pid else { return }
            if let identity, activateVerifiedFocus(identity) { return }
            notice = "还没有观察到对应窗口。请查看启动阶段或 Steam 的提示。"
        }
    }

    func activateVerifiedFocus(_ identity: RuntimeMaintenance.ProcessIdentity) -> Bool {
        guard !Task.isCancelled, let app = NSRunningApplication(processIdentifier: identity.pid),
              NativeProcessEvidence.startTime(identity.pid) == identity.birth else { return false }
        return app.activate(options: [.activateAllWindows])
    }
    func presentProgress(_ id: UUID) { focusedLaunchID = id; section = .activity }
    func dismissProgress() { focusedLaunchID = nil }
}
