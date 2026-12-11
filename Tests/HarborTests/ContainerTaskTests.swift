import XCTest
import os
@testable import Harbor
@testable import HarborCore

final class ContainerTaskTests: XCTestCase {
    @MainActor
    private func fixture() throws -> (AppModel, URL, WindowsApplication, WindowsApplication) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("HarborTaskTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let first = ContainerRecord(name: "A", wrapperPath: root.appendingPathComponent("A.app").path, origin: .managed)
        let second = ContainerRecord(name: "B", wrapperPath: root.appendingPathComponent("B.app").path, origin: .managed)
        let model = AppModel(store: StateStore(root: root), initialState: AppState())
        addTeardownBlock {
            await model.flushWrites()
            try FileManager.default.removeItem(at: root)
        }
        var apps: [WindowsApplication] = []
        for c in [first, second] {
            let app = WindowsApplication(containerID: c.id, name: c.name,
                                         executablePath: root.appendingPathComponent(c.name + ".exe").path, workingDirectory: root.path)
            apps.append(app)
            model.runtime[c.id] = RuntimeInfo(engine: "", renderer: "", hasSteam: true, initialized: true, applicationReady: true)
            model.containerSignals[c.id] = LaunchEvidence()
        }
        model.state.containers = [first, second]
        model.state.applications = apps
        model.catalogSnapshotReady = true
        return (model, root, apps[0], apps[1])
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(condition(), "Timed out waiting for the fixture workflow")
    }

    @MainActor
    func testTwoRealChildrenKeepScopedLocksProgressAndStorageProtection() async throws {
        let (model, root, first, second) = try fixture()
        let firstContainer = try XCTUnwrap(model.container(first.containerID))
        let secondContainer = try XCTUnwrap(model.container(second.containerID))
        let gateA = root.appendingPathComponent("release-a")
        let gateB = root.appendingPathComponent("release-b")
        let gateGlobal = root.appendingPathComponent("release-global")
        // Software fixtures block on their own files and have a bounded fallback.
        let script = #"printf '%s\n' "$1"; n=0; while [ ! -f "$2" ] && [ "$n" -lt 200 ]; do n=$((n + 1)); /bin/sleep 0.05; done"#
        defer {
            try? Data().write(to: gateA)
            try? Data().write(to: gateB)
            try? Data().write(to: gateGlobal)
        }

        let startedA = await model.run(title: "A fixture", containerID: first.containerID, executable: "/bin/sh",
                                arguments: ["-c", script, "fixture", "A stage", gateA.path], success: "A done")
        XCTAssertTrue(startedA)
        let a = try XCTUnwrap(model.state.activity.first?.id)
        XCTAssertFalse(model.quickAction(for: .local(first)).enabled)
        XCTAssertTrue(model.steamPowerDisabled(firstContainer))
        XCTAssertEqual(model.quickAction(for: .local(second)), .launch)
        XCTAssertFalse(model.steamPowerDisabled(secondContainer))
        let duplicateA = await model.run(title: "duplicate A", containerID: first.containerID, executable: "/usr/bin/true",
                                 arguments: [], success: "unexpected")
        XCTAssertFalse(duplicateA)
        let blockedGlobal = await model.run(title: "blocked global", containerID: nil, executable: "/usr/bin/true",
                                 arguments: [], success: "unexpected")
        XCTAssertFalse(blockedGlobal)

        let startedB = await model.run(title: "B fixture", containerID: second.containerID, executable: "/bin/sh",
                                arguments: ["-c", script, "fixture", "B stage", gateB.path], success: "B done")
        XCTAssertTrue(startedB)
        let b = try XCTUnwrap(model.state.activity.first?.id)
        try await waitUntil { model.taskRegistry.presentation(for: b)?.stage == "B stage"
            && model.taskRegistry.presentation(for: a)?.stage == "A stage" }
        XCTAssertEqual(model.activeStage, "A stage")
        XCTAssertTrue(Set([a, b]).isSubset(of: model.storageProtection.taskIDs))
        XCTAssertTrue(Set([gateA.lastPathComponent, gateB.lastPathComponent]).isSubset(of: model.storageProtection.requestNames))

        try Data().write(to: gateA)
        try await waitUntil { !model.isWorking(in: first.containerID) }
        XCTAssertTrue(model.isWorking(in: second.containerID))
        XCTAssertEqual(model.activeStage, "B stage")
        XCTAssertEqual(model.state.activity.first(where: { $0.id == a })?.state, .succeeded)

        try Data().write(to: gateB)
        try await waitUntil { !model.isWorking }
        let startedGlobal = await model.run(title: "global fixture", containerID: nil, executable: "/bin/sh",
                                           arguments: ["-c", script, "fixture", "Global stage", gateGlobal.path],
                                           success: "global done")
        XCTAssertTrue(startedGlobal)
        XCTAssertTrue(model.hasGlobalTask)
        XCTAssertTrue(model.isWorking(in: first.containerID))
        XCTAssertTrue(model.isWorking(in: second.containerID))
        try Data().write(to: gateGlobal)
        try await waitUntil { !model.isWorking }
    }

