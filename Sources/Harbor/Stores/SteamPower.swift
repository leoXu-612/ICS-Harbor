import Foundation
import HarborCore

extension AppModel {
    var installedSteamEnvironments: [ContainerRecord] {
        state.containers.filter { runtime[$0.id]?.hasSteam == true }
    }

    func steamPowerDisabled(_ c: ContainerRecord) -> Bool {
        let clientOn = containerSignals[c.id]?.steamPID != nil
        if steamPowerRequests[c.id] != nil || containerSignals[c.id] == nil || isWorking { return true }
        if !clientOn && steamLibraryPrewarm.phase(in: c) != nil { return true }
        if let launch = pendingLaunch(in: c.id), !launch.isSteamClient || !clientOn { return true }
        return !clientOn && (runtime[c.id]?.hasSteam != true || hasLibraryConflict(c))
    }

    func setSteamPower(_ on: Bool, in c: ContainerRecord, silently: Bool = false) {
        guard !steamPowerDisabled(c), let displayed = containerSignals[c.id],
              on != (displayed.steamPID != nil) else { return }
        if !on, let pid = displayed.steamPID {
            requestSteamExit(c, displayedPID: pid)
            return
        }
        steamPowerRequests[c.id] = on
        let bindings = state.bindings.filter { $0.containerID == c.id }
        Task {
            defer {
                steamPowerRequests.removeValue(forKey: c.id)
                if pendingSteamReveal.remove(c.id) != nil,
                   steamLibraryPrewarm.phase(in: c) != nil || containerSignals[c.id]?.steamPID != nil {
                    showRunningSteam(c)
                }
            }
            var sent: UUID?
            do {
                let containers = state.containers
                let initial = try await Task.detached(priority: .userInitiated) {
                    try LaunchProbe.steamClients(in: c, containers: containers)
                }.value
                guard container(c.id)?.wrapperPath == c.wrapperPath, !isWorking else { return }
                if pendingLaunch(in: c.id) != nil { return }
                guard initial.isEmpty else {
                    recordSteamPresence(initial, in: c.id)
                    notice = "Steam 状态已改变，已更新开关。"
                    return
                }
                let backups = AppPaths.backups
                try await Task.detached(priority: .utility) {
                    try Self.prepareSteamLaunch(c, game: nil, preset: GamePreset(), backupRoot: backups,
                                                bindings: bindings, prewarming: silently)
                }.value
                guard !isWorking, container(c.id)?.wrapperPath == c.wrapperPath else { return }
                if silently {
                    let confirmed = await Task.detached(priority: .userInitiated) {
                        SteamExitProbe.clients(in: [c], containers: containers, sampledAt: Date())[c.id]
                    }.value
                    guard state.containers == containers, !isWorking, pendingLaunch(in: c.id) == nil else { return }
                    switch confirmed {
                    case .absent:
                        try startSteamLibraryPrewarm(in: c)
                    case .running(let client):
                        recordSteamPresence([client.pid], in: c.id)
                    default:
                        throw HarborError.unavailable("无法确认 Steam 预热所用的 Wine 环境。")
                    }
                    return
                }
                let requestID = try dispatchSteamStart(in: c)
                sent = requestID
                let deadline = ContinuousClock.now + .seconds(60)
                while ContinuousClock.now < deadline {
                    try await Task.sleep(for: .seconds(1))
                    let clients = try await Task.detached(priority: .utility) {
                        try LaunchProbe.steamClients(in: c, containers: containers)
                    }.value
                    if !clients.isEmpty {
                        recordSteamPresence(clients, in: c.id)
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
        containerSignals[id] = signal
    }

    private func startSteamLibraryPrewarm(in c: ContainerRecord) throws {
        let title = "预热 Steam 游戏库 · " + c.name
        let request = ActivityRecord(title: title, detail: SteamLibraryPrewarm.Phase.starting.title, state: .requested)
        try steamLibraryPrewarm.start(in: c) { [weak self] phase in
            guard let self, let index = self.state.activity.firstIndex(where: { $0.id == request.id }),
                  self.state.activity[index].state == .requested else { return }
            if phase.hasLibrary || !phase.isActive {
                self.finishSteamRequest(request.id, succeeded: phase.hasLibrary, message: phase.title)
            }
        }
        state.prependActivity(request)
        save()
        Task { await pollSteamExits() }
    }

    private func dispatchSteamStart(in c: ContainerRecord) throws -> UUID {
        let command = try SteamClientCommand.command(.open, in: c)
        let request = ActivityRecord(title: "启动 Steam · " + c.name,
                                     detail: "等待客户端响应", state: .requested)
        state.prependActivity(request)
        run(title: request.title, executable: command.executable, arguments: command.arguments,
            success: request.detail, requested: true, activityID: request.id)
        return request.id
    }

    func showRunningSteam(_ c: ContainerRecord) {
        guard !isWorking, steamPowerRequests[c.id] == nil, revealingSteam.insert(c.id).inserted else { return }
        let containers = state.containers
        Task {
            defer { revealingSteam.remove(c.id) }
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
                    return try SteamExitProbe.clientCommand(in: c, client: client, action: .showLibrary)
                }.value
                guard state.containers == containers, !isWorking, steamPowerRequests[c.id] == nil else { return }
                run(title: "显示 Steam · " + c.name, executable: command.executable, arguments: command.arguments,
                    success: "已请求显示 Steam 游戏库。", requested: true)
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
