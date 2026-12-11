import Foundation
import HarborCore
import XCTest
@testable import Harbor

final class CatalogProjectionTests: XCTestCase {
    @MainActor
    func testProgressSamplesReuseRowsUntilDisplayedStateChanges() async {
        let (model, app) = fixture()
        let projection = CatalogProjection()
        func snapshot(_ filter: UnifiedCatalogFilter = .init(), readable: Bool = true) -> CatalogProjection.Snapshot {
            projection.snapshot(model: model, source: .local, fileReadability: [app.executablePath: readable],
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
        progress.outcome = .windowDetected
        model.launchProgress[progress.id] = progress
        model.liveCatalogProcesses[id.catalogKey] = [
            CatalogLiveProcess(hostPID: 123, executable: "C:\\Fixture.exe", startedAt: now, hasWindow: true)
        ]
        XCTAssertEqual(snapshot(runningOnly).rows.map(\.id), [id])

        model.liveCatalogProcesses = [:]
        progress.fail("Fixture", at: now.addingTimeInterval(3))
        model.launchProgress[progress.id] = progress
        XCTAssertEqual(snapshot()[id]?.status, .failed)
        let unreadable = snapshot(readable: false)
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

        XCTAssertEqual(projection.snapshot(model: model, source: nil, fileReadability: [:], filter: all, sort: ascending)
            .rows.map(\.name), [other.name, app.name])
        XCTAssertEqual(projection.snapshot(model: model, source: nil, fileReadability: [:], filter: all, sort: descending)
            .rows.map(\.name), [app.name, other.name])
        XCTAssertNil(projection.snapshot(model: model, source: .steam, fileReadability: [:], filter: all, sort: ascending)[id])
        XCTAssertNil(projection.snapshot(model: model, source: .local, fileReadability: [:], filter: favorites, sort: ascending)[id])

        model.state.favorites.insert(id.catalogKey)
        model.state.classify(id.catalogKey, as: .game, default: .application)
        model.state.containers[0].name = "Renamed fixture"
        let updated = projection.snapshot(model: model, source: .local, fileReadability: [:], filter: favorites, sort: ascending)
        XCTAssertEqual(updated.total, 2)
        XCTAssertEqual(updated.rows.map(\.id), [id])
        XCTAssertEqual(updated[id]?.kind, .game)
        XCTAssertEqual(updated[id]?.environment, "Renamed fixture")
    }

    @MainActor
    func testRecentSortUsesLaunchDatesAndPutsUnlaunchedEntriesLast() async {
        let (model, app) = fixture()
        var neverLaunched = app
        neverLaunched.id = UUID()
        neverLaunched.name = "A never launched"
        var recent = app
        recent.id = UUID()
        recent.name = "Z recent"
        model.state.applications = [neverLaunched, app, recent]
        let firstID = CatalogRecord.ID.local(app.id)
        let recentID = CatalogRecord.ID.local(recent.id)
        let neverID = CatalogRecord.ID.local(neverLaunched.id)
        let projection = CatalogProjection()
        func sortedIDs() -> [CatalogRecord.ID] {
            projection.snapshot(model: model, source: .local, fileReadability: [:],
                                filter: .init(), sort: UnifiedCatalogEntry.recentSort).rows.map(\.id)
        }

        XCTAssertEqual(sortedIDs(), [neverID, firstID, recentID])
        model.state.lastLaunchedAt = [
            firstID.catalogKey: Date(timeIntervalSince1970: 1),
            recentID.catalogKey: Date(timeIntervalSince1970: 2)
        ]
        XCTAssertEqual(sortedIDs(), [recentID, firstID, neverID])
        model.state.lastLaunchedAt?[firstID.catalogKey] = Date(timeIntervalSince1970: 3)
        XCTAssertEqual(sortedIDs(), [firstID, recentID, neverID])
    }

    @MainActor
    func testPrimaryActionUsesDisplayedStateAndNeverTurnsACloseIntoALaunch() async {
        let (model, app) = fixture()
        let record = CatalogRecord.local(app)
        func entry(readable: Bool? = true) -> UnifiedCatalogEntry {
            UnifiedCatalogEntry(record: record, model: model,
                                fileReadability: readable.map { [app.executablePath: $0] } ?? [:])
        }
        let checking = entry(readable: nil)
        XCTAssertEqual(checking.status, .registered)
        XCTAssertEqual(checking.primaryAction(launchEnabled: true), .inspect)
        XCTAssertFalse(checking.action.enabled)
        XCTAssertEqual(checking.inspectorNote, "正在检查 EXE 是否可读，请稍候。")
        let ready = entry()
        XCTAssertEqual(ready.status, .localReady)
        XCTAssertEqual(ready.statusTitle, "本地就绪")
        XCTAssertEqual(ready.inspectorNote, CatalogStatus.localReady.help)
        XCTAssertEqual(ready.primaryAction(launchEnabled: true), .launch)
        XCTAssertEqual(ready.primaryAction(launchEnabled: false), .inspect)
        XCTAssertEqual(entry(readable: false).primaryAction(launchEnabled: true), .inspect)
        XCTAssertTrue(entry(readable: false).inspectorNote?.contains("EXE 不可读") == true)

        let now = Date(timeIntervalSince1970: 100)
        let visible = CatalogLiveProcess(hostPID: 123, executable: "C:\\Fixture.exe", startedAt: now, hasWindow: true)
        let windowless = CatalogLiveProcess(hostPID: 124, executable: "C:\\Fixture.exe", startedAt: now, hasWindow: false)
        model.liveCatalogProcesses[record.id.catalogKey] = [visible]
        let running = entry()
        XCTAssertTrue(model.launchProgress.isEmpty)
        XCTAssertEqual(running.primaryAction(launchEnabled: true), .focus(visible))
        XCTAssertEqual(entry(readable: nil).primaryAction(launchEnabled: true), .focus(visible))
        XCTAssertEqual(running.primaryAction(launchEnabled: false), .inspect)
        XCTAssertFalse(ready.launchIfCurrent(in: model))
        model.catalogRequests[record.id.catalogKey] = .unavailable("环境暂时禁止关闭")
        XCTAssertEqual(entry().status, .running)
        XCTAssertEqual(entry().primaryAction(launchEnabled: true), .focus(visible))
        model.catalogRequests.removeAll()

        model.liveCatalogProcesses[record.id.catalogKey] = [windowless]
        XCTAssertEqual(entry().primaryAction(launchEnabled: true), .inspect)
        XCTAssertNotNil(entry().inspectorNote)
        model.liveCatalogProcesses[record.id.catalogKey] = [visible, windowless]
        XCTAssertEqual(entry().status, .uncertain)
        XCTAssertEqual(entry().primaryAction(launchEnabled: true), .inspect)
        XCTAssertNotNil(entry().inspectorNote)

        model.liveCatalogProcesses.removeAll()
        XCTAssertFalse(running.launchIfCurrent(in: model))
        model.catalogRequests[record.id.catalogKey] = .closing
        XCTAssertEqual(entry().primaryAction(launchEnabled: true), .inspect)
        model.catalogRequests[record.id.catalogKey] = .starting
        XCTAssertEqual(entry().primaryAction(launchEnabled: true), .inspect)
        model.catalogRequests.removeAll()
        model.catalogSnapshotReady = false
        XCTAssertEqual(entry().status, .registered)
        XCTAssertEqual(entry().primaryAction(launchEnabled: true), .inspect)
    }

    @MainActor
    func testSharedExecutableKeepsDistinctRowsAndOneReadabilityResult() async {
        let (model, app) = fixture()
        let otherContainer = ContainerRecord(name: "Other fixture", wrapperPath: app.workingDirectory + "/Other.app")
        model.state.containers.append(otherContainer)
        var other = app
        other.id = UUID()
        other.containerID = otherContainer.id
        model.state.applications = [app, other, app]
        let projection = CatalogProjection()
        let firstID = CatalogRecord.ID.local(app.id)
        let secondID = CatalogRecord.ID.local(other.id)

        func snapshot(_ readability: [String: Bool]) -> CatalogProjection.Snapshot {
            projection.snapshot(model: model, source: .local, fileReadability: readability,
                                filter: .init(), sort: UnifiedCatalogEntry.nameSort)
        }

        let checking = snapshot([:])
        XCTAssertEqual(checking.total, 2)
        XCTAssertEqual(Set(checking.rows.map(\.id)), [firstID, secondID])
        for id in [firstID, secondID] {
            XCTAssertEqual(checking[id]?.primaryAction(launchEnabled: true), .inspect)
        }
        let ready = snapshot([app.executablePath: true])
        XCTAssertEqual(ready[firstID]?.record.containerID, app.containerID)
        XCTAssertEqual(ready[secondID]?.record.containerID, otherContainer.id)
        XCTAssertEqual(ready[firstID]?.primaryAction(launchEnabled: true), .launch)
        XCTAssertEqual(ready[secondID]?.primaryAction(launchEnabled: true), .launch)
    }

    func testNarrowSelectionKeepsTableUntilDetailsAreExplicitlyOpened() {
        let selection = CatalogRecord.ID.local(UUID())
        let another = CatalogRecord.ID.local(UUID())
        let automatic = CatalogInspectorPresentation.automatic
        XCTAssertFalse(automatic.isVisible(for: selection, sideBySide: false))
        XCTAssertTrue(automatic.isVisible(for: selection, sideBySide: true))
        XCTAssertTrue(CatalogInspectorPresentation.shown(selection).isVisible(for: selection, sideBySide: false))
        XCTAssertFalse(CatalogInspectorPresentation.shown(selection).isVisible(for: another, sideBySide: false))
        let dismissed = CatalogInspectorPresentation.dismissed(selection)
        XCTAssertFalse(dismissed.isVisible(for: selection, sideBySide: true))
        XCTAssertEqual(dismissed.afterSelecting(another), .automatic)
    }

    @MainActor
    private func fixture() -> (AppModel, WindowsApplication) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("HarborCatalog-" + UUID().uuidString)
        let model = AppModel(store: StateStore(root: root), initialState: AppState())
        let container = ContainerRecord(name: "Fixture", wrapperPath: root.appendingPathComponent("Fixture.app").path)
        let app = WindowsApplication(containerID: container.id, name: "Fixture app",
                                     executablePath: root.appendingPathComponent("Fixture.exe").path, workingDirectory: root.path)
        model.state.containers = [container]
        model.state.applications = [app]
        model.catalogSnapshotReady = true
        return (model, app)
    }
}
