import Foundation
import HarborCore

struct SteamResidualCleanupRequest: Sendable {
    let container: ContainerRecord
    let containers: [ContainerRecord]
    let cutoff: Date
    let owner: TaskOwner
    let atStartup: Bool

    @MainActor func isCurrent(in model: AppModel) -> Bool {
        let id = container.id
        guard !Task.isCancelled, owner.containerID == id, model.taskRegistry.owns(owner),
              model.state.containers == containers, containers.contains(container),
              model.steamPowerRequests[id] != true, !model.isWorking(in: id, excluding: owner) else { return false }
        let watch = model.steamExitWatches[id]
        // An explicit exit owns the watch while cleanup runs. Its polling
        // samples can still reveal a new client before the watch is published.
        if let sample = model.polling.steamSamples[id], sample.date > (watch?.latest ?? cutoff),
           case .running = sample.observation { return false }
        if atStartup { return watch?.client == nil && watch?.cleanupCutoff == nil }
        return watch?.cleanupCutoff == cutoff
    }

    @MainActor func commitSignal(_ permit: SpawnPermit, in model: AppModel) -> Bool {
        isCurrent(in: model) && permit.commit()
    }
}

extension AppModel {
    func publishSteamObservations(_ observations: [UUID: SteamClientObservation], targets: [ContainerRecord], sampledAt: Date) {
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
        if containerSignals[id] != updated { containerSignals[id] = updated }
    }

