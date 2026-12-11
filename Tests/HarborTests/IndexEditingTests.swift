import Observation
import XCTest
import os
@testable import Harbor
@testable import HarborCore

final class IndexEditingTests: XCTestCase {
    private func fixture() throws -> (StateStore, ContainerRecord, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("HarborIndex-" + UUID().uuidString)
        let store = StateStore(root: root)
        let container = ContainerRecord(name: "Fixture", wrapperPath: root.appendingPathComponent("Wine.app").path)
        let target = root.appendingPathComponent("Target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let dosDevices = URL(fileURLWithPath: container.prefix).appendingPathComponent("dosdevices")
        try FileManager.default.createDirectory(at: dosDevices, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: dosDevices.appendingPathComponent("c:"), withDestinationURL: target)
        return (store, container, target)
    }

    private func makeGame(in container: ContainerRecord) -> GameRecord {
        GameRecord(containerID: container.id, appID: "123", name: "Game", libraryID: "library",
                   libraryWindowsPath: "C:", installDirectory: nil, sizeOnDisk: 0, buildID: nil,
                   availability: .ready, coverPath: nil, heroPath: nil)
    }

    @MainActor
    func testSuccessfulEditsWriteBeforePublishingAndPreservePresetHistory() async throws {
        let (store, container, target) = try fixture()
        var state = AppState()
        state.containers = [container]
        try store.save(state)
        let model = await AppModel(store: store)
        let game = makeGame(in: container)
        var edited = GamePreset()
        edited.showProgress = false
        let preset = edited

        withObservationTracking { _ = model.state } onChange: {
            XCTAssertEqual(try? store.load().presets[game.id], preset)
        }
        let presetSaved = await model.savePreset(preset, for: game)
        XCTAssertTrue(presetSaved)
        XCTAssertEqual(model.state.presets[game.id], preset)
        XCTAssertEqual(model.state.previousPresets[game.id], GamePreset())
        await model.restorePreset(for: game)
        XCTAssertEqual(try store.load().presets[game.id], GamePreset())
        XCTAssertEqual(try store.load().previousPresets[game.id], preset)

        let exe = target.appendingPathComponent("tool.exe")
        try Data([0x4d, 0x5a]).write(to: exe)
        var app = WindowsApplication(containerID: container.id, name: "Tool", executablePath: exe.path, workingDirectory: target.path)
        let appSaved = await model.saveApplication(app)
        XCTAssertTrue(appSaved)
        await model.toggleFavorite(.local(app))
        await model.setContentKind(.game, for: .local(app))
        let original = app
        app.name = "Renamed"
        let appUpdated = await model.saveApplication(app, replacing: original)
        XCTAssertTrue(appUpdated)
        let reloaded = try store.load()
        XCTAssertEqual(reloaded.applications, [app])
        XCTAssertEqual(reloaded.favorites, [app.catalogKey])
        XCTAssertEqual(reloaded.contentKinds, [app.catalogKey: .game])
        XCTAssertEqual(model.selectedCatalogID, .local(app.id))
    }

    @MainActor
    func testFailedWritesDoNotPublishIndexOrAdvanceWorkflow() async throws {
        let (store, container, target) = try fixture()
        let game = makeGame(in: container)
        var state = AppState()
        state.containers = [container]
        state.presets[game.id] = .init()
        state.previousPresets[game.id] = .init(renderer: .dxmt)
        try store.save(state)
        let original = try Data(contentsOf: store.stateURL)
        let model = await AppModel(store: store)
        try FileManager.default.createDirectory(at: store.backupURL, withIntermediateDirectories: false)
        model.navigate(.source(.steam), selecting: .steam(game.id))
        model.showCreate = true

        let exe = target.appendingPathComponent("tool.exe")
        try Data([0x4d, 0x5a]).write(to: exe)
        let app = WindowsApplication(containerID: container.id, name: "Tool", executablePath: exe.path, workingDirectory: target.path)
        withObservationTracking { _ = model.state } onChange: {
            XCTFail("A failed write published index state")
        }
        await model.toggleFavorite(.steam(game))
        await model.setContentKind(.application, for: .steam(game))
        await model.restorePreset(for: game)
        let appSaved = await model.saveApplication(app)
        XCTAssertFalse(appSaved)
        await model.createContainer(name: "New")
        let containerRemoved = await model.editIndex { $0.removeContainer(container.id) }
        XCTAssertFalse(containerRemoved)

        XCTAssertTrue(model.state.favorites.isEmpty)
        XCTAssertNil(model.state.contentKinds)
        XCTAssertNil(model.state.applications)
        XCTAssertEqual(model.state.presets, state.presets)
        XCTAssertEqual(model.state.previousPresets, state.previousPresets)
        XCTAssertEqual(model.state.containers, [container])
        XCTAssertEqual(model.selectedCatalogID, .steam(game.id))
        XCTAssertEqual(model.section, .source(.steam))
        XCTAssertTrue(model.showCreate)
        XCTAssertFalse(model.isWorking)
        XCTAssertNil(model.notice)
        XCTAssertTrue(model.errorMessage?.contains("无法保存 Harbor 配置") == true)
        XCTAssertEqual(try Data(contentsOf: store.stateURL), original)
    }

    @MainActor
    func testUnreadableIndexRejectsEditBeforeMutation() async throws {
        let (store, container, _) = try fixture()
        var state = AppState()
        state.schema = 2
        try store.save(state)
        let original = try Data(contentsOf: store.stateURL)
        let model = await AppModel(store: store)

        let edited = await model.editIndex { _ in XCTFail("Editing should be disabled after a load failure") }
        XCTAssertFalse(edited)
        let app = WindowsApplication(containerID: container.id, name: "Tool", executablePath: "/Tool.exe", workingDirectory: "/")
        await model.toggleFavorite(.local(app))
        model.save()
        await model.flushWrites()
        XCTAssertTrue(model.state.favorites.isEmpty)
        XCTAssertEqual(try Data(contentsOf: store.stateURL), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.backupURL.path))
    }