    @MainActor
    func testPendingInstallerAndSteamCleanupKeepSeparateContainerLocks() async throws {
        let (model, _, first, second) = try fixture()
        let a = try XCTUnwrap(model.container(first.containerID))
        let b = try XCTUnwrap(model.container(second.containerID))
        let record = ActivityRecord(title: "Installer", state: .requested)
        let owner = try XCTUnwrap(model.reserveTask(in: a.id, id: record.id, title: record.title))
        var progress = LaunchProgress(id: record.id, containerID: a.id, appID: nil, title: record.title)
        progress.standalone = true
        progress.installer = true
        model.registerLaunch(progress, for: record, showProgress: true)
        XCTAssertFalse(model.isWorking(in: a.id, excluding: owner))
        model.taskRegistry.release(owner)
        XCTAssertTrue(model.isWorking(in: a.id, excluding: owner))

        let target = LaunchProbeTarget(container: a, game: nil, since: progress.startedAt)
        model.launchTargets[record.id] = target
        model.stopTracking(record.id)
        XCTAssertTrue(model.launchProgress[record.id]?.isPending == true)
        var observed = LaunchEvidence()
        observed.gamePID = 1234
        observed.visibleWindowPIDs = [1234]
        model.publishLaunchObservations([record.id: observed], targets: [record.id: target], sampledAt: Date())
        XCTAssertTrue(model.launchProgress[record.id]?.isObservedRunning == true)
        XCTAssertTrue(model.isWorking(in: a.id))
        XCTAssertEqual(model.quickAction(for: .local(second)), .launch)
        XCTAssertFalse(model.steamPowerDisabled(b))
        observed.exitCode = 0
        model.publishLaunchObservations([record.id: observed], targets: [record.id: target], sampledAt: Date())
        XCTAssertFalse(model.isWorking(in: a.id))

        let now = Date()
        let fakeClient = SteamProcessIdentity(pid: 1234, startedAt: now.addingTimeInterval(-30))
        model.publishSteamObservations([a.id: .running(fakeClient)], targets: [a], sampledAt: now)
        model.publishSteamObservations([a.id: .absent], targets: [a], sampledAt: now.addingTimeInterval(1))
        XCTAssertTrue(model.isWorking(in: a.id))
        XCTAssertEqual(model.quickAction(for: .local(second)), .launch)
        XCTAssertFalse(model.steamPowerDisabled(b))
        // A replacement observation supersedes cleanup before any fixture process probe.
        model.publishSteamObservations([a.id: .running(fakeClient)], targets: [a], sampledAt: now.addingTimeInterval(2))
        try await waitUntil { !model.isWorking(in: a.id) }
    }

