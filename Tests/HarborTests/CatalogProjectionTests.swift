import Foundation
import HarborCore
import XCTest
@testable import Harbor

final class CatalogProjectionTests: XCTestCase {
    @MainActor
    func testProgressSamplesReuseRowsUntilDisplayedStateChanges() async {
        let (model, app) = fixture()
        let projection = CatalogProjection()
        func snapshot(_ filter: UnifiedCatalogFilter = .init(), unreadable: Set<String> = []) -> CatalogProjection.Snapshot {
            projection.snapshot(model: model, source: .local, unreadablePaths: unreadable,
                                filter: filter, sort: [KeyPathComparator(\.name)])
        }
        let id = CatalogRecord.ID.local(app.id)
        let initial = snapshot()
        XCTAssertEqual(initial[id]?.action, .launch)

        let now = Date(timeIntervalSince1970: 100)
        var progress = LaunchProgress(containerID: app.containerID, appID: nil, title: app.name, now: now)
        progress.applicationID = app.id
        progress.standalone = true
        model.launchProgress[progress.id] = progress
        let pending = snapshot()
        XCTAssertEqual(pending[id]?.status, .starting)

        progress.checkedAt = now.addingTimeInterval(2)
        progress.lastChangeAt = now.addingTimeInterval(2)
        progress.completed.insert(.files)
        model.launchProgress[progress.id] = progress
        model.selectedCatalogID = id
        XCTAssertTrue(snapshot() === pending)

        let runningOnly = UnifiedCatalogFilter(status: .running)
        XCTAssertTrue(snapshot(runningOnly).rows.isEmpty)
        model.liveCatalogProcesses[id.catalogKey] = [
            CatalogLiveProcess(hostPID: 123, executable: "C:\\Fixture.exe", startedAt: now, hasWindow: true)
        ]
        XCTAssertEqual(snapshot(runningOnly).rows.map(\.id), [id])

        model.liveCatalogProcesses = [:]
        progress.fail("Fixture", at: now.addingTimeInterval(3))
        model.launchProgress[progress.id] = progress
        XCTAssertEqual(snapshot()[id]?.status, .failed)
        let unreadable = snapshot(unreadable: [app.executablePath])
        XCTAssertEqual(unreadable[id]?.status, .unreadable)
        XCTAssertEqual(unreadable[id]?.action.enabled, false)
    }

    @MainActor
    func testSourceFilterSortAndRecordEditsUpdateSnapshot() async {
        let (model, app) = fixture()
        var other = app
        other.id = UUID()
        other.name = "A second app"
        model.state.applications?.append(other)
        let projection = CatalogProjection()
        let ascending = [KeyPathComparator(\UnifiedCatalogEntry.name)]
        let descending = [KeyPathComparator(\UnifiedCatalogEntry.name, order: .reverse)]
        let all = UnifiedCatalogFilter()
        let favorites = UnifiedCatalogFilter(favoritesOnly: true)
        let id = CatalogRecord.ID.local(app.id)

        XCTAssertEqual(projection.snapshot(model: model, source: nil, unreadablePaths: [], filter: all, sort: ascending)
            .rows.map(\.name), [other.name, app.name])
        XCTAssertEqual(projection.snapshot(model: model, source: nil, unreadablePaths: [], filter: all, sort: descending)
            .rows.map(\.name), [app.name, other.name])
        XCTAssertNil(projection.snapshot(model: model, source: .steam, unreadablePaths: [], filter: all, sort: ascending)[id])
        XCTAssertNil(projection.snapshot(model: model, source: .local, unreadablePaths: [], filter: favorites, sort: ascending)[id])

        model.state.favorites.insert(id.catalogKey)
        model.state.classify(id.catalogKey, as: .game, default: .application)
        model.state.containers[0].name = "Renamed fixture"
        let updated = projection.snapshot(model: model, source: .local, unreadablePaths: [], filter: favorites, sort: ascending)
        XCTAssertEqual(updated.total, 2)
        XCTAssertEqual(updated.rows.map(\.id), [id])
        XCTAssertEqual(updated[id]?.kind, .game)
        XCTAssertEqual(updated[id]?.environment, "Renamed fixture")
    }

    @MainActor
    private func fixture() -> (AppModel, WindowsApplication) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("HarborCatalog-" + UUID().uuidString)
        let model = AppModel(store: StateStore(root: root))
        let container = ContainerRecord(name: "Fixture", wrapperPath: root.appendingPathComponent("Fixture.app").path)
        let app = WindowsApplication(containerID: container.id, name: "Fixture app",
                                     executablePath: root.appendingPathComponent("Fixture.exe").path, workingDirectory: root.path)
        model.state.containers = [container]
        model.state.applications = [app]
        model.catalogSnapshotReady = true
        return (model, app)
    }
}
