import XCTest
@testable import HarborCore

final class SteamExitTests: XCTestCase {
    private let first = SteamProcessIdentity(pid: 120, startedAt: Date(timeIntervalSince1970: 10))
    private let second = SteamProcessIdentity(pid: 121, startedAt: Date(timeIntervalSince1970: 11))
    private let cutoff = Date(timeIntervalSince1970: 20)

    func testUnknownAndOutOfOrderSamplesDoNotEndRunningSession() {
        var watch = SteamExitWatch()
        XCTAssertNil(watch.observe(.absent, at: cutoff - 1))
        XCTAssertNil(watch.observe(.running(first), at: cutoff))
        XCTAssertNil(watch.observe(.inconclusive, at: cutoff + 1))
        XCTAssertEqual(watch.client, first)
        XCTAssertNil(watch.observe(.absent, at: cutoff - 1))
        XCTAssertEqual(watch.client, first)
        XCTAssertEqual(watch.observe(.absent, at: cutoff + 2), cutoff)
        XCTAssertNil(watch.client)
        XCTAssertEqual(watch.cleanupCutoff, cutoff)
        XCTAssertNil(watch.observe(.absent, at: cutoff + 3))
        XCTAssertEqual(watch.cleanupCutoff, cutoff)
        XCTAssertNil(watch.observe(.running(second), at: cutoff + 4))
        XCTAssertNil(watch.cleanupCutoff)
    }

    func testReplacementClientWithSamePIDDoesNotTriggerCleanup() {
        let replacement = SteamProcessIdentity(pid: first.pid, startedAt: cutoff + 1)
        var watch = SteamExitWatch()
        XCTAssertNil(watch.observe(.running(first), at: cutoff))
        XCTAssertNil(watch.observe(.running(replacement), at: cutoff + 2))
        XCTAssertEqual(watch.client, replacement)
        XCTAssertEqual(watch.observe(.absent, at: cutoff + 3), cutoff + 2)
    }

    func testBusyAndUncertainTeardownCanResolveWithinRetryWindow() async {
        var snapshots: [SteamResidualSnapshot] = [.busy, .inconclusive, .idle([first]), .idle([first])]
        var waits: [Duration] = []
        var signals: [SteamResidualSignal] = []
        let result = await SteamResidualCleanup.run(before: cutoff, inspect: { snapshots.removeFirst() },
            signal: { _, stage in signals.append(stage); return true },
            verifyGone: { _ in waits.count == 4 }, wait: { waits.append($0) })
        XCTAssertEqual(result, .cleared(1))
        XCTAssertEqual(waits, [.seconds(2), .seconds(1), .seconds(1), .seconds(1)])
        XCTAssertEqual(signals, [.terminate])
    }

    func testUnsafeAndNewRuntimeStatesNeverSignal() async {
        let newDevice = SteamProcessIdentity(pid: 122, startedAt: cutoff + 1)
        for snapshot: SteamResidualSnapshot in [.busy, .inconclusive, .superseded, .idle([first, newDevice])] {
            var samples = 0
            let result = await SteamResidualCleanup.run(before: cutoff, inspect: { samples += 1; return snapshot },
                signal: { _, _ in XCTFail("Unexpected signal"); return false }, verifyGone: { _ in false }, wait: { _ in })
            XCTAssertEqual(result, .skipped)
            XCTAssertEqual(samples, snapshot == .busy || snapshot == .inconclusive ? 6 : 1)
        }
    }

    func testReusedPIDIsNeverSignaledAndIsVerifiedGone() async {
        let replacement = SteamProcessIdentity(pid: first.pid, startedAt: cutoff - 1)
        var snapshots: [SteamResidualSnapshot] = [.idle([first]), .idle([replacement])]
        let result = await SteamResidualCleanup.run(before: cutoff, inspect: { snapshots.removeFirst() },
            signal: { _, _ in XCTFail("Replacement PID selected"); return false },
            verifyGone: { $0 == first && snapshots.isEmpty }, wait: { _ in })
        XCTAssertEqual(result, .cleared(1))
    }

    func testFreshActivityStopsFurtherSignalsAndKeepsRemainingCount() async {
        var snapshots: [SteamResidualSnapshot] = [.idle([first, second]), .idle([first, second]), .busy]
        var signaled: [SteamProcessIdentity] = []
        let result = await SteamResidualCleanup.run(before: cutoff, inspect: { snapshots.removeFirst() },
            signal: { candidate, _ in signaled.append(candidate); return true },
            verifyGone: { _ in false }, wait: { _ in })
        XCTAssertEqual(signaled, [first])
        XCTAssertEqual(result, .incomplete(2))
    }

    func testKillRequiresSuccessfulTermAndReconfirmation() async {
        var signals: [SteamResidualSignal] = []
        let result = await SteamResidualCleanup.run(before: cutoff, inspect: { .idle([first, second]) },
            signal: { candidate, stage in
                if candidate == first { signals.append(stage) }
                else { XCTAssertEqual(stage, .terminate) }
                return candidate == first
            }, verifyGone: { $0 == first && signals.last == .kill }, wait: { _ in })
        XCTAssertEqual(signals, [.terminate, .kill])
        XCTAssertEqual(result, .incomplete(1))
    }

    func testReusedPIDOrNewActivityAfterTermPreventsKill() async {
        let replacement = SteamProcessIdentity(pid: first.pid, startedAt: cutoff + 1)
        for final in [SteamResidualSnapshot.idle([replacement]), .busy, .superseded] {
            var snapshots: [SteamResidualSnapshot] = [.idle([first]), .idle([first]), final]
            var signals: [SteamResidualSignal] = []
            let result = await SteamResidualCleanup.run(before: cutoff, inspect: { snapshots.removeFirst() },
                signal: { _, stage in signals.append(stage); return true },
                verifyGone: { _ in false }, wait: { _ in })
            XCTAssertEqual(signals, [.terminate])
            XCTAssertEqual(result, .incomplete(1))
        }
    }
}