    @MainActor
    func testObservedApplicationReleasesItsScopeButProtectsTheLiveLauncher() async throws {
        let (model, root, first, _) = try fixture()
        let container = try XCTUnwrap(model.container(first.containerID))
        let record = ActivityRecord(title: first.name, state: .requested)
        let owner = try XCTUnwrap(model.reserveTask(in: container.id, id: record.id, title: record.title))
        var progress = LaunchProgress(id: record.id, containerID: container.id, appID: nil, title: record.title)
        progress.standalone = true
        progress.applicationID = first.id
        model.registerLaunch(progress, for: record, showProgress: false)

        let gate = root.appendingPathComponent("release-launcher")
        let script = #"n=0; while [ ! -f "$1" ] && [ "$n" -lt 200 ]; do n=$((n + 1)); /bin/sleep 0.05; done"#
        defer { try? Data().write(to: gate) }
        let spawned = await model.run(title: record.title, containerID: container.id, owner: owner, executable: "/bin/sh",
                                arguments: ["-c", script, "fixture", gate.path], success: "launched",
                                requested: true, activityID: record.id)
        XCTAssertTrue(spawned)
        model.taskRegistry.release(owner)
        XCTAssertTrue(model.isWorking(in: container.id))
        XCTAssertNotNil(model.state.lastLaunchedAt?[CatalogRecord.ID.local(first.id).catalogKey])

        let target = LaunchProbeTarget(container: container, game: nil, since: progress.startedAt)
        model.launchTargets[record.id] = target
        var evidence = LaunchEvidence()
        evidence.gamePID = 1234
        evidence.visibleWindowPIDs = [1234]
        model.publishLaunchObservations([record.id: evidence], targets: [record.id: target], sampledAt: Date())
        XCTAssertFalse(model.isWorking(in: container.id))
        XCTAssertTrue(model.storageProtection.taskIDs.contains(record.id))
        XCTAssertTrue(model.storageProtection.requestNames.contains(gate.lastPathComponent))

        try Data().write(to: gate)
        try await waitUntil { !model.taskRegistry.protectedActivityIDs.contains(record.id) }
    }

    @MainActor
    func testShutdownBarrierWaitsForCommittedSubmissionWithoutWaitingForExit() async throws {
        let (model, _, first, second) = try fixture()
        let registry = model.taskRegistry
        let committed = try XCTUnwrap(model.reserveTask(in: first.containerID, title: "Committed"))
        let pending = try XCTUnwrap(model.reserveTask(in: second.containerID, title: "Pending"))
        let submitted = try XCTUnwrap(registry.reserveSpawn(activityID: committed.id, title: "Committed",
                                                            requestName: nil, locksScope: true, for: committed))
        let revoked = try XCTUnwrap(registry.reserveSpawn(activityID: pending.id, title: "Pending",
                                                          requestName: nil, locksScope: true, for: pending))
        XCTAssertTrue(submitted.commit())
        registry.revokePendingSpawns()
        XCTAssertFalse(revoked.commit())

        let (entered, continuation) = AsyncStream<Void>.makeStream()
        var published = false
        var barrierReturned = false
        Task { @MainActor in
            continuation.yield(())
            continuation.finish()
            await registry.waitForCommittedSubmissions()
            XCTAssertTrue(published)
            barrierReturned = true
        }
        for await _ in entered { break }

        published = true
        submitted.publishSubmission()
        try await waitUntil { barrierReturned }
        XCTAssertTrue(registry.protectedActivityIDs.contains(committed.id))
        XCTAssertTrue(model.isWorking(in: first.containerID))
        revoked.publishSubmission()
        _ = registry.finishSpawn(submitted, activityID: committed.id, owner: committed)
        _ = registry.finishSpawn(revoked, activityID: pending.id, owner: pending)
        registry.release(committed)
        registry.release(pending)
    }

