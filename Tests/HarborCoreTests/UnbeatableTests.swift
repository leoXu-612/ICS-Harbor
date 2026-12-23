import XCTest
@testable import HarborCore

final class UnbeatableTests: XCTestCase {
    private func preset(_ source: String) throws -> GamePreset {
        try JSONDecoder().decode(GamePreset.self, from: Data(source.utf8))
    }

    func testCompatibilityPreservesTheOldRendererButDispatchesDXMT() throws {
        let legacy = try preset(#"{"renderer":"d3dmetal","sync":"msync"}"#)
        let enabled = try preset(#"{"renderer":"d3dmetal","sync":"msync","unbeatableCompatibility":true}"#)
        let decoded = try JSONDecoder().decode(GamePreset.self, from: JSONEncoder().encode(enabled))
        XCTAssertEqual(decoded.renderer, .d3dmetal)
        XCTAssertTrue(decoded.runtimeParametersDiffer(from: legacy))
        XCTAssertTrue(decoded.summary.contains("WS11"))
        XCTAssertEqual(RuntimeControl.effectiveRenderer(decoded, baseline: [:]), "DXMT")
        let applied = LaunchPolicy.applying(decoded, to: ["D3DMETAL": 1, "DXVK": 1])
        XCTAssertEqual(applied["D3DMETAL"] as? Int, 0)
        XCTAssertEqual(applied["DXVK"] as? Int, 0)
        XCTAssertEqual(applied["WINEMSYNC"] as? Int, 1)
        XCTAssertEqual(LaunchPolicy.applying(legacy, to: [:])["D3DMETAL"] as? Int, 1)
        XCTAssertFalse(try preset(#"{"unbeatableCompatibility":false}"#).modifiesRuntime)
    }

    func testCompatibilityOnlyAdmitsTheManagedSteamGameWhileIdle() throws {
        var container = ContainerRecord(name: "Fixture", wrapperPath: "/Fixture.app", origin: .managed)
        var game = GameRecord(containerID: container.id, appID: "2240620", name: "Localized title",
                              libraryID: "lib", libraryWindowsPath: "C:\\Steam", installDirectory: "/Game",
                              sizeOnDisk: 0, buildID: "27282936", availability: .ready, coverPath: nil, heroPath: nil)
        let enabled = try preset(#"{"unbeatableCompatibility":true}"#)
        XCTAssertTrue(enabled.modifiesRuntime)
        XCTAssertNoThrow(try LaunchPolicy.validate(game: game, container: container, preset: enabled, busy: false))
        XCTAssertThrowsError(try LaunchPolicy.validate(game: game, container: container, preset: enabled, busy: true))
        game.appID = "730"
        game.name = "UNBEATABLE"
        XCTAssertThrowsError(try LaunchPolicy.validate(game: game, container: container, preset: enabled, busy: false))
        game.appID = "2240620"
        container.origin = .linked
        XCTAssertThrowsError(try LaunchPolicy.validate(game: game, container: container, preset: enabled,
                                                       busy: false, linkedAuthorized: true))
    }
}
