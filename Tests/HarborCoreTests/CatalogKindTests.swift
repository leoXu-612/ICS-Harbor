import XCTest
@testable import HarborCore

final class CatalogKindTests: XCTestCase {
    private func game(in containerID: UUID) -> GameRecord {
        GameRecord(containerID: containerID, appID: "123", name: "Game", libraryID: "fixture",
                   libraryWindowsPath: "C:", installDirectory: nil, sizeOnDisk: 0, buildID: nil,
                   availability: .ready, coverPath: nil, heroPath: nil)
    }

    func testLocalIdentityUsesUUIDAcrossRecordEdits() {
        var app = WindowsApplication(containerID: UUID(), name: "Editor", executablePath: "/fixture/Editor.exe", workingDirectory: "/fixture")
        let before = CatalogRecord.local(app)
        XCTAssertEqual(before.id, .local(app.id))
        XCTAssertEqual(before.id.catalogKey, "local:" + app.id.uuidString)
        XCTAssertEqual(before.id.catalogKey, app.catalogKey)

        app.name = "Renamed"
        app.executablePath = "/other/Editor.exe"
        app.containerID = UUID()
        let after = CatalogRecord.local(app)
        XCTAssertEqual(after.id, before.id)
        XCTAssertEqual(after.id.catalogKey, before.id.catalogKey)
        XCTAssertEqual(after.name, app.name)
        XCTAssertEqual(after.containerID, app.containerID)
    }

    func testSteamIdentityIncludesContainerForTheSameAppID() {
        let first = game(in: UUID())
        let second = game(in: UUID())
        let records = [first, second].map(CatalogRecord.steam)
        XCTAssertEqual(first.appID, second.appID)
        XCTAssertEqual(Set(records.map(\.id)).count, 2)
        XCTAssertEqual(records.map(\.id.catalogKey), [first.id, second.id])
        XCTAssertEqual(records[0].id, .steam(first.containerID.uuidString + ":123"))
        XCTAssertEqual(records.map(\.containerID), [first.containerID, second.containerID])
        XCTAssertEqual(records[0].name, first.name)
    }

    func testLegacyIndexAcceptsCrossSourceClassificationsWithoutChangingLaunchData() throws {
        let oldIndex = #"{"schema":1,"containers":[],"presets":{},"previousPresets":{},"favorites":[],"bindings":[],"activity":[]}"#
        var state = try JSONDecoder().decode(AppState.self, from: Data(oldIndex.utf8))
        let app = WindowsApplication(containerID: UUID(), name: "Editor", executablePath: "/fixture/Editor.exe", workingDirectory: "/fixture")
        let steam = CatalogRecord.steam(game(in: app.containerID))
        let local = CatalogRecord.local(app)
        let steamKey = steam.id.catalogKey
        let localKey = local.id.catalogKey
        state.applications = [app]
        XCTAssertEqual(state.kind(for: steamKey, default: steam.defaultKind), .game)
        XCTAssertEqual(state.kind(for: localKey, default: local.defaultKind), .application)
        state.classify(steamKey, as: .application, default: steam.defaultKind)
        state.classify(localKey, as: .game, default: local.defaultKind)
        let saved = try JSONDecoder().decode(AppState.self, from: JSONEncoder().encode(state))
        XCTAssertEqual(saved.applications, [app])
        XCTAssertEqual(saved.kind(for: steamKey, default: steam.defaultKind), .application)
        let reloadedApp = CatalogRecord.local(try XCTUnwrap(saved.applications?.first))
        XCTAssertEqual(reloadedApp.id, local.id)
        XCTAssertEqual(saved.kind(for: reloadedApp.id.catalogKey, default: reloadedApp.defaultKind), .game)
        state.classify(steamKey, as: .game, default: steam.defaultKind)
        state.classify(localKey, as: .application, default: local.defaultKind)
        XCTAssertNil(state.contentKinds)
    }
}
