import Foundation
import HarborCore

extension AppModel {
    func pollSteamExits() async {
        guard !isPollingSteamExits else { return }
        let containers = state.containers
        let targets = containers.filter {
            (runtime[$0.id]?.hasSteam == true || containerSignals[$0.id]?.steamPID != nil || steamExitWatches[$0.id]?.client != nil)
                && steamPowerRequests[$0.id] == nil
        }
        guard !targets.isEmpty else { return }
        isPollingSteamExits = true
        defer { isPollingSteamExits = false }
        let sampledAt = Date()
        let observations = await Task.detached(priority: .utility) {
            SteamExitProbe.clients(in: targets, containers: containers, sampledAt: sampledAt)
        }.value
        guard state.containers == containers else { return }
        for target in targets where steamPowerRequests[target.id] == nil {
            guard let observation = observations[target.id] else { continue }
            if let cutoff = applySteamExitObservation(observation, in: target.id, at: sampledAt) {
                recordSteamExit(target, request: nil, cutoff: cutoff)
            }
        }
    }

    /// Launch probes also publish window and connection details. Keep their
    /// best-effort process reads from undoing a verified close observation.
    func publishLaunchEvidence(_ evidence: LaunchEvidence, in id: UUID, sampledAt: Date) {
        var updated = evidence
        if let watch = steamExitWatches[id], let latest = watch.latest {
            if latest >= sampledAt || (watch.client != nil && evidence.steamPID == nil) {
                updated.steamPID = containerSignals[id]?.steamPID
                updated.steamWindowPID = containerSignals[id]?.steamWindowPID
                updated.connection = containerSignals[id]?.connection ?? .unknown
            }
        }
        containerSignals[id] = updated
    }

