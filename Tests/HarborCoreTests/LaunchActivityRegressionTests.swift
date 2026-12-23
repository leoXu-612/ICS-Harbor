import XCTest
@testable import HarborCore

final class LaunchActivityRegressionTests: XCTestCase {
    func testEvictedRequestStillRoutesLauncherFailureToLiveProgress() {
        var state = AppState()
        let request = ActivityRecord(title: "Launch Steam", state: .requested)
        let progress = LaunchProgress(id: request.id, containerID: UUID(), appID: nil, title: "Steam")
        let liveProgress = [request.id: progress]
        state.prependActivity(request)
        for index in 0..<80 {
            state.prependActivity(ActivityRecord(title: "Later task \(index)"))
        }
        let retainedIDs = state.activity.map(\.id)
        XCTAssertFalse(retainedIDs.contains(request.id))

        let dispatchID = state.beginTaskActivity(title: request.title, reusing: request.id)

        XCTAssertEqual(dispatchID, request.id)
        XCTAssertEqual(liveProgress[dispatchID], progress)
        XCTAssertNil(liveProgress[dispatchID]?.launcherExitFailure(0))
        XCTAssertEqual(liveProgress[dispatchID]?.launcherExitFailure(7),
                       "启动器退出（7）。可查看 Steam 提示或诊断；不会自动重启。")
        XCTAssertEqual(state.activity.map(\.id), retainedIDs)
    }

    func testNewDispatchRegistersTheReturnedActivityID() {
        var state = AppState()
        let id = state.beginTaskActivity(title: "Prepare", reusing: nil)

        XCTAssertEqual(state.activity.map(\.id), [id])
        XCTAssertEqual(state.activity.first?.state, .running)
    }

    func testStopDuringStandaloneProbeSuppressesDispatchAndFocus() {
        var progress = LaunchProgress(containerID: UUID(), appID: nil, title: "App")
        progress.standalone = true
        var existingWindow = LaunchEvidence()
        existingWindow.gamePID = 42
        existingWindow.visibleWindowPIDs = [42]

        progress.stop(at: progress.startedAt.addingTimeInterval(1))

        XCTAssertNil(progress.actionAfterStandaloneProbe(nil, isWorking: true))
        XCTAssertNil(progress.actionAfterStandaloneProbe(existingWindow, isWorking: false))
        progress.installer = true
        XCTAssertNil(progress.actionAfterStandaloneProbe(existingWindow, isWorking: false))
    }

    func testPendingStandaloneProbeKeepsExistingFocusAndDispatchRules() {
        var progress = LaunchProgress(containerID: UUID(), appID: nil, title: "App")
        progress.standalone = true
        var existing = LaunchEvidence()
        existing.gamePID = 42

        if case .focusExisting(let evidence)? = progress.actionAfterStandaloneProbe(existing, isWorking: false) {
            XCTAssertEqual(evidence.gamePID, 42)
        } else {
            XCTFail("A pending application should focus its existing process.")
        }
        if case .dispatch? = progress.actionAfterStandaloneProbe(nil, isWorking: false) {} else {
            XCTFail("A pending application without an existing process should dispatch.")
        }
        progress.installer = true
        if case .dispatch? = progress.actionAfterStandaloneProbe(existing, isWorking: false) {} else {
            XCTFail("A pending installer should dispatch.")
        }
    }

    func testComponentJobStartingDuringStandaloneProbeRefusesNewDispatch() {
        var progress = LaunchProgress(containerID: UUID(), appID: nil, title: "App")
        progress.standalone = true
        var evidence = LaunchEvidence()
        evidence.gamePID = 42

        if case .refuseDispatch? = progress.actionAfterStandaloneProbe(nil, isWorking: true) {} else {
            XCTFail("A component job should block a new application dispatch.")
        }
        if case .focusExisting? = progress.actionAfterStandaloneProbe(evidence, isWorking: true) {} else {
            XCTFail("An existing application can still be focused during the component job.")
        }
        progress.installer = true
        if case .refuseDispatch? = progress.actionAfterStandaloneProbe(evidence, isWorking: true) {} else {
            XCTFail("An installer needs a new dispatch, even if a process was observed.")
        }
    }

    func testSteamDiskFailureStopsBeforeDispatch() {
        var progress = LaunchProgress(containerID: UUID(), appID: "730", title: "CS2")
        var evidence = LaunchEvidence()
        evidence.diskError = true
        if case .dispatch? = progress.actionAfterSteamProbe(nil) {} else {
            XCTFail("An uneventful pending Steam request should dispatch.")
        }

        progress.observe(evidence, at: progress.startedAt.addingTimeInterval(1))

        XCTAssertEqual(progress.outcome, .failed)
        XCTAssertNil(progress.actionAfterSteamProbe(evidence))
        XCTAssertNil(progress.launcherExitFailure(7))
    }

    func testRequestSubmissionPreservesTerminalHistory() {
        var new = ActivityRecord(title: "Send request")
        new.markRequestSubmitted()
        XCTAssertEqual(new.state, .requested)

        for terminal: TaskState in [.succeeded, .failed] {
            var finished = ActivityRecord(title: "Launch", detail: "Final result", state: terminal)
            finished.markRequestSubmitted()
            XCTAssertEqual(finished.state, terminal)
            XCTAssertEqual(finished.detail, "Final result")
        }
    }

    func testTimestampOnlySamplesLeaveHistoryAtLastMeaningfulProgress() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var history = ActivityRecord(title: "CS2", state: .requested)
        var live = LaunchProgress(id: history.id, containerID: UUID(), appID: "730", title: history.title, now: start)
        live.checkedAt = start
        live.transfer = TransferProgress(completed: 50, total: 100, recordedAt: start)
        history.applyLaunchSnapshot(live)

        for elapsed in [2.0, 4.0, 60.0] {
            let previousSample = live
            let now = start.addingTimeInterval(elapsed)
            live.transfer?.recordedAt = now
            live.checkedAt = now
            if live.hasSnapshotChanges(since: previousSample) {
                history.applyLaunchSnapshot(live)
            }
            XCTAssertEqual(history.launch?.transfer?.recordedAt, start)
        }

        let previousSample = live
        let totalChangedAt = start.addingTimeInterval(62)
        live.checkedAt = totalChangedAt
        live.transfer = TransferProgress(completed: 50, total: 200, recordedAt: totalChangedAt)
        if live.hasSnapshotChanges(since: previousSample) {
            history.applyLaunchSnapshot(live)
        }
        XCTAssertEqual(history.launch?.transfer?.completed, 50)
        XCTAssertEqual(history.launch?.transfer?.total, 200)
        XCTAssertEqual(history.launch?.transfer?.recordedAt, totalChangedAt)
    }
}
