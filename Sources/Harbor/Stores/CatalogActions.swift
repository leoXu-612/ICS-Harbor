import Foundation
import AppKit
import HarborCore

enum CatalogQuickAction: Equatable {
    case launch, starting, close, closing, unavailable(String)
    var title: String {
        switch self {
        case .launch: "启动"
        case .starting: "启动中"
        case .close: "关闭"
        case .closing: "关闭中"
        case .unavailable: "不可用"
        }
    }
    var enabled: Bool { self == .launch || self == .close }
}

struct CatalogLaunchAdmission: Sendable {
    let key: String
    let games: [GameRecord]
    let applications: [WindowsApplication]
    let containers: [ContainerRecord]

    func requireAbsent(in snapshot: NativeObservationSnapshot) throws {
        let current = CatalogProcessProbe.snapshot(games: games, applications: applications,
                                                   containers: containers, snapshot: snapshot)
        try Self.requireAbsent(current[key])
    }

    static func requireAbsent(_ matches: [CatalogLiveProcess]?, evidence: LaunchEvidence? = nil) throws {
        guard matches == nil, evidence?.gamePID == nil else {
            throw HarborError.unavailable("运行状态已改变，请查看条目的当前操作。")
        }
    }
}

extension AppModel {
    func quickAction(for record: CatalogRecord) -> CatalogQuickAction {
        if let request = catalogRequests[record.id.catalogKey] { return request }
        return availableAction(record)
    }

    private func availableAction(_ record: CatalogRecord) -> CatalogQuickAction {
        guard let container = container(record.containerID) else { return .unavailable("运行环境不存在") }
        if let pending = pendingLaunch(in: container.id) {
            switch record {
            case .steam(let game) where pending.appID == game.appID: return .starting
            case .local(let app) where pending.applicationID == app.id: return .starting
            default: return .unavailable("同一环境正在启动其他程序")
            }
        }
        guard catalogSnapshotReady else { return .unavailable("正在确认运行状态，请稍后刷新") }
        if let running = liveCatalogProcesses[record.id.catalogKey] {
            guard !isWorking(in: container.id) else { return .unavailable("请等待当前环境任务完成") }
            guard running.count == 1 else { return .unavailable("无法唯一确认目标，请从程序窗口退出") }
            return .close
        }
        if isWorking(in: container.id) { return .unavailable("请等待当前环境任务完成") }
        if runtime[container.id]?.initialized == false { return .unavailable("请先在运行环境中完成准备") }
        if case .steam(let game) = record {
            if steamPowerRequests[container.id] != nil { return .unavailable("Steam 状态切换中") }
            if game.availability != .ready { return .unavailable(game.availability.title) }
            if hasLibraryConflict(container) { return .unavailable("请先处理游戏库冲突") }
        }
        return .launch
    }

    // A single batch enumerates the registered environments. A user action can
    // overtake a timer scan; never let that older scan overwrite newer evidence.
    private func scanCatalogActions() async throws -> [String: [CatalogLiveProcess]] {
        catalogScanID &+= 1
        let scan = catalogScanID, games = games, apps = applications, containers = state.containers
        do {
            let result = try await Task.detached(priority: .utility) {
                try CatalogProcessProbe.snapshot(games: games, applications: apps, containers: containers)
            }.value
            if scan == catalogScanID {
                if result != liveCatalogProcesses { liveCatalogProcesses = result }
                catalogSnapshotReady = true
            }
            return result
        } catch {
            if scan == catalogScanID { catalogSnapshotReady = false }
            throw error
        }
    }

    func stillRegistered(_ record: CatalogRecord) -> Bool {
        switch record {
        case .local(let app): return applications.contains(app)
        case .steam(let game):
            return games.contains {
                $0.id == game.id && $0.libraryWindowsPath == game.libraryWindowsPath
                    && $0.installDirectory == game.installDirectory && $0.availability == game.availability
            }
        }
    }

    func performQuickAction(_ record: CatalogRecord) {
        guard quickAction(for: record) == .launch, stillRegistered(record),
              let container = container(record.containerID) else { return }
        let admission = CatalogLaunchAdmission(key: record.id.catalogKey, games: games,
                                               applications: applications, containers: state.containers)
        switch record {
        case .steam(let game): beginLaunch(container: container, game: game, catalogAdmission: admission)
        case .local(let app): launchApplication(app, catalogAdmission: admission)
        }
    }

    func focusCatalogRecord(_ record: CatalogRecord, expected: CatalogLiveProcess) async -> Bool {
        guard expected.hasWindow, stillRegistered(record), let container = container(record.containerID) else { return false }
        let key = record.id.catalogKey, games = games, apps = applications, containers = state.containers
        let pid = expected.hostPID
        let verified = await Task.detached(priority: .userInitiated) { () -> RuntimeMaintenance.ProcessIdentity? in
            guard let snapshot = try? NativeObservationSnapshot.capture(),
                  snapshot.allWindowPIDs.contains(pid),
                  let identity = RuntimeMaintenance.ProcessIdentity.read(pid, before: snapshot.sampledAt) else { return nil }
            let current = CatalogProcessProbe.snapshot(games: games, applications: apps,
                                                       containers: containers, snapshot: snapshot)
            guard let matches = current[key], matches.count == 1, let target = matches.first, target.hasWindow,
                  target.hostPID == pid, target.startedAt == expected.startedAt, target.executable == expected.executable,
                  LaunchProbe.canActivate(pid, container: container, containers: containers, resolvedExecutablePath: { _ in identity.executable }),
                  RuntimeMaintenance.ProcessIdentity.read(pid, before: Date()) == identity else { return nil }
            return identity
        }.value
        guard !Task.isCancelled, let verified, state.containers == containers, stillRegistered(record),
              let app = NSRunningApplication(processIdentifier: pid),
              RuntimeMaintenance.ProcessIdentity.read(pid, before: Date()) == verified else { return false }
        return app.activate(options: [.activateAllWindows])
    }

    func closeCatalogRecord(_ record: CatalogRecord, expected: CatalogLiveProcess) {
        guard quickAction(for: record) == .close, stillRegistered(record),
              let container = container(record.containerID),
              let owner = reserveTask(in: container.id, title: "关闭 " + record.name) else { return }
        let key = record.id.catalogKey
        catalogRequests[key] = .closing
        Task {
            defer {
                catalogRequests.removeValue(forKey: key)
                taskRegistry.release(owner)
            }
            do {
                let current = try await scanCatalogActions()
                guard stillRegistered(record), self.container(container.id) == container else { return }
                guard let matches = current[key], matches.count == 1,
                      let target = matches.first, target.hostPID == expected.hostPID,
                      target.startedAt == expected.startedAt, target.executable == expected.executable else {
                    notice = "目标进程已改变，未发送关闭请求。"; return
                }
                try await CatalogWindowCloser.request(container: container, executable: target.executable, hostPID: target.hostPID, expectedStartedAt: target.startedAt)
                // Acknowledgment means the window got a request, not that it exited.
                // Allow its own save dialog/veto and never escalate to force-quit.
                for _ in 0..<5 {
                    try await Task.sleep(for: .seconds(1))
                    let live = try await scanCatalogActions()
                    if !(live[key] ?? []).contains(where: { $0.hostPID == target.hostPID && $0.startedAt == target.startedAt }) {
                        if live[key] == nil { notice = "「" + record.name + "」已退出。" }
                        return
                    }
                }
                notice = "「" + record.name + "」仍在运行，请查看程序窗口中的保存或退出提示。"
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
