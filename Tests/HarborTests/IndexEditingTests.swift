import Observation
import XCTest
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
        let model = AppModel(store: store)
        let game = makeGame(in: container)
        var edited = GamePreset()
        edited.showProgress = false
        let preset = edited

        withObservationTracking { _ = model.state } onChange: {
            XCTAssertEqual(try? store.load().presets[game.id], preset)
        }
        XCTAssertTrue(model.savePreset(preset, for: game))
        XCTAssertEqual(model.state.presets[game.id], preset)
        XCTAssertEqual(model.state.previousPresets[game.id], GamePreset())
        model.restorePreset(for: game)
        XCTAssertEqual(try store.load().presets[game.id], GamePreset())
        XCTAssertEqual(try store.load().previousPresets[game.id], preset)

        let exe = target.appendingPathComponent("tool.exe")
        try Data([0x4d, 0x5a]).write(to: exe)
        var app = WindowsApplication(containerID: container.id, name: "Tool", executablePath: exe.path, workingDirectory: target.path)
        XCTAssertTrue(model.saveApplication(app))
        model.toggleFavorite(.local(app))
        model.setContentKind(.game, for: .local(app))
        app.name = "Renamed"
        XCTAssertTrue(model.saveApplication(app))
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
        let model = AppModel(store: store)
        try FileManager.default.createDirectory(at: store.backupURL, withIntermediateDirectories: false)
        model.navigate(.source(.steam), selecting: .steam(game.id))
        model.showCreate = true

        let exe = target.appendingPathComponent("tool.exe")
        try Data([0x4d, 0x5a]).write(to: exe)
        let app = WindowsApplication(containerID: container.id, name: "Tool", executablePath: exe.path, workingDirectory: target.path)
        withObservationTracking { _ = model.state } onChange: {
            XCTFail("A failed write published index state")
        }
        model.toggleFavorite(.steam(game))
        model.setContentKind(.application, for: .steam(game))
        model.restorePreset(for: game)
        XCTAssertFalse(model.saveApplication(app))
        model.createContainer(name: "New")
        XCTAssertFalse(model.editIndex { $0.removeContainer(container.id) })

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
        let model = AppModel(store: store)

        XCTAssertFalse(model.editIndex { _ in XCTFail("Editing should be disabled after a load failure") })
        let app = WindowsApplication(containerID: container.id, name: "Tool", executablePath: "/Tool.exe", workingDirectory: "/")
        model.toggleFavorite(.local(app))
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
        let model = AppModel(store: store)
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
}