    @MainActor
    func testDriveMappingSurvivesFailedBindingWriteAndCanBeRetried() async throws {
        let (store, container, target) = try fixture()
        var state = AppState()
        state.containers = [container]
        try store.save(state)
        let model = await AppModel(store: store)
        try FileManager.default.createDirectory(at: store.backupURL, withIntermediateDirectories: false)
        let binding = DriveBinding(containerID: container.id, letter: "D", volumeUUID: "disk-id", volumeName: "Disk")
        let link = container.prefix + "/dosdevices/d:"

        let firstAttempt = await model.applyDriveBinding(binding, target: target)
        XCTAssertFalse(firstAttempt)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link), target.resolvingSymlinksInPath().path)
        XCTAssertTrue(model.state.bindings.isEmpty)
        XCTAssertTrue(try store.load().bindings.isEmpty)
        XCTAssertTrue(model.errorMessage?.contains("盘符已映射，自动恢复绑定未保存") == true)

        try FileManager.default.removeItem(at: store.backupURL)
        let retry = await model.applyDriveBinding(binding, target: target)
        XCTAssertTrue(retry)
        XCTAssertEqual(model.state.bindings, [binding])
        XCTAssertEqual(try store.load().bindings, [binding])
    }

    @MainActor
    func testConcurrentIndexEditsKeepLiveHistoryAndCoalescePendingSaves() async throws {
        let (store, _, _) = try fixture()
        try store.save(AppState())
        let model = await AppModel(store: store)
        let enteredWriter = expectation(description: "first write reached background executor")
        let resume = DispatchSemaphore(value: 0)
        let writes = OSAllocatedUnfairLock(initialState: 0)
        model.persistence = StatePersistence { snapshot, root in
            XCTAssertFalse(Thread.isMainThread)
            let first = writes.withLock { count in count += 1; return count == 1 }
            if first {
                enteredWriter.fulfill()
                guard resume.wait(timeout: .now() + 10) == .success else {
                    throw HarborError.unavailable("fixture writer timed out")
                }
            }
            try StateStore(root: root).save(snapshot)
        }
        let first = Task { await model.editIndex { _ = $0.favorites.insert("first") } }
        await fulfillment(of: [enteredWriter], timeout: 5)
        XCTAssertTrue(model.state.favorites.isEmpty)
        XCTAssertTrue(try store.load().favorites.isEmpty)

        let activity = ActivityRecord(title: "Fixture activity", detail: "New while writing", state: .succeeded)
        model.state.prependActivity(activity)
        for _ in 0..<10 { model.save() }
        let second = Task { await model.editIndex { _ = $0.favorites.insert("second") } }
        resume.signal()

        let firstSaved = await first.value
        let secondSaved = await second.value
        await model.flushWrites()
        XCTAssertTrue(firstSaved)
        XCTAssertTrue(secondSaved)
        XCTAssertEqual(writes.withLock { $0 }, 3)
        XCTAssertEqual(model.state.activity.map(\.id), [activity.id])
        let reloaded = try store.load()
        XCTAssertEqual(reloaded.activity.map(\.id), [activity.id])
        XCTAssertEqual(reloaded.favorites, ["first", "second"])
    }

    @MainActor
    func testFlushRetriesFailedHistoryWriteWithCurrentActivity() async throws {
        let (store, _, _) = try fixture()
        try store.save(AppState())
        let model = await AppModel(store: store)
        let writes = OSAllocatedUnfairLock(initialState: 0)
        model.persistence = StatePersistence { snapshot, root in
            let first = writes.withLock { count in count += 1; return count == 1 }
            if first { throw HarborError.unavailable("fixture write failure") }
            try StateStore(root: root).save(snapshot)
        }
        let activity = ActivityRecord(title: "Retry fixture", detail: "Finished", state: .succeeded)
        model.state.prependActivity(activity)

        model.save()
        await model.flushWrites()

        XCTAssertEqual(writes.withLock { $0 }, 2)
        XCTAssertEqual(try store.load().activity.map(\.id), [activity.id])
    }

    @MainActor
    func testConcurrentApplicationImportsRejectDuplicatesAndStaleEditsCannotRestoreDeletedRows() async throws {
        let (store, container, target) = try fixture()
        var state = AppState()
        state.containers = [container]
        try store.save(state)
        let model = await AppModel(store: store)
        let file = target.appendingPathComponent("same.exe")
        try Data([0x4d, 0x5a]).write(to: file)
        let first = WindowsApplication(containerID: container.id, name: "First", executablePath: file.path, workingDirectory: target.path)
        let second = WindowsApplication(containerID: container.id, name: "Second", executablePath: file.path, workingDirectory: target.path)

        async let one = model.saveApplication(first)
        async let two = model.saveApplication(second)
        let results = await [one, two]
        XCTAssertEqual(results.filter { $0 }.count, 1)
        let saved = try XCTUnwrap(model.applications.first)
        XCTAssertEqual(try store.load().applications, [saved])

        let deleted = await model.editIndex { $0.removeApplication(saved) }
        XCTAssertTrue(deleted)
        var stale = saved
        stale.name = "Stale editor"
        let resaved = await model.saveApplication(stale, replacing: saved)
        XCTAssertFalse(resaved)
        await model.toggleFavorite(.local(saved))
        XCTAssertTrue(model.applications.isEmpty)
        XCTAssertEqual(try store.load().applications, [])
        XCTAssertTrue(try store.load().favorites.isEmpty)
    }
}
