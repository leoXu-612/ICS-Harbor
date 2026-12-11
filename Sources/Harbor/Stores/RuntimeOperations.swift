import Foundation
import HarborCore

extension AppModel {
    /// Temporary bridge to the per-container task registry.
    func isWorking(in containerID: UUID) -> Bool {
        isWorking || maintenanceOwners.contains(containerID)
    }

    func reserveMaintenance(in c: ContainerRecord, whilePrewarmed: Bool = false) -> Bool {
        guard container(c.id) == c, !isWorking(in: c.id), pendingLaunch(in: c.id) == nil,
              steamPowerRequests[c.id] == nil, !revealingSteam.contains(c.id),
              whilePrewarmed || steamLibraryPrewarm.phase(in: c) == nil else { return false }
        maintenanceOwners.insert(c.id)
        return true
    }

    func withMaintenance(in c: ContainerRecord, unavailable: String, whilePrewarmed: Bool = false,
                         operation: @MainActor (AppModel) async throws -> Void) async {
        guard reserveMaintenance(in: c, whilePrewarmed: whilePrewarmed) else {
            errorMessage = unavailable
            return
        }
        defer { maintenanceOwners.remove(c.id) }
        do { try await operation(self) }
        catch { errorMessage = error.localizedDescription }
    }

    /// Refresh passes its mounted-volume snapshot here before scanning the
    /// catalog. Reserve on the main actor before any auto-restoration writes.
    func restoreDriveBindings(_ bindings: [DriveBinding], containers: [ContainerRecord],
                              volumes: [MountedVolume]) async -> [String] {
        let current = Set(state.bindings)
        let candidates = bindings.filter { current.contains($0) && DriveMapper.target(for: $0, volumes: volumes) != nil }
        let owners = containers.filter { c in
            candidates.contains(where: { $0.containerID == c.id }) && reserveMaintenance(in: c, whilePrewarmed: true)
        }
        guard !owners.isEmpty else { return [] }
        defer { maintenanceOwners.subtract(owners.map(\.id)) }
        return await Task.detached(priority: .utility) {
            DriveMapper.restoreBindings(candidates, containers: owners, volumes: volumes)
        }.value
    }
}
