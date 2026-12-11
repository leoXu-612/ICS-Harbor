import Darwin
import Foundation
import XCTest
@testable import Harbor
@testable import HarborCore

final class TranslationDispatchTests: XCTestCase {
    @MainActor
    func testGameDispatchPersistsTranslationEnvironmentAndColdSteamRestoresLinkedBaseline() async throws {
        let fixture = try makeFixture()
        let model = fixture.model
        model.launchGame(fixture.game)
        let gameID = try XCTUnwrap(model.pendingLaunch(in: fixture.container.id)?.id)
        let gameLaunch = try await settledLaunch(gameID, in: model)
        XCTAssertEqual(gameLaunch.outcome, .pending, gameLaunch.failure ?? "Expected a submitted launch")
        let launchHistory = try fixture.store.load().lastLaunchedAt?[fixture.game.id]
        XCTAssertNotNil(launchHistory)

        let cache = fixture.store.root.appendingPathComponent("Cache/DXMTShaders/" + fixture.container.id.uuidString)
        let expected = [
            "DXMT_CONFIG": "d3d11.preferredMaxFrameRate=60;d3d11.metalSpatialUpscaleFactor=1.5",
            "DXMT_METALFX_SPATIAL_SWAPCHAIN": "1",
            "DXMT_SHADER_CACHE": "1",
            "DXMT_SHADER_CACHE_PATH": cache.path,
            "DXMT_LOG_LEVEL": "none"
        ]
        try assertDispatch(gameID, expected: expected, paths: model.paths)
        let gameRequest = try String(contentsOf: requestURL(gameID, paths: model.paths), encoding: .utf8)
        XCTAssertTrue(gameRequest.contains("-applaunch " + fixture.game.appID))

        let plist = try readPlist(fixture.container)
        XCTAssertEqual(plist["HarborSessionEnvironment"] as? [String: String], expected)
        XCTAssertEqual(plist["WINEDEBUG"] as? String, "-all")
        let attributes = try FileManager.default.attributesOfItem(atPath: cache.path)
        XCTAssertEqual(attributes[.type] as? FileAttributeType, .typeDirectory)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)

