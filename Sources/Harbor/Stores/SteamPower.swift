import Foundation
import HarborCore

extension AppModel {
    var installedSteamEnvironments: [ContainerRecord] {
        state.containers.filter { runtime[$0.id]?.hasSteam == true }
    }

    func steamPowerDisabled(_ c: ContainerRecord) -> Bool {
        let clientOn = containerSignals[c.id]?.steamPID != nil
        if steamPowerRequests[c.id] != nil || containerSignals[c.id] == nil || isWorking(in: c.id) { return true }
        if !clientOn && steamLibraryPrewarm.phase(in: c) != nil { return true }
        return !clientOn && (runtime[c.id]?.hasSteam != true || hasLibraryConflict(c))
    }

    func setSteamPower(_ on: Bool, in c: ContainerRecord, silently: Bool = false) {
        guard container(c.id) == c, !steamPowerDisabled(c), let displayed = containerSignals[c.id],
              on != (displayed.steamPID != nil) else { return }
        if !on, let pid = displayed.steamPID {
            requestSteamExit(c, displayedPID: pid)
            return
        }
        guard let owner = reserveTask(in: c.id, title: "启动 Steam · " + c.name) else { return }
        steamPowerRequests[c.id] = on
        let bindings = state.bindings.filter { $0.containerID == c.id }
        Task {
            var handedToPrewarm = false
            defer { if !handedToPrewarm { finishSteamPowerStart(in: c, owner: owner) } }
            var sent: UUID?
            do {
                let containers = state.containers
                let initial = try await Task.detached(priority: .userInitiated) {
                    try LaunchProbe.steamClients(in: c, containers: containers)
                }.value
                guard container(c.id) == c, taskRegistry.owns(owner) else { return }
                guard initial.isEmpty else {
                    recordSteamPresence(initial, in: c.id)
                    notice = "Steam 状态已改变，已更新开关。"
                    return
                }
                let backups = self.paths.backups
                try await Task.detached(priority: .utility) {
                    try Self.prepareSteamLaunch(c, game: nil, preset: GamePreset(), backupRoot: backups,
                                                bindings: bindings, prewarming: silently)
                }.value
                guard container(c.id) == c, taskRegistry.owns(owner) else { return }
                if silently {
                    let confirmed = await Task.detached(priority: .userInitiated) {
                        SteamExitProbe.clients(in: [c], containers: containers, sampledAt: Date())[c.id]
                    }.value
                    guard state.containers == containers, taskRegistry.owns(owner) else { return }
                    switch confirmed {
                    case .absent:
                        try await startSteamLibraryPrewarm(in: c, owner: owner)
                        handedToPrewarm = true
                    case .running(let client):
                        recordSteamPresence([client.pid], in: c.id)
                    default:
                        throw HarborError.unavailable("无法确认 Steam 预热所用的 Wine 环境。")
                    }
                    return
                }
                guard let requestID = await dispatchSteamStart(in: c, owner: owner) else { return }
                sent = requestID
                let sentAt = Date()
                let deadline = ContinuousClock.now + .seconds(60)
                while ContinuousClock.now < deadline {
                    try await Task.sleep(for: .seconds(2))
                    if let sample = polling.steamSamples[c.id], sample.date >= sentAt,
                       case .running(let client) = sample.observation {
                        recordSteamPresence([client.pid], in: c.id)
                        let message = "「" + c.name + "」中的 Steam " + "已启动。"
                        finishSteamRequest(requestID, succeeded: true, message: message)
                        notice = message
                        return
                    }
                    if let failed = state.activity.first(where: { $0.id == requestID && $0.state == .failed }) {
                        notice = failed.detail
                        return
                    }
                }
                let message = "尚未检测到 Steam 客户端，请检查启动记录。"
                finishSteamRequest(requestID, succeeded: false, message: message)
                notice = message
            } catch {
                if let sent { finishSteamRequest(sent, succeeded: false, message: error.localizedDescription) }
                if silently { notice = error.localizedDescription }
                else { errorMessage = error.localizedDescription }
            }
        }
    }

    func recordSteamPresence(_ pids: [Int32], in id: UUID) {
        var signal = containerSignals[id] ?? LaunchEvidence()
        signal.steamPID = pids.first
        if pids.isEmpty { signal.steamWindowPID = nil; signal.connection = .unknown }
        if containerSignals[id] != signal { containerSignals[id] = signal }
    }

