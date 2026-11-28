import Foundation
import HarborCore

extension AppModel {
    var installedSteamEnvironments: [ContainerRecord] {
        state.containers.filter { runtime[$0.id]?.hasSteam == true }
    }

    func steamPowerDisabled(_ c: ContainerRecord) -> Bool {
        let clientOn = containerSignals[c.id]?.steamPID != nil
        if steamPowerRequests[c.id] != nil || containerSignals[c.id] == nil || isWorking { return true }
        if let launch = pendingLaunch(in: c.id), !launch.isSteamClient || !clientOn { return true }
        return !clientOn && (runtime[c.id]?.hasSteam != true || hasLibraryConflict(c))
    }

    func setSteamPower(_ on: Bool, in c: ContainerRecord) {
        guard !steamPowerDisabled(c), let displayed = containerSignals[c.id],
              on != (displayed.steamPID != nil) else { return }
        steamPowerRequests[c.id] = on
        Task {
            defer { steamPowerRequests.removeValue(forKey: c.id) }
            var sent: UUID?
            do {
                let containers = state.containers, games = games.filter { $0.containerID == c.id && $0.installDirectory != nil }
                let initial = try await Task.detached(priority: .userInitiated) {
                    let clients = try LaunchProbe.steamClients(in: c, containers: containers)
                    if !on && !clients.isEmpty {
                        let live = try CatalogProcessProbe.snapshot(games: games, applications: [], containers: containers)
                        if let game = games.first(where: { live[$0.id] != nil }) {
                            throw HarborError.protected("请先保存并退出「" + game.name + "」，再退出 Steam。")
                        }
                    }
                    return clients
                }.value
                guard container(c.id)?.wrapperPath == c.wrapperPath, !isWorking else { return }
                if let launch = pendingLaunch(in: c.id), !launch.isSteamClient || on { return }
                guard on ? initial.isEmpty : initial.count == 1 && initial.first == displayed.steamPID else {
                    recordSteamPresence(initial, in: c.id)
                    notice = "Steam 状态已改变，已更新开关。"
                    return
                }
                if on {
                    let backups = AppPaths.backups
                    try await Task.detached(priority: .utility) {
                        try Self.prepareSteamLaunch(c, game: nil, preset: GamePreset(), backupRoot: backups)
                    }.value
                } else if let pending = pendingLaunch(in: c.id), pending.isSteamClient {
                    stopTracking(pending.id)
                }
                guard !isWorking, container(c.id)?.wrapperPath == c.wrapperPath else { return }
                let requestID = try dispatchSteamPower(on, in: c)
                sent = requestID
                let deadline = ContinuousClock.now + .seconds(on ? 60 : 30)
                while ContinuousClock.now < deadline {
                    try await Task.sleep(for: .seconds(1))
                    let clients = try await Task.detached(priority: .utility) {
                        try LaunchProbe.steamClients(in: c, containers: containers)
                    }.value
                    if on == !clients.isEmpty {
                        recordSteamPresence(clients, in: c.id)
                        let message = "「" + c.name + "」中的 Steam " + (on ? "已启动。" : "已退出。")
                        finishSteamRequest(requestID, succeeded: true, message: message)
                        notice = message
                        return
                    }
                    if let failed = state.activity.first(where: { $0.id == requestID && $0.state == .failed }) {
                        notice = failed.detail
                        return
                    }
                }
                let message = on ? "尚未检测到 Steam 客户端，请检查启动记录。" : "Steam 仍在运行，请查看客户端是否正在同步或等待确认。"
                finishSteamRequest(requestID, succeeded: false, message: message)
                notice = message
            } catch {
                if let sent { finishSteamRequest(sent, succeeded: false, message: error.localizedDescription) }
                errorMessage = error.localizedDescription
            }
        }
    }

    private func recordSteamPresence(_ pids: [Int32], in id: UUID) {
        var signal = containerSignals[id] ?? LaunchEvidence()
        signal.steamPID = pids.first
        if pids.isEmpty { signal.steamWindowPID = nil; signal.connection = .unknown }
        containerSignals[id] = signal
    }

    private func dispatchSteamPower(_ on: Bool, in c: ContainerRecord) throws -> UUID {
        try FileManager.default.createDirectory(at: AppPaths.requests, withIntermediateDirectories: true)
        let file = AppPaths.requests.appendingPathComponent(UUID().uuidString + ".cmd")
        let command = on ? try LaunchPolicy.batch(appID: nil) : LaunchPolicy.shutdownBatch
        let launcher = try WindowsCommand.writeLaunchRequest(command, to: file)
        let request = ActivityRecord(title: (on ? "启动 Steam · " : "退出 Steam · ") + c.name,
                                     detail: "等待客户端响应", state: .requested)
        state.activity.insert(request, at: 0)
        state.activity = Array(state.activity.prefix(80))
        run(title: request.title, executable: c.launcher, arguments: ["WSS-installer", launcher.path],
            success: request.detail, requested: true, activityID: request.id)
        return request.id
    }

    private func finishSteamRequest(_ id: UUID, succeeded: Bool, message: String) {
        guard let i = state.activity.firstIndex(where: { $0.id == id }) else { return }
        state.activity[i].state = succeeded ? .succeeded : .failed
        state.activity[i].detail = message
        save()
    }
}
