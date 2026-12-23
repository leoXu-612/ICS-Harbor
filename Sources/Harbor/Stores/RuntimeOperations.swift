import Foundation
import HarborCore

extension AppModel {
    var hasGlobalTask: Bool { taskRegistry.hasGlobalTask }
    var isWorking: Bool { taskRegistry.hasActiveScope || launchProgress.values.contains(where: blocksNewWork) }
    var activeStage: String {
        taskRegistry.presentation?.stage
            ?? launchProgress.values.filter(blocksNewWork).min { $0.startedAt < $1.startedAt }?.heading
            ?? ""
    }

    private func blocksNewWork(_ progress: LaunchProgress) -> Bool {
        progress.isPending || (progress.isInstaller && progress.isObservedRunning)
    }

    func isWorking(in containerID: UUID, excluding owner: TaskOwner? = nil) -> Bool {
        let launchID = owner.flatMap { taskRegistry.owns($0) ? $0.id : nil }
        return taskRegistry.blocks(containerID, excluding: owner)
            || launchProgress.values.contains { $0.id != launchID && $0.containerID == containerID && blocksNewWork($0) }
    }

    func reserveTask(in containerID: UUID?, id: UUID = UUID(), title: String) -> TaskOwner? {
        guard !terminating else { return nil }
        if let containerID {
            guard container(containerID) != nil, !isWorking(in: containerID) else { return nil }
        } else {
            guard !isWorking else { return nil }
        }
        return taskRegistry.acquire(in: containerID, id: id, title: title)
    }

    func reserveMaintenance(in c: ContainerRecord, whilePrewarmed: Bool = false, id: UUID = UUID(), title: String = "维护运行环境") -> TaskOwner? {
        guard container(c.id) == c, whilePrewarmed || steamLibraryPrewarm.phase(in: c) == nil else { return nil }
        return reserveTask(in: c.id, id: id, title: title)
    }

    func withMaintenance(in c: ContainerRecord, unavailable: String, whilePrewarmed: Bool = false,
                         operation: @MainActor (AppModel, TaskOwner) async throws -> Void) async {
        guard let owner = reserveMaintenance(in: c, whilePrewarmed: whilePrewarmed) else {
            errorMessage = unavailable
            return
        }
        defer { taskRegistry.release(owner) }
        do { try await operation(self, owner) }
        catch { errorMessage = error.localizedDescription }
    }

    func restoreDriveBindings(_ bindings: [DriveBinding], containers: [ContainerRecord],
                              volumes: [MountedVolume]) async -> [String] {
        let current = Set(state.bindings)
        let candidates = bindings.filter { current.contains($0) && DriveMapper.target(for: $0, volumes: volumes) != nil }
        var eligible: [ContainerRecord] = []
        var owners: [TaskOwner] = []
        for c in containers where candidates.contains(where: { $0.containerID == c.id }) {
            guard let owner = reserveMaintenance(in: c, whilePrewarmed: true, title: "恢复盘符绑定") else { continue }
            eligible.append(c)
            owners.append(owner)
        }
        guard !owners.isEmpty else { return [] }
        defer { owners.forEach { taskRegistry.release($0) } }
        let targets = eligible
        return await Task.detached(priority: .utility) {
            DriveMapper.restoreBindings(candidates, containers: targets, volumes: volumes) { container in
                try RuntimeMaintenance.requireIdle(container, message: "请先退出此环境中的程序，再恢复缺失的盘符。")
            }
        }.value
    }
}