    func requestSteamExit(_ c: ContainerRecord, displayedPID: Int32) {
        let expected = steamExitWatches[c.id]?.client
        steamPowerRequests[c.id] = false
        Task {
            defer { steamPowerRequests.removeValue(forKey: c.id) }
            do {
                let containers = state.containers
                let games = games.filter { $0.containerID == c.id && $0.installDirectory != nil }
                let sampledAt = Date()
                let (initial, clientExecutable) = try await Task.detached(priority: .userInitiated) {
                    () -> (SteamClientObservation, String?) in
                    let observation = SteamExitProbe.clients(in: [c], containers: containers, sampledAt: sampledAt)[c.id] ?? .inconclusive
                    guard case .running(let client) = observation, client == expected, client.pid == displayedPID else {
                        return (observation, nil)
                    }
                    guard let executable = SteamExitProbe.clientExecutable(client) else { return (.inconclusive, nil) }
                    let live = try CatalogProcessProbe.snapshot(games: games, applications: [], containers: containers)
                    if let game = games.first(where: { live[$0.id] != nil }) {
                        throw HarborError.protected("请先保存并退出「" + game.name + "」，再退出 Steam。")
                    }
                    return (observation, executable)
                }.value
                guard state.containers == containers, !isWorking else { return }
                if let pending = pendingLaunch(in: c.id), !pending.isSteamClient { return }
                let cutoff = applySteamExitObservation(initial, in: c.id, at: sampledAt)
                guard case .running(let client) = initial, let clientExecutable else {
                    if let cutoff { recordSteamExit(c, request: nil, cutoff: cutoff) }
                    else if initial == .inconclusive { notice = "无法确认 Steam 客户端身份，请在客户端菜单中退出。" }
                    else { notice = "已更新 Steam 客户端状态，请重新确认退出。" }
                    return
                }
                // The game scan may have taken time. Recheck the exact
                // client immediately before dispatch, without retargeting a replacement.
                let checkedAt = Date()
                let (confirmed, command) = try await Task.detached(priority: .userInitiated) {
                    let observed = SteamExitProbe.clients(in: [c], containers: containers, sampledAt: checkedAt)[c.id] ?? .inconclusive
                    let command = observed == initial
                        ? try SteamExitProbe.clientCommand(in: c, client: client, action: .shutdown,
                                                          expectedExecutable: clientExecutable)
                        : nil
                    return (observed, command)
                }.value
                guard state.containers == containers, !isWorking else { return }
                if let pending = pendingLaunch(in: c.id), !pending.isSteamClient { return }
                let confirmedCutoff = applySteamExitObservation(confirmed, in: c.id, at: checkedAt)
                guard let command, SteamExitProbe.clientExecutable(client) == clientExecutable else {
                    if let confirmedCutoff { recordSteamExit(c, request: nil, cutoff: confirmedCutoff) }
                    else { notice = "无法再次确认原 Steam 客户端，退出请求未发送。" }
                    return
                }
                if let pending = pendingLaunch(in: c.id), pending.isSteamClient { stopTracking(pending.id) }
                let record = ActivityRecord(title: "退出 Steam · " + c.name, detail: "等待客户端响应", state: .requested)
                state.prependActivity(record)
                let request = record.id
                run(title: record.title, executable: command.executable, arguments: command.arguments,
                    success: record.detail, requested: true, activityID: request)
                let deadline = ContinuousClock.now + .seconds(30)
                var latest = initial
                repeat {
                    try await Task.sleep(for: .milliseconds(350))
                    guard state.containers == containers else {
                        finishSteamRequest(request, succeeded: false, message: "运行环境已改变，停止确认 Steam 退出。")
                        return
                    }
                    let sampleTime = Date()
                    latest = await Task.detached(priority: .userInitiated) {
                        SteamExitProbe.clients(in: [c], containers: containers, sampledAt: sampleTime)[c.id] ?? .inconclusive
                    }.value
                    guard state.containers == containers else { continue }
                    let cutoff = applySteamExitObservation(latest, in: c.id, at: sampleTime)
                    switch latest {
                    case .absent:
                        recordSteamExit(c, request: request, cutoff: cutoff)
                        return
                    case .running(let current) where current != client:
                        let message = "检测到新的 Steam 客户端，已停止处理旧会话的退出。"
                        finishSteamRequest(request, succeeded: false, message: message)
                        notice = message
                        return
                    default:
                        break
                    }
                    if latest != .inconclusive,
                       let failed = state.activity.first(where: { $0.id == request && $0.state == .failed }) {
                        notice = failed.detail
                        return
                    }
                } while ContinuousClock.now < deadline
                let message = latest == .inconclusive ? "无法确认 Steam 是否已退出。"
                    : "Steam 仍在运行，请查看客户端是否正在同步或等待确认。"
                finishSteamRequest(request, succeeded: false, message: message)
                notice = message
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func applySteamExitObservation(_ observation: SteamClientObservation, in id: UUID, at sampledAt: Date) -> Date? {
        var watch = steamExitWatches[id] ?? SteamExitWatch()
        guard watch.latest.map({ $0 < sampledAt }) ?? true else { return nil }
        let previousClient = watch.client
        let cutoff = watch.observe(observation, at: sampledAt)
        steamExitWatches[id] = watch
        switch observation {
        case .running(let client):
            if let previous = containerSignals[id]?.steamPID, previous != client.pid || (previousClient != nil && previousClient != client) {
                recordSteamPresence([], in: id)
            }
            recordSteamPresence([client.pid], in: id)
        case .absent:
            recordSteamPresence([], in: id)
        case .inconclusive:
            break
        }
        return cutoff
    }

    private func recordSteamExit(_ c: ContainerRecord, request: UUID?, cutoff: Date?) {
        let message = "「" + c.name + "」中的 Steam 已退出。"
        let activityID: UUID
        if let request {
            activityID = request
            finishSteamRequest(activityID, succeeded: true, message: message)
            notice = message
        } else {
            let record = ActivityRecord(title: "退出 Steam · " + c.name, detail: message, state: .succeeded)
            activityID = record.id
            state.prependActivity(record)
            save()
        }
        guard let cutoff else { return }
        Task {
            let result = await cleanSteamResiduals(in: c, containers: state.containers, before: cutoff)
            guard let i = state.activity.firstIndex(where: { $0.id == activityID }) else { return }
            let cleanup: String
            switch result {
            case .none: cleanup = "未发现 Wine 进程残留。"
            case .cleared(let count): cleanup = "已确认 \(count) 个 Wine 进程残留消失。"
            case .skipped: cleanup = "运行环境占用或进程身份未确认，已跳过 Wine 残留清理。"
            case .incomplete(let remaining): cleanup = "\(remaining) 个 Wine 进程残留尚未确认清除。"
            }
            state.activity[i].detail = message + cleanup
            save()
        }
    }

    func recoverSteamResidualsAtStartup(before cutoff: Date) async {
        let containers = state.containers
        for c in installedSteamEnvironments {
            let result = await cleanSteamResiduals(in: c, containers: containers, before: cutoff, atStartup: true)
            if case .cleared(let count) = result {
                state.prependActivity(ActivityRecord(title: "清理 Wine 残留 · " + c.name,
                    detail: "启动检查确认 \(count) 个 Wine 进程残留消失。", state: .succeeded))
                save()
            }
        }
    }

    private func cleanSteamResiduals(in c: ContainerRecord, containers: [ContainerRecord],
                                     before cutoff: Date, atStartup: Bool = false) async -> SteamResidualResult {
        @MainActor func canClean() -> Bool {
            guard !Task.isCancelled, state.containers == containers, containers.contains(c),
                  steamPowerRequests[c.id] == nil, pendingLaunch(in: c.id) == nil else { return false }
            let watch = steamExitWatches[c.id]
            if atStartup { return watch?.client == nil && watch?.cleanupCutoff == nil }
            return watch?.cleanupCutoff == cutoff
        }
        var executables: [SteamProcessIdentity: String] = [:]
        return await SteamResidualCleanup.run(before: cutoff, inspect: { @MainActor in
            guard canClean() else { return .superseded }
            let (snapshot, sampledExecutables) = await Task.detached(priority: .utility) {
                SteamExitProbe.residuals(in: c, containers: containers, before: cutoff, includeIdleServer: !atStartup)
            }.value
            guard canClean() else { return .superseded }
            // Startup only recovers helpers in a quiet prefix. A regular Steam
            // exit still waits for its wrapper to tear down.
            guard case .idle = snapshot else { return atStartup ? .superseded : snapshot }
            // Pin the executable paths from the first idle sample through TERM and KILL.
            if executables.isEmpty { executables = sampledExecutables }
            guard sampledExecutables.allSatisfy({ executables[$0.key] == $0.value }) else { return .superseded }
            return snapshot
        }, signal: { @MainActor candidate, stage in
            // Keep the launch check and signal in the same MainActor turn.
            guard canClean(), let executable = executables[candidate] else { return false }
            return SteamExitProbe.terminate(candidate, executable: executable, stage: stage, in: c)
        }, verifyGone: SteamExitProbe.isGone, wait: { duration in
            try? await Task.sleep(for: duration)
        })
    }
}
