import Foundation
import XCTest
@testable import Harbor
@testable import HarborCore

final class SteamExitActionAuthorityTests: XCTestCase {
    @MainActor
    func testReplacementClientWithReusedPIDInvalidatesExitCleanup() async throws {
        let (model, container, owner) = try fixture()
        let cutoff = Date(timeIntervalSince1970: 100)
        let original = SteamProcessIdentity(pid: 42, startedAt: cutoff - 10)
        var watch = SteamExitWatch()
        watch.observe(.running(original), at: cutoff)
        watch.observe(.absent, at: cutoff + 1)
        model.steamExitWatches[container.id] = watch
        let request = SteamResidualCleanupRequest(container: container, containers: [container], cutoff: cutoff,
                                                  owner: owner, atStartup: false)
        XCTAssertTrue(request.isCurrent(in: model))

        let replacement = SteamProcessIdentity(pid: original.pid, startedAt: cutoff + 2)
        model.steamPowerRequests[container.id] = false
        model.polling.steamSamples[container.id] = (cutoff + 3, .running(replacement))
        let unpublished = SpawnPermit()
        XCTAssertFalse(request.commitSignal(unpublished, in: model))
        XCTAssertFalse(unpublished.hasCommitted)

        model.polling.steamSamples = [:]
        watch.observe(.running(replacement), at: cutoff + 3)
        model.steamExitWatches[container.id] = watch
        let permit = SpawnPermit()
        XCTAssertFalse(request.commitSignal(permit, in: model))
        XCTAssertFalse(permit.hasCommitted)
    }

    @MainActor
    func testStartupCleanupCannotCommitAfterAnotherOwnerTakesTheScope() async throws {
        let (model, container, owner) = try fixture()
        let request = SteamResidualCleanupRequest(container: container, containers: [container], cutoff: Date(),
                                                  owner: owner, atStartup: true)
        XCTAssertTrue(request.isCurrent(in: model))
        XCTAssertNil(model.reserveTask(in: container.id, title: "Competing launch"))

        model.taskRegistry.release(owner)
        _ = try XCTUnwrap(model.reserveTask(in: container.id, id: owner.id, title: "Replacement owner"))
        XCTAssertFalse(request.commitSignal(SpawnPermit(), in: model))
    }

    @MainActor
    func testCancellationRevokesUncommittedSignalEvenWhileOwnerIsCurrent() async throws {
        let (model, container, owner) = try fixture()
        let request = SteamResidualCleanupRequest(container: container, containers: [container], cutoff: Date(),
                                                  owner: owner, atStartup: true)
        XCTAssertTrue(request.isCurrent(in: model))
        let revoked = SpawnPermit()
        XCTAssertTrue(revoked.revoke())
        XCTAssertFalse(request.commitSignal(revoked, in: model))

        let committed = SpawnPermit()
        XCTAssertTrue(request.commitSignal(committed, in: model))
        XCTAssertFalse(committed.revoke())
        XCTAssertTrue(committed.hasCommitted)
    }

    @MainActor
    private func fixture() throws -> (AppModel, ContainerRecord, TaskOwner) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("HarborSteamExitAuthority-" + UUID().uuidString)
        let container = ContainerRecord(name: "Fixture", wrapperPath: root.appendingPathComponent("Fixture.app").path)
        var state = AppState()
        state.containers = [container]
        let model = AppModel(store: StateStore(root: root), initialState: state)
        let owner = try XCTUnwrap(model.reserveTask(in: container.id, title: "Cleanup"))
        return (model, container, owner)
    }
}
