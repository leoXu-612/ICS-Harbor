import Foundation
import HarborCore

/// A view-local cache. Selection and layout only consume its current snapshot.
@MainActor
final class CatalogProjection {
    final class Snapshot {
        let total: Int
        let rows: [UnifiedCatalogEntry]
        private let rowIndices: [CatalogRecord.ID: Int]

        fileprivate init(total: Int, rows: [UnifiedCatalogEntry]) {
            self.total = total
            self.rows = rows
            rowIndices = Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($0.element.id, $0.offset) })
        }

        subscript(id: CatalogRecord.ID) -> UnifiedCatalogEntry? { rowIndices[id].map { rows[$0] } }
    }

    private struct LaunchState: Equatable {
        let containerID: UUID
        let appID: String?
        let applicationID: UUID?
        let startedAt: Date
        let pending: Bool
        let failed: Bool

        init(_ progress: LaunchProgress) {
            containerID = progress.containerID
            appID = progress.appID
            applicationID = progress.applicationID
            startedAt = progress.startedAt
            pending = progress.isPending
            failed = progress.outcome == .failed
        }
    }

    /// Match the display dependencies of UnifiedCatalogEntry and quickAction.
    /// Probe timestamps, transfer counters and other progress details are read by
    /// their own views and don't change a row's status or action.
    private struct Inputs: Equatable {
        let source: CatalogSource?
        let games: [GameRecord]
        let applications: [WindowsApplication]
        let fileReadability: [String: Bool]
        let containers: [ContainerRecord]
        let favorites: Set<String>
        let kinds: [String: CatalogKind]?
        let lastLaunchedAt: [String: Date]?
        let processes: [String: [CatalogLiveProcess]]
        let snapshotReady: Bool
        let requests: [String: CatalogQuickAction]
        let launches: [UUID: LaunchState]
        let workingContainers: Set<UUID>
        let uninitialized: Set<UUID>
        let steamSwitching: Set<UUID>
        let conflictingContainers: Set<UUID>

        @MainActor init(model: AppModel, source: CatalogSource?, fileReadability: [String: Bool]) {
            self.source = source
            games = source == nil || source == .steam ? model.games : []
            applications = source == nil || source == .local ? model.applications : []
            self.fileReadability = applications.isEmpty ? [:] : fileReadability
            containers = model.state.containers
            favorites = model.state.favorites
            kinds = model.state.contentKinds
            lastLaunchedAt = model.state.lastLaunchedAt
            processes = model.liveCatalogProcesses
            snapshotReady = model.catalogSnapshotReady
            requests = model.catalogRequests
            launches = model.launchProgress.mapValues(LaunchState.init)
            workingContainers = Set(containers.lazy.filter { model.isWorking(in: $0.id) }.map(\.id))
            uninitialized = Set(model.runtime.keys.filter { model.runtime[$0]?.initialized == false })
            if games.isEmpty {
                steamSwitching = []
                conflictingContainers = []
            } else {
                steamSwitching = Set(model.steamPowerRequests.keys)
                let conflicts = model.conflictingLibraries
                conflictingContainers = conflicts.isEmpty ? [] : Set(model.libraries.lazy
                    .filter { conflicts.contains($0.id) }.map(\.containerID))
            }
        }
    }

    private var inputs: Inputs?
    private var entries: [UnifiedCatalogEntry] = []
    private var snapshot = Snapshot(total: 0, rows: [])
    private var lastFilter: UnifiedCatalogFilter?
    private var lastSort: [KeyPathComparator<UnifiedCatalogEntry>] = []

    func snapshot(model: AppModel, source: CatalogSource?, fileReadability: [String: Bool],
                  filter: UnifiedCatalogFilter, sort: [KeyPathComparator<UnifiedCatalogEntry>]) -> Snapshot {
        let current = Inputs(model: model, source: source, fileReadability: fileReadability)
        let needsProjection = current != inputs
        if needsProjection {
            inputs = current
            let records = current.games.map(CatalogRecord.steam) + current.applications.map(CatalogRecord.local)
            var rowIDs: Set<CatalogRecord.ID> = []
            entries = records.compactMap { record in
                guard rowIDs.insert(record.id).inserted else { return nil }
                return UnifiedCatalogEntry(record: record, model: model, fileReadability: current.fileReadability)
            }
        }
        if needsProjection || lastFilter != filter || lastSort != sort {
            lastFilter = filter
            lastSort = sort
            snapshot = Snapshot(total: entries.count, rows: entries.filter(filter.includes).sorted(using: sort))
        }
        return snapshot
    }
}
