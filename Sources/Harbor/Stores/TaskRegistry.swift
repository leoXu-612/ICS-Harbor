import Foundation
import Observation

struct TaskOwner: Equatable, Sendable {
    private let generation = UUID()
    let id: UUID
    let containerID: UUID?

    fileprivate init(id: UUID, containerID: UUID?) {
        self.id = id
        self.containerID = containerID
    }
}

@MainActor @Observable
final class TaskRegistry {
    struct Presentation {
        var stage: String
        var progress: Double? = nil
    }

    private struct Entry {
        let owner: TaskOwner
        var operationActive = true
        var presentation: Presentation
        var activityID: UUID?
        var spawn: SpawnPermit?
        var requestName: String?
        var childLocksScope = false

        var locksScope: Bool { operationActive || (spawn.map { !$0.hasCommitted || childLocksScope } ?? false) }
    }

    private var entries: [Entry] = []

    var hasActiveScope: Bool { entries.contains(where: \.locksScope) }
    var hasGlobalTask: Bool { entries.contains { $0.locksScope && $0.owner.containerID == nil } }
    var presentation: Presentation? { entries.first(where: \.locksScope)?.presentation }

    func blocks(_ containerID: UUID, excluding owner: TaskOwner? = nil) -> Bool {
        entries.contains {
            $0.locksScope && $0.owner != owner && ($0.owner.containerID == nil || $0.owner.containerID == containerID)
        }
    }

    func acquire(in containerID: UUID?, id: UUID, title: String) -> TaskOwner? {
        guard !entries.contains(where: { $0.owner.id == id }) else { return nil }
        if let containerID {
            guard !blocks(containerID) else { return nil }
        } else {
            guard !hasActiveScope else { return nil }
        }
        let owner = TaskOwner(id: id, containerID: containerID)
        entries.append(Entry(owner: owner, presentation: Presentation(stage: title)))
        return owner
    }

    func owns(_ owner: TaskOwner) -> Bool {
        entries.contains { $0.owner == owner && $0.operationActive }
    }

    func release(_ owner: TaskOwner) {
        guard let index = entries.firstIndex(where: { $0.owner == owner }) else { return }
        if let spawn = entries[index].spawn {
            spawn.revoke()
            entries[index].operationActive = false
        } else {
            entries.remove(at: index)
        }
    }

    func canSpawn(for owner: TaskOwner, activityID: UUID?) -> Bool {
        entries.contains { $0.owner == owner && $0.operationActive && $0.spawn == nil }
            && (activityID == nil || !entries.contains { $0.activityID == activityID })
    }

    func reserveSpawn(activityID: UUID, title: String, requestName: String?, locksScope: Bool,
                      for owner: TaskOwner) -> SpawnPermit? {
        guard let index = entries.firstIndex(where: { $0.owner == owner && $0.operationActive && $0.spawn == nil }),
              !entries.contains(where: { $0.activityID == activityID }) else { return nil }
        let permit = SpawnPermit()
        entries[index].activityID = activityID
        entries[index].spawn = permit
        entries[index].childLocksScope = locksScope
        entries[index].requestName = requestName
        entries[index].presentation = Presentation(stage: title)
        return permit
    }

    func finishSpawn(_ permit: SpawnPermit, activityID: UUID, owner: TaskOwner) -> Bool {
        guard let index = entries.firstIndex(where: {
            $0.owner == owner && $0.activityID == activityID && $0.spawn === permit
        }) else { return false }
        if entries[index].operationActive {
            entries[index].spawn = nil
            // A launch may prepare its engine, then reuse the same activity
            // for the actual Steam request once that child has finished.
            entries[index].activityID = nil
            entries[index].requestName = nil
        } else {
            entries.remove(at: index)
        }
        return true
    }

    func revokePendingSpawns() {
        for entry in entries { entry.spawn?.revoke() }
    }

    // Shutdown revokes pending permits first, so no new commits can join this snapshot.
    func waitForCommittedSubmissions() async {
        let committed = entries.compactMap(\.spawn).filter(\.hasCommitted)
        for permit in committed { await permit.waitForSubmission() }
    }

    func hasCommittedSpawn(for activityID: UUID) -> Bool {
        entries.first { $0.activityID == activityID }?.spawn?.hasCommitted == true
    }

    func revokeSpawn(for activityID: UUID) -> Bool {
        entries.first { $0.activityID == activityID }?.spawn?.revoke() ?? true
    }

    func presentation(for activityID: UUID) -> Presentation? {
        entries.first { $0.activityID == activityID }?.presentation
    }

    func updatePresentation(_ presentation: Presentation, for activityID: UUID, owner: TaskOwner) {
        guard let index = entries.firstIndex(where: { $0.owner == owner && $0.activityID == activityID }) else { return }
        entries[index].presentation = presentation
    }

    var protectedActivityIDs: Set<UUID> {
        Set(entries.map(\.owner.id)).union(entries.compactMap(\.activityID))
    }

    var protectedRequestNames: Set<String> {
        Set(entries.compactMap(\.requestName))
    }
}
