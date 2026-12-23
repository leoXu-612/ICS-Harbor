import XCTest
@testable import HarborCore

final class ActivityBookkeepingTests: XCTestCase {
    func testPrependingKeepsTheNewest80Records() {
        var state = AppState()
        let records = (0..<82).map { ActivityRecord(title: "Task \($0)") }
        for record in records { state.prependActivity(record) }
        XCTAssertEqual(state.activity.map(\.id), records.suffix(80).reversed().map(\.id))
    }

    func testInterruptionRecoversTasksAndStopsOnlyPendingLaunches() throws {
        var state = AppState()
        let containerID = UUID()
        let task = ActivityRecord(title: "Prepare", detail: "Checking files")
        var pending = ActivityRecord(title: "Steam", detail: "Waiting", state: .requested)
        pending.launch = LaunchProgress(id: pending.id, containerID: containerID, appID: nil, title: pending.title)
        pending.log = "Existing log"
        var runningWithPendingLaunch = pending
        runningWithPendingLaunch.id = UUID()
        runningWithPendingLaunch.launch?.id = runningWithPendingLaunch.id
        runningWithPendingLaunch.state = .running
        var finished = pending
        finished.id = UUID()
        finished.launch?.id = finished.id
        finished.state = .succeeded
        finished.launch?.outcome = .windowDetected
        state.activity = [task, pending, runningWithPendingLaunch, finished]

        state.interruptActivities()
        let restored = try JSONDecoder().decode(AppState.self, from: JSONEncoder().encode(state))

        XCTAssertEqual(restored.activity.map(\.state), [.failed, .requested, .failed, .succeeded])
        XCTAssertEqual(restored.activity[0].detail, "上次会话未记录任务结束。已下载文件保留，请检查后重试；不会自动重建容器。")
        for record in restored.activity[1...2] {
            let launch = try XCTUnwrap(record.launch)
            XCTAssertEqual(launch.outcome, .stopped)
            XCTAssertEqual(try XCTUnwrap(launch.endedAt), launch.lastChangeAt)
            XCTAssertEqual(record.detail, "Harbor 上次会话已结束，旧启动请求未自动重发。")
            XCTAssertEqual(record.log, pending.log)
        }
        XCTAssertEqual(restored.activity[3].launch, finished.launch)
        XCTAssertEqual(restored.activity[3].detail, finished.detail)
    }

    func testApplyingLaunchSnapshotKeepsActivityStatusRules() {
        var record = ActivityRecord(title: "Launch", detail: "Preparing", state: .requested)
        var progress = LaunchProgress(id: record.id, containerID: UUID(), appID: nil, title: "Steam")
        let cases: [(LaunchOutcome, Bool, TaskState)] = [
            (.pending, false, .requested),
            (.windowDetected, false, .succeeded),
            (.exited, false, .requested),
            (.exited, true, .succeeded),
            (.failed, false, .failed),
            (.stopped, false, .requested)
        ]
        for (outcome, standalone, expectedState) in cases {
            progress.outcome = outcome
            progress.standalone = standalone
            record.applyLaunchSnapshot(progress)
            XCTAssertEqual(record.launch, progress)
            XCTAssertEqual(record.state, expectedState)
            XCTAssertEqual(record.detail, progress.heading + "。" + progress.explanation)
        }
    }

    func testPollingOnlyPersistsChangesToTrackedSnapshotFields() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let later = start.addingTimeInterval(2)
        var snapshot = LaunchProgress(containerID: UUID(), appID: "730", title: "CS2", now: start)
        snapshot.transfer = TransferProgress(completed: 50, total: 100, recordedAt: start)
        var live = snapshot
        live.checkedAt = later
        live.transfer = TransferProgress(completed: 50, total: 100, recordedAt: later)
        XCTAssertFalse(live.hasSnapshotChanges(since: snapshot))

        live.transfer?.total = 200
        XCTAssertTrue(live.hasSnapshotChanges(since: snapshot))
        live.transfer?.total = 100
        live.transfer?.completed = 60
        XCTAssertTrue(live.hasSnapshotChanges(since: snapshot))
        live = snapshot
        live.targetPID = 1
        XCTAssertTrue(live.hasSnapshotChanges(since: snapshot))
        live = snapshot
        live.completed.insert(.files)
        XCTAssertTrue(live.hasSnapshotChanges(since: snapshot))
        live = snapshot
        live.connection = .online
        XCTAssertTrue(live.hasSnapshotChanges(since: snapshot))
        live = snapshot
        live.steamPID = 1
        XCTAssertTrue(live.hasSnapshotChanges(since: snapshot))
        live = snapshot
        live.outcome = .exited
        XCTAssertTrue(live.hasSnapshotChanges(since: snapshot))
    }

    func testTaskExitKeepsRequestsDistinctFromCompletedTasks() {
        var task = ActivityRecord(title: "Task")
        task.recordTaskExit(0, requested: false, success: "Complete")
        XCTAssertEqual(task.state, .succeeded)
        XCTAssertEqual(task.detail, "Complete")

        task.recordTaskExit(0, requested: true, success: "Sent")
        XCTAssertEqual(task.state, .requested)
        XCTAssertEqual(task.detail, "Sent")

        task.recordTaskExit(2, requested: true, success: "Sent")
        XCTAssertEqual(task.state, .failed)
        XCTAssertEqual(task.detail, "任务未完成（退出码 2）。原文件保留，可查看日志后重试。")
    }
}