    private func finishSteamPowerStart(in c: ContainerRecord, owner: TaskOwner, revealPrewarm: Bool = true) {
        guard taskRegistry.owns(owner) else { return }
        steamPowerRequests.removeValue(forKey: c.id)
        taskRegistry.release(owner)
        if pendingSteamReveal.remove(c.id) != nil,
           (revealPrewarm && steamLibraryPrewarm.phase(in: c) != nil) || containerSignals[c.id]?.steamPID != nil {
            showRunningSteam(c)
        }
    }

    private func startSteamLibraryPrewarm(in c: ContainerRecord, owner: TaskOwner) async throws {
        let title = "预热 Steam 游戏库 · " + c.name
        var request = ActivityRecord(title: title, detail: SteamLibraryPrewarm.Phase.starting.title, state: .requested)
        request.id = owner.id
        state.prependActivity(request)
        save()
        do {
            try await steamLibraryPrewarm.start(in: c) { [weak self] phase in
                guard let self, phase.hasLibrary || !phase.isActive, self.taskRegistry.owns(owner) else { return }
                self.finishSteamRequest(owner.id, succeeded: phase.hasLibrary, message: phase.title)
                self.finishSteamPowerStart(in: c, owner: owner, revealPrewarm: phase.hasLibrary)
            }
        } catch {
            finishSteamRequest(request.id, succeeded: false, message: error.localizedDescription)
            throw error
        }
        Task { await syncObservations() }
    }

    private func dispatchSteamStart(in c: ContainerRecord, owner: TaskOwner) async -> UUID? {
        var record = ActivityRecord(title: "启动 Steam · " + c.name,
                                    detail: "等待客户端响应", state: .requested)
        record.id = owner.id
        let request = record
        state.prependActivity(request)
        let requests = paths.requests
        do {
            let command = try await Task.detached(priority: .userInitiated) {
                try SteamClientCommand.command(.open, in: c, requestID: request.id, requests: requests)
            }.value
            guard await run(title: request.title, containerID: c.id, owner: owner, executable: command.executable,
                            arguments: command.arguments, success: request.detail, requested: true, activityID: request.id,
                            authorized: { self.container(c.id) == c && self.steamPowerRequests[c.id] == true }) else { return nil }
            return request.id
        } catch {
            finishSteamRequest(request.id, succeeded: false, message: error.localizedDescription)
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func showRunningSteam(_ c: ContainerRecord) {
        guard container(c.id) == c, let owner = reserveTask(in: c.id, title: "显示 Steam · " + c.name) else { return }
        revealingSteam.insert(c.id)
        let containers = state.containers, fileID = UUID()
        preparingCommandFiles.insert(fileID)
        Task {
            defer {
                preparingCommandFiles.remove(fileID)
                revealingSteam.remove(c.id)
                taskRegistry.release(owner)
            }
            if let result = await steamLibraryPrewarm.reveal(in: c) {
                notice = result.title
                return
            }
            do {
                let command = try await Task.detached(priority: .userInitiated) {
                    let observation = SteamExitProbe.clients(in: [c], containers: containers, sampledAt: Date())[c.id]
                    guard case .running(let client) = observation else {
                        throw HarborError.unavailable("Steam 状态已改变，请刷新会话。")
                    }
                    return try SteamExitProbe.clientCommand(in: c, client: client, action: .showLibrary, requestID: fileID, requests: self.paths.requests)
                }.value
                guard state.containers == containers, taskRegistry.owns(owner) else { return }
                await run(title: "显示 Steam · " + c.name, containerID: c.id, owner: owner, executable: command.executable,
                          arguments: command.arguments, success: "已请求显示 Steam 游戏库。", requested: true,
                          authorized: { self.state.containers == containers && self.revealingSteam.contains(c.id) })
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func finishSteamRequest(_ id: UUID, succeeded: Bool, message: String) {
        guard let i = state.activity.firstIndex(where: { $0.id == id }) else { return }
        state.activity[i].state = succeeded ? .succeeded : .failed
        state.activity[i].detail = message
        save()
    }
}