    @MainActor
    func testQuickChildExitFollowsDurableSubmission() async throws {
        let (model, _, app, _) = try fixture()
        let record = ActivityRecord(title: app.name, state: .requested)
        let owner = try XCTUnwrap(model.reserveTask(in: app.containerID, id: record.id, title: record.title))
        var progress = LaunchProgress(id: record.id, containerID: app.containerID, appID: nil, title: record.title)
        progress.standalone = true
        progress.applicationID = app.id
        model.registerLaunch(progress, for: record, showProgress: false)
        let key = CatalogRecord.ID.local(app.id).catalogKey
        let writes = OSAllocatedUnfairLock(initialState: [AppState]())
        model.persistence = StatePersistence { state, root in
            try StateStore(root: root).save(state)
            writes.withLock { $0.append(state) }
        }

        let spawned = await model.run(title: record.title, containerID: app.containerID, owner: owner,
                                      executable: "/bin/sh", arguments: ["-c", "exit 9"], success: "submitted",
                                      requested: true, activityID: record.id)
        model.taskRegistry.release(owner)
        XCTAssertTrue(spawned)
        try await waitUntil { model.launchProgress[record.id]?.outcome == .failed }
        await model.flushWrites()

        let submitted = try XCTUnwrap(writes.withLock { snapshots in
            snapshots.first { $0.lastLaunchedAt?[key] != nil }
        })
        XCTAssertEqual(submitted.activity.first { $0.id == record.id }?.state, .requested)
        XCTAssertEqual(writes.withLock { $0.last?.activity.first { $0.id == record.id }?.state }, .failed)
    }

    @MainActor
    func testStopTrackingRevokesWorkerSpawnAndKeepsItsScopeUntilReturn() async throws {
        let (model, root, first, second) = try fixture()
        let record = ActivityRecord(title: first.name, state: .requested)
        let owner = try XCTUnwrap(model.reserveTask(in: first.containerID, id: record.id, title: record.title))
        var progress = LaunchProgress(id: record.id, containerID: first.containerID, appID: nil, title: record.title)
        progress.standalone = true
        progress.applicationID = first.id
        model.registerLaunch(progress, for: record, showProgress: false)
        let reachedWorker = OSAllocatedUnfairLock(initialState: false)
        let resumeWorker = DispatchSemaphore(value: 0)
        let marker = root.appendingPathComponent("spawned")
        let work = Task { @MainActor in
            defer { model.taskRegistry.release(owner) }
            return await model.run(title: record.title, containerID: first.containerID, owner: owner,
                                   executable: "/bin/sh", arguments: ["-c", #"printf spawned > "$1""#, "fixture", marker.path],
                                   success: "unexpected", requested: true, activityID: record.id, beforeSpawn: {
                XCTAssertFalse(Thread.isMainThread)
                reachedWorker.withLock { $0 = true }
                guard resumeWorker.wait(timeout: .now() + 10) == .success else { throw CancellationError() }
            })
        }
        defer { resumeWorker.signal() }
        try await waitUntil { reachedWorker.withLock { $0 } }
        XCTAssertTrue(model.storageProtection.taskIDs.contains(record.id))
        XCTAssertTrue(model.storageProtection.requestNames.contains(marker.lastPathComponent))
        model.stopTracking(record.id)
        XCTAssertTrue(model.isWorking(in: first.containerID))
        XCTAssertEqual(model.quickAction(for: .local(second)), .launch)
        resumeWorker.signal()

        let spawned = await work.value
        XCTAssertFalse(spawned)
        XCTAssertEqual(model.launchProgress[record.id]?.outcome, .stopped)
        XCTAssertNil(model.state.lastLaunchedAt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertFalse(model.isWorking(in: first.containerID))
    }

    @MainActor
    func testSpawnFailureReturnsFalseAndReleasesItsContainer() async throws {
        let (model, root, first, second) = try fixture()
        let spawned = await model.run(title: "Missing launcher", containerID: first.containerID,
                                 executable: root.appendingPathComponent("does-not-exist").path, arguments: [],
                                 success: "unexpected", requested: true)
        XCTAssertFalse(spawned)
        XCTAssertEqual(model.state.activity.first?.state, .failed)
        XCTAssertNil(model.state.lastLaunchedAt)
        XCTAssertFalse(model.isWorking(in: first.containerID))
        XCTAssertEqual(model.quickAction(for: .local(second)), .launch)
    }
}