        // The task registry releases the fake child only after its exit is consumed.
        model.stopTracking(gameID)
        XCTAssertEqual(model.launchProgress[gameID]?.outcome, .stopped)
        XCTAssertTrue(model.canOpenSteam(fixture.container))
        model.openSteam(fixture.container)
        let deadline = ContinuousClock.now + .seconds(10)
        var steamLaunch = model.launchProgress.values.first { $0.appID == nil }
        while steamLaunch == nil, model.errorMessage == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
            steamLaunch = model.launchProgress.values.first { $0.appID == nil }
        }
        let steamID = try XCTUnwrap(steamLaunch?.id, model.errorMessage ?? "Cold Steam request did not start")
        let coldLaunch = try await settledLaunch(steamID, in: model)
        XCTAssertEqual(coldLaunch.outcome, .pending, coldLaunch.failure ?? "Expected a submitted Steam request")
        try assertDispatch(steamID, expected: ProcessInfo.processInfo.environment, paths: model.paths)
        let steamRequest = try String(contentsOf: requestURL(steamID, paths: model.paths), encoding: .utf8)
        XCTAssertTrue(steamRequest.contains(WrapperLayout.windowsSteamExecutable))
        XCTAssertFalse(steamRequest.contains("-applaunch"))

        let restored = try readPlist(fixture.container)
        XCTAssertNil(restored["HarborSessionEnvironment"])
        XCTAssertEqual(restored["WINEDEBUG"] as? String, "fixture-channels")
        XCTAssertEqual(NSDictionary(dictionary: restored), NSDictionary(dictionary: fixture.baseline))
        XCTAssertEqual(try fixture.store.load().lastLaunchedAt?[fixture.game.id], launchHistory)
        model.stopTracking(steamID)
        await model.finishSession()
    }

    @MainActor
    func testGameDispatchRejectsMissingNativeCacheBridgeWithoutChangingLinkedPlist() async throws {
        let fixture = try makeFixture()
        let native = rendererDirectory(fixture.container, "x86_64-unix").appendingPathComponent("winemetal.so")
        try FileManager.default.removeItem(at: native)
        let original = try Data(contentsOf: fixture.container.layout.infoPlist)
        let model = fixture.model

        model.launchGame(fixture.game)
        let id = try XCTUnwrap(model.pendingLaunch(in: fixture.container.id)?.id)
        let launch = try await settledLaunch(id, in: model)

        XCTAssertEqual(launch.outcome, .failed)
        XCTAssertTrue(launch.failure?.contains("DXMT 文件未包含所选参数") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: requestURL(id, paths: model.paths).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: logURL(id, paths: model.paths).path))
        XCTAssertEqual(try Data(contentsOf: fixture.container.layout.infoPlist), original)
        XCTAssertNil(try fixture.store.load().lastLaunchedAt?[fixture.game.id])
        await model.finishSession()
    }

    private struct Fixture {
        let model: AppModel
        let store: StateStore
        let container: ContainerRecord
        let game: GameRecord
        let baseline: [String: Any]
    }

    @MainActor
    private func makeFixture() throws -> Fixture {
        let fm = FileManager.default
        // The shader-cache opener rejects symlinks, including macOS's /var alias.
        let physical = try XCTUnwrap(realpath(fm.temporaryDirectory.path, nil))
        defer { free(physical) }
        let temporary = URL(fileURLWithPath: String(cString: physical))
        let root = temporary.appendingPathComponent("Harbor Translation " + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try fm.removeItem(at: root) }
        let store = StateStore(root: root.appendingPathComponent("Data"))
        let container = ContainerRecord(name: "Translation fixture", wrapperPath: root.appendingPathComponent("Fixture.app").path,
                                        origin: .linked)
        let launcher = URL(fileURLWithPath: container.launcher)
        let devices = URL(fileURLWithPath: container.layout.dosDevices)
        let drive = URL(fileURLWithPath: container.layout.driveC)
        let steamapps = URL(fileURLWithPath: container.steamRoot).appendingPathComponent("steamapps")
        let install = steamapps.appendingPathComponent("common/Fixture Game")
        for folder in [launcher.deletingLastPathComponent(), devices, install] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try fm.createSymbolicLink(at: devices.appendingPathComponent("c:"), withDestinationURL: drive)
        try Data().write(to: URL(fileURLWithPath: container.prefix).appendingPathComponent("system.reg"))
        try Data().write(to: URL(fileURLWithPath: container.steamExecutable))
        try Self.launcherScript.write(to: launcher, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)

        let folders = #" "libraryfolders" { "0" { "path" "C:\\Program Files (x86)\\Steam" } } "#
        try folders.write(to: steamapps.appendingPathComponent("libraryfolders.vdf"), atomically: true, encoding: .utf8)
        let manifest = #" "AppState" { "appid" "42" "name" "Fixture Game" "installdir" "Fixture Game" "StateFlags" "4" } "#
        try manifest.write(to: steamapps.appendingPathComponent("appmanifest_42.acf"), atomically: true, encoding: .utf8)
        let game = try XCTUnwrap(SteamScanner.scan(container).games.first)
        XCTAssertEqual(game.availability, .ready)

        let baseline: [String: Any] = [
            "D3DMETAL": 0, "DXVK": 0, "WINEESYNC": 1, "WINEMSYNC": 0, "METAL_HUD": 1,
            "WINEDEBUG": "fixture-channels", "UnrelatedFixtureSetting": "retain"
        ]
        let original = try PropertyListSerialization.data(fromPropertyList: baseline, format: .xml, options: 0)
        try original.write(to: container.layout.infoPlist)
        try writeRenderer(in: container)

        var preset = GamePreset(renderer: .dxmt, sync: .msync)
        preset.frameLimit = .fps60
        preset.metalFXScale = .scale150
        preset.dxmtShaderCache = .enabled
        preset.dxmtLogLevel = .none
        preset.logging = .silent
        var state = AppState()
        state.containers = [container]
        state.presets[game.id] = preset
        try store.save(state)
        let model = AppModel(store: store, initialState: state)
        model.games = [game]
        try RuntimeControl.authorizeLinked(container, root: model.paths.backups, busy: false)
        return Fixture(model: model, store: store, container: container, game: game, baseline: baseline)
    }

    private static let launcherScript = #"""
        #!/bin/sh
        [ "$#" -eq 2 ] && [ "$1" = WSS-installer ] && [ -r "$2" ] || exit 64
        printf '%s\n' \
            "DXMT_CONFIG=${DXMT_CONFIG-}" \
            "DXMT_METALFX_SPATIAL_SWAPCHAIN=${DXMT_METALFX_SPATIAL_SWAPCHAIN-}" \
            "DXMT_SHADER_CACHE=${DXMT_SHADER_CACHE-}" \
            "DXMT_SHADER_CACHE_PATH=${DXMT_SHADER_CACHE_PATH-}" \
            "DXMT_LOG_LEVEL=${DXMT_LOG_LEVEL-}"
        """#

    private func requestURL(_ id: UUID, paths: AppPaths) -> URL {
        paths.requests.appendingPathComponent(id.uuidString + ".vbs")
    }

    private func logURL(_ id: UUID, paths: AppPaths) -> URL {
        paths.dataRoot.appendingPathComponent("Logs/" + id.uuidString + ".log")
    }

    private func assertDispatch(_ id: UUID, expected: [String: String], paths: AppPaths) throws {
        let keys = ["DXMT_CONFIG", "DXMT_METALFX_SPATIAL_SWAPCHAIN", "DXMT_SHADER_CACHE", "DXMT_SHADER_CACHE_PATH", "DXMT_LOG_LEVEL"]
        let lines = keys.map { "\($0)=\(expected[$0] ?? "")" }
        XCTAssertEqual(try String(contentsOf: logURL(id, paths: paths), encoding: .utf8), lines.joined(separator: "\n") + "\n")
    }

    @MainActor
    private func settledLaunch(_ id: UUID, in model: AppModel) async throws -> LaunchProgress {
        let deadline = ContinuousClock.now + .seconds(10)
        while model.taskRegistry.protectedActivityIDs.contains(id), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(model.taskRegistry.protectedActivityIDs.contains(id), "Launch worker or child did not finish")
        await model.polling.directoryRefresh?.value
        await model.flushWrites()
        return try XCTUnwrap(model.launchProgress[id])
    }

    private func readPlist(_ container: ContainerRecord) throws -> [String: Any] {
        let data = try Data(contentsOf: container.layout.infoPlist)
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    private func rendererDirectory(_ container: ContainerRecord, _ architecture: String) -> URL {
        URL(fileURLWithPath: container.layout.contents + "/Frameworks/renderer/dxmt/wine/" + architecture)
    }

    private func writeRenderer(in container: ContainerRecord) throws {
        let cacheCalls = ["CacheReader_alloc_init", "CacheReader_get", "CacheWriter_alloc_init", "CacheWriter_set"]
        let architectures: [(String, [UInt8])] = [("x86_64-windows", [0x64, 0x86]), ("i386-windows", [0x4c, 0x01])]
        for (architecture, machine) in architectures {
            let folder = rendererDirectory(container, architecture)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // PE signature and machine field followed by the NUL-terminated capability strings.
            var pe = Data(repeating: 0, count: 0x40)
            pe[0] = 0x4d
            pe[1] = 0x5a
            pe[0x3c] = 0x40
            pe.append(contentsOf: [0x50, 0x45, 0, 0] + machine)
            try writeSymbols([
                "d3d11.preferredMaxFrameRate", "DXMT_METALFX_SPATIAL_SWAPCHAIN", "d3d11.metalSpatialUpscaleFactor",
                "DXMT_SHADER_CACHE", "DXMT_SHADER_CACHE_PATH", "DXMT_LOG_LEVEL"
            ], header: pe, to: folder.appendingPathComponent("d3d11.dll"))
            try writeSymbols(["DXMT_LOG_LEVEL"], header: pe, to: folder.appendingPathComponent("dxgi.dll"))
            try writeSymbols(cacheCalls, header: pe, to: folder.appendingPathComponent("winemetal.dll"))
        }
        let native = rendererDirectory(container, "x86_64-unix")
        try FileManager.default.createDirectory(at: native, withIntermediateDirectories: true)
        let machO = Data([0xcf, 0xfa, 0xed, 0xfe, 0x07, 0, 0, 0x01])
        try writeSymbols(cacheCalls + ["__wine_unix_call_funcs", "__wine_unix_call_wow64_funcs"],
                         header: machO, to: native.appendingPathComponent("winemetal.so"))
    }

    private func writeSymbols(_ symbols: [String], header: Data, to file: URL) throws {
        let strings = Data((symbols.joined(separator: "\0") + "\0").utf8)
        try (header + strings).write(to: file)
    }
}
