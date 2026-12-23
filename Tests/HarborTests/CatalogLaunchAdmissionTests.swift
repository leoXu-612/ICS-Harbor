import XCTest
@testable import Harbor
@testable import HarborCore

final class CatalogLaunchAdmissionTests: XCTestCase {
    func testLaunchRequiresAbsenceInBothProcessMatchers() throws {
        let process = CatalogLiveProcess(hostPID: 42, executable: #"C:\Fixture.exe"#, startedAt: .distantPast, hasWindow: false)
        XCTAssertNoThrow(try CatalogLaunchAdmission.requireAbsent(nil))
        XCTAssertThrowsError(try CatalogLaunchAdmission.requireAbsent([]))
        XCTAssertThrowsError(try CatalogLaunchAdmission.requireAbsent([process]))

        var launch = LaunchEvidence()
        launch.gamePID = process.hostPID
        XCTAssertThrowsError(try CatalogLaunchAdmission.requireAbsent(nil, evidence: launch))
    }

    @MainActor
    func testStaleStartNeitherClosesRunningProcessNorStartsReplacementRecord() async {
        let (model, _, app) = fixture()
        let original = CatalogRecord.local(app)
        let key = original.id.catalogKey
        XCTAssertEqual(model.quickAction(for: original), .launch)
        model.liveCatalogProcesses[key] = [CatalogLiveProcess(hostPID: 42, executable: #"C:\Fixture.exe"#,
                                                              startedAt: .distantPast, hasWindow: true)]
        XCTAssertEqual(model.quickAction(for: original), .close)
        model.performQuickAction(original)
        XCTAssertTrue(model.catalogRequests.isEmpty)

        model.liveCatalogProcesses = [:]
        var replacement = app
        replacement.executablePath = app.workingDirectory + "/Replacement.exe"
        model.state.applications = [replacement]
        XCTAssertEqual(model.quickAction(for: .local(replacement)), .launch)
        model.performQuickAction(original)
        XCTAssertTrue(model.launchProgress.isEmpty)
        XCTAssertTrue(model.taskRegistry.protectedActivityIDs.isEmpty)
    }

    @MainActor
    func testAdmissionRemainsBoundToPendingRequestAndExactTarget() async throws {
        let (model, container, app) = fixture()
        let target = CatalogRecord.local(app)
        let admission = CatalogLaunchAdmission(key: target.id.catalogKey, games: [], applications: [app], containers: [container])
        let activity = ActivityRecord(title: "Fixture", detail: "", state: .requested)
        let owner = try XCTUnwrap(model.reserveTask(in: container.id, id: activity.id, title: activity.title))
        let progress = LaunchProgress(id: activity.id, containerID: container.id, appID: nil, title: activity.title)
        model.registerLaunch(progress, for: activity, showProgress: true)
        XCTAssertTrue(model.launchRequestIsCurrent(owner, container: container, record: target, admission: admission))

        model.liveCatalogProcesses[admission.key] = []
        XCTAssertFalse(model.launchRequestIsCurrent(owner, container: container, record: target, admission: admission))
        model.liveCatalogProcesses = [:]
        model.launchProgress[activity.id]?.stop(at: Date())
        XCTAssertFalse(model.launchRequestIsCurrent(owner, container: container, record: target, admission: admission))
    }

    @MainActor
    private func fixture() -> (AppModel, ContainerRecord, WindowsApplication) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("HarborLaunchAdmission-" + UUID().uuidString)
        let container = ContainerRecord(name: "Fixture", wrapperPath: root.appendingPathComponent("Fixture.app").path)
        let app = WindowsApplication(containerID: container.id, name: "Fixture",
                                     executablePath: root.appendingPathComponent("Fixture.exe").path, workingDirectory: root.path)
        let model = AppModel(store: StateStore(root: root), initialState: AppState())
        model.state.containers = [container]
        model.state.applications = [app]
        model.catalogSnapshotReady = true
        return (model, container, app)
    }
}