    func requestSteamExit(_ c: ContainerRecord, displayedPID: Int32) {
        guard container(c.id) == c, let owner = reserveTask(in: c.id, title: "退出 Steam · " + c.name) else { return }
        let expected = steamExitWatches[c.id]?.client
        let fileID = UUID()
        preparingCommandFiles.insert(fileID)
        steamPowerRequests[c.id] = false
        Task { @MainActor in
            defer {
                preparingCommandFiles.remove(fileID)
                steamPowerRequests.removeValue(forKey: c.id)
                taskRegistry.release(owner)
            }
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
                guard state.containers == containers, taskRegistry.owns(owner) else { return }
                let cutoff = applySteamExitObservation(initial, in: c.id, at: sampledAt)
                guard case .running(let client) = initial, let clientExecutable else {
                    if let cutoff {
                        await waitForSteamCleanup(recordSteamExit(c, request: nil, cutoff: cutoff, owner: owner))
                    } else if initial == .inconclusive { notice = "无法确认 Steam 客户端身份，请在客户端菜单中退出。" }
                    else { notice = "已更新 Steam 客户端状态，请重新确认退出。" }
                    return
                }
                // Keep exit observations current while staging the command.
                // The worker revalidates the exact client after preparing its output.
                let checkedAt = Date()
                let (confirmed, command) = try await Task.detached(priority: .userInitiated) {
                    let observed = SteamExitProbe.clients(in: [c], containers: containers, sampledAt: checkedAt)[c.id] ?? .inconclusive
                    let command = observed == initial
                        ? try SteamClientCommand.command(.shutdown, in: c, requestID: fileID, requests: self.paths.requests)
                        : nil
                    return (observed, command)
                }.value
                guard state.containers == containers, taskRegistry.owns(owner) else { return }
                let confirmedCutoff = applySteamExitObservation(confirmed, in: c.id, at: checkedAt)
                guard let command else {
                    if let confirmedCutoff {
                        await waitForSteamCleanup(recordSteamExit(c, request: nil, cutoff: confirmedCutoff, owner: owner))
                    } else { notice = "无法再次确认原 Steam 客户端，退出请求未发送。" }
                    return
                }
                let record = ActivityRecord(title: "退出 Steam · " + c.name, detail: "等待客户端响应", state: .requested)
                state.prependActivity(record)
                let request = record.id
                guard await run(title: record.title, containerID: c.id, owner: owner, executable: command.executable,
                                arguments: command.arguments, success: record.detail, requested: true, activityID: request,
                                authorized: {
                    self.state.containers == containers && self.steamPowerRequests[c.id] == false
                        && self.steamExitWatches[c.id]?.client == client && !self.isWorking(in: c.id, excluding: owner)
                },
                                beforeSpawn: {
                    let live = SteamExitProbe.clients(in: [c], containers: containers, sampledAt: Date())[c.id]
                    guard live == .running(client) else {
                        throw HarborError.unavailable("无法再次确认原 Steam 客户端，退出请求未发送。")
                    }
                    try SteamExitProbe.verifyClient(in: c, client: client, expectedExecutable: clientExecutable)
                }) else { return }
                let submitted = Date()
                let deadline = ContinuousClock.now + .seconds(30)
                var latest = initial
                repeat {
                    try await Task.sleep(for: .seconds(2))
                    guard state.containers == containers else {
                        finishSteamRequest(request, succeeded: false, message: "运行环境已改变，停止确认 Steam 退出。")
                        return
                    }
                    guard let sample = polling.steamSamples[c.id], sample.date >= submitted else {
                        latest = .inconclusive
                        continue
                    }
                    latest = sample.observation
                    let cutoff = applySteamExitObservation(latest, in: c.id, at: sample.date)
                    switch latest {
                    case .absent:
                        await waitForSteamCleanup(recordSteamExit(c, request: request, cutoff: cutoff, owner: owner))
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

    private func waitForSteamCleanup(_ cleanup: Task<Void, Never>?) async {
        guard let cleanup else { return }
        await withTaskCancellationHandler {
            await cleanup.value
        } onCancel: {
            cleanup.cancel()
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

    @discardableResult
    private func recordSteamExit(_ c: ContainerRecord, request: UUID?, cutoff: Date?, owner: TaskOwner? = nil) -> Task<Void, Never>? {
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
        guard let cutoff else { return nil }
        let cleanupOwner = owner ?? reserveMaintenance(in: c, whilePrewarmed: true, id: activityID, title: "清理 Wine 残留 · " + c.name)
        guard let cleanupOwner else {
            reportResidualCleanup(.skipped, activityID: activityID, message: message)
            return nil
        }
        let containers = state.containers
        return Task {
            defer { if owner == nil { taskRegistry.release(cleanupOwner) } }
            let result = await cleanSteamResiduals(in: c, containers: containers, before: cutoff, owner: cleanupOwner)
            reportResidualCleanup(result, activityID: activityID, message: message)
        }
    }

    private func reportResidualCleanup(_ result: SteamResidualResult, activityID: UUID, message: String) {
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

    func recoverSteamResidualsAtStartup(before cutoff: Date) async {
        let containers = state.containers
        for c in installedSteamEnvironments {
            guard let owner = reserveMaintenance(in: c, whilePrewarmed: true, title: "清理 Wine 残留 · " + c.name) else { continue }
            defer { taskRegistry.release(owner) }
            let result = await cleanSteamResiduals(in: c, containers: containers, before: cutoff, owner: owner, atStartup: true)
            if case .cleared(let count) = result {
                state.prependActivity(ActivityRecord(title: "清理 Wine 残留 · " + c.name,
                    detail: "启动检查确认 \(count) 个 Wine 进程残留消失。", state: .succeeded))
                save()
            }
        }
    }

    private func cleanSteamResiduals(in c: ContainerRecord, containers: [ContainerRecord],
                                     before cutoff: Date, owner: TaskOwner, atStartup: Bool = false) async -> SteamResidualResult {
        let request = SteamResidualCleanupRequest(container: c, containers: containers, cutoff: cutoff,
                                                  owner: owner, atStartup: atStartup)
        var executables: [SteamProcessIdentity: String] = [:]
        return await SteamResidualCleanup.run(before: cutoff, inspect: { @MainActor in
            guard request.isCurrent(in: self) else { return .superseded }
            let (snapshot, sampledExecutables) = await Task.detached(priority: .utility) {
                SteamExitProbe.residuals(in: c, containers: containers, before: cutoff, includeIdleServer: !atStartup)
            }.value
            guard request.isCurrent(in: self) else { return .superseded }
            // Startup only recovers helpers in a quiet prefix. A regular Steam
            // exit still waits for its wrapper to tear down.
            guard case .idle = snapshot else { return atStartup ? .superseded : snapshot }
            // Pin the executable paths from the first idle sample through TERM and KILL.
            if executables.isEmpty { executables = sampledExecutables }
            guard sampledExecutables.allSatisfy({ executables[$0.key] == $0.value }) else { return .superseded }
            return snapshot
        }, signal: { @MainActor candidate, stage in
            guard request.isCurrent(in: self), let executable = executables[candidate] else { return false }
            let permit = SpawnPermit()
            return await withTaskCancellationHandler {
                await Task.detached(priority: .utility) {
                    guard let signal = SteamExitProbe.prepareResidualSignal(candidate, executable: executable, in: c),
                          await request.commitSignal(permit, in: self) else { return false }
                    // The exact cleanup owner remains reserved until this delivery returns.
                    return signal.deliver(stage)
                }.value
            } onCancel: {
                permit.revoke()
            }
        }, verifyGone: SteamExitProbe.isGone, wait: { duration in
            try? await Task.sleep(for: duration)
        })
    }
}
