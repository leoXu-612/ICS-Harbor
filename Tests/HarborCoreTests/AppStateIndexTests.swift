import XCTest
@testable import HarborCore

final class AppStateIndexTests: XCTestCase {
    func testContainerRemovalPreservesLegacyOmittedFields() throws {
        let json = #"{"schema":1,"containers":[],"presets":{},"previousPresets":{},"favorites":[],"bindings":[],"activity":[]}"#
        var state = try JSONDecoder().decode(AppState.self, from: Data(json.utf8))
        let container = ContainerRecord(name: "Legacy", wrapperPath: "/Legacy.app")
        state.containers = [container]
        state.removeContainer(container.id)

        let encoded = try JSONEncoder().encode(state)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(fields["applications"])
        XCTAssertNil(fields["contentKinds"])
        XCTAssertNil(fields["lastLaunchedAt"])
        XCTAssertNil(state.lastLaunchedAt)
        XCTAssertTrue(state.containers.isEmpty)
        XCTAssertEqual(state.schema, 1)
    }

    func testRecentLaunchesRoundTripWithContainerAndLocalKeys() throws {
        let first = UUID(), second = UUID(), local = UUID()
        let steamA = LaunchProgress(containerID: first, appID: "123", title: "Game")
        let steamB = LaunchProgress(containerID: second, appID: "123", title: "Game")
        var app = LaunchProgress(containerID: first, appID: nil, title: "Tool")
        app.applicationID = local
        XCTAssertNil(LaunchProgress(containerID: first, appID: nil, title: "Steam").catalogID)
        let dates = [
            try XCTUnwrap(steamA.catalogID?.catalogKey): Date(timeIntervalSince1970: 1),
            try XCTUnwrap(steamB.catalogID?.catalogKey): Date(timeIntervalSince1970: 2),
            try XCTUnwrap(app.catalogID?.catalogKey): Date(timeIntervalSince1970: 3)
        ]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = StateStore(root: root)
        var state = AppState()
        state.lastLaunchedAt = dates
        try store.save(state)
        let loaded = try store.load()
        XCTAssertEqual(loaded.schema, 1)
        XCTAssertEqual(loaded.lastLaunchedAt, [
            first.uuidString + ":123": Date(timeIntervalSince1970: 1),
            second.uuidString + ":123": Date(timeIntervalSince1970: 2),
            "local:" + local.uuidString: Date(timeIntervalSince1970: 3)
        ])
    }

    func testRemovalKeepsOtherContainerAndLaunchHistory() throws {
        let first = ContainerRecord(name: "First", wrapperPath: "/First.app")
        let second = ContainerRecord(name: "Second", wrapperPath: "/Second.app")
        let firstGame = first.id.uuidString + ":123"
        let secondGame = second.id.uuidString + ":123"
        let firstApp = WindowsApplication(containerID: first.id, name: "Tool", executablePath: "/Tool.exe", workingDirectory: "/")
        let secondApp = WindowsApplication(containerID: second.id, name: "Tool", executablePath: "/Tool.exe", workingDirectory: "/")
        let firstBinding = DriveBinding(containerID: first.id, letter: "D", volumeUUID: "disk", volumeName: "Disk")
        let secondBinding = DriveBinding(containerID: second.id, letter: "D", volumeUUID: "disk", volumeName: "Disk")
        var history = ActivityRecord(title: firstApp.name, state: .succeeded)
        var launch = LaunchProgress(id: history.id, containerID: first.id, appID: nil, title: firstApp.name)
        launch.applicationID = firstApp.id
        history.launch = launch

        var state = AppState()
        state.containers = [first, second]
        state.applications = [firstApp, secondApp]
        state.presets = [firstGame: .init(renderer: .dxmt), secondGame: .init(renderer: .dxvk)]
        state.previousPresets = [firstGame: .init(renderer: .dxvk), secondGame: .init()]
        state.favorites = [firstGame, secondGame, firstApp.catalogKey, secondApp.catalogKey]
        state.contentKinds = [firstGame: .application, secondGame: .application, firstApp.catalogKey: .game, secondApp.catalogKey: .game]
        state.bindings = [firstBinding, secondBinding]
        state.activity = [history]
        state.lastLaunchedAt = Dictionary(uniqueKeysWithValues: state.favorites.map { ($0, Date(timeIntervalSince1970: 1)) })

        state.removeContainer(first.id)
        XCTAssertEqual(state.containers, [second])
        XCTAssertEqual(state.applications, [secondApp])
        XCTAssertEqual(state.presets, [secondGame: .init(renderer: .dxvk)])
        XCTAssertEqual(state.previousPresets, [secondGame: .init()])
        XCTAssertEqual(state.favorites, [secondGame, secondApp.catalogKey])
        XCTAssertEqual(Set(state.lastLaunchedAt!.keys), state.favorites)
        XCTAssertEqual(state.contentKinds, [secondGame: .application, secondApp.catalogKey: .game])
        XCTAssertEqual(state.bindings, [secondBinding])

        state.removeApplication(secondApp)
        XCTAssertEqual(state.applications, [])
        XCTAssertEqual(state.favorites, [secondGame])
        XCTAssertEqual(Set(state.lastLaunchedAt!.keys), state.favorites)
        XCTAssertEqual(state.contentKinds, [secondGame: .application])
        XCTAssertEqual(state.bindings, [secondBinding])

        state.removeContainer(second.id)
        let reloaded = try JSONDecoder().decode(AppState.self, from: JSONEncoder().encode(state))
        XCTAssertEqual(reloaded.applications, [])
        XCTAssertEqual(reloaded.contentKinds, [:])
        XCTAssertEqual(reloaded.activity.map(\.id), [history.id])
        XCTAssertEqual(reloaded.activity.first?.launch?.containerID, first.id)
        XCTAssertEqual(reloaded.activity.first?.launch?.applicationID, firstApp.id)
    }
}
