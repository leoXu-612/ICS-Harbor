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

    @MainActor
    func testUnbeatableDispatchSwitchesEngineAndColdSteamRestoresIt() async throws {
        let fixture = try makeFixture(unbeatable: true)
        let model = fixture.model
        let container = fixture.container
        let prefix = URL(fileURLWithPath: container.prefix)
        let marker = prefix.appendingPathComponent("keep-me")
        try Data("unchanged".utf8).write(to: marker)
        let original = try FileManager.default.attributesOfItem(atPath: container.layout.wineRoot)[.systemFileNumber] as? NSNumber
        model.launchGame(fixture.game)
        let id = try XCTUnwrap(model.pendingLaunch(in: container.id)?.id)
        let launch = try await settledLaunch(id, in: model)
        XCTAssertEqual(launch.outcome, .pending, launch.failure ?? "Expected a submitted launch")
        XCTAssertTrue(try String(contentsOf: requestURL(id, paths: model.paths), encoding: .utf8)
            .contains("-applaunch 2240620 -force-d3d11"))
        XCTAssertEqual(RuntimeInfo.read(container).engine, "wine sikarugir 11.0 (revision 0)")
        XCTAssertEqual(try readPlist(container)["D3DMETAL"] as? Int, 0)
        XCTAssertEqual(try fixture.store.load().presets[fixture.game.id]?.renderer, .d3dmetal)
        model.stopTracking(id)
        try AppModel.prepareSteamLaunch(container, game: nil, preset: GamePreset(), backupRoot: model.paths.backups, bindings: [])
        XCTAssertEqual(RuntimeInfo.read(container).engine, "wine sikarugir 11.0 (revision 1)")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: container.layout.wineRoot)[.systemFileNumber] as? NSNumber, original)
        XCTAssertEqual(try Data(contentsOf: marker), Data("unchanged".utf8))
        await model.finishSession()
    }

    @MainActor
    func testUnbeatableRejectsBusyForeignAndRedirectedEngineSlots() async throws {
        let fixture = try makeFixture(unbeatable: true)
        let engines = UnbeatableEngine(fixture.container)
        XCTAssertFalse(try engines.needsPreparation())
        XCTAssertThrowsError(try engines.select(compatibility: true) { throw HarborError.protected("Busy") })
        let marker = engines.standby.appendingPathComponent(".harbor-unbeatable")
        try UUID().uuidString.write(to: marker, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try engines.select(compatibility: true) { XCTFail("Foreign engine admitted") })
        try fixture.container.id.uuidString.write(to: marker, atomically: true, encoding: .utf8)
        let other = engines.standby.deletingLastPathComponent().appendingPathComponent("Other")
        try FileManager.default.moveItem(at: engines.standby, to: other)
        XCTAssertTrue(try engines.needsPreparation())
        try FileManager.default.createSymbolicLink(at: engines.standby, withDestinationURL: other)
        XCTAssertThrowsError(try engines.select(compatibility: true) { XCTFail("Redirected engine admitted") })
        XCTAssertEqual(RuntimeInfo.read(fixture.container).engine, "wine sikarugir 11.0 (revision 1)")
        await fixture.model.finishSession()
    }

    @MainActor
    func testUnbeatableRecoversAfterRestartAndRollsBackOnPlistFailure() async throws {
        let fixture = try makeFixture(unbeatable: true)
        let container = fixture.container
        let engines = UnbeatableEngine(container)
        XCTAssertTrue(try engines.select(compatibility: true) {})
        XCTAssertFalse(try UnbeatableEngine(container).needsPreparation())
        XCTAssertFalse(try UnbeatableEngine(container).select(compatibility: true) { XCTFail("Already active") })
        XCTAssertThrowsError(try UnbeatableEngine(container).select(compatibility: false) { throw HarborError.protected("Busy") })
        XCTAssertEqual(RuntimeInfo.read(container).engine, "wine sikarugir 11.0 (revision 0)")
        XCTAssertTrue(try UnbeatableEngine(container).select(compatibility: false) {})

        let corrupt = Data("invalid plist".utf8)
        try corrupt.write(to: container.layout.infoPlist)
        let preset = fixture.model.preset(fixture.game.id)
        XCTAssertThrowsError(try RuntimeMaintenance.applyGraphics(preset, container: container, backupRoot: fixture.model.paths.backups))
        XCTAssertEqual(RuntimeInfo.read(container).engine, "wine sikarugir 11.0 (revision 1)")
        XCTAssertEqual(try Data(contentsOf: container.layout.infoPlist), corrupt)
        await fixture.model.finishSession()
    }

    @MainActor
    func testUnbeatableMissingDXMTFailsBeforeSwappingOrDispatching() async throws {
        let fixture = try makeFixture(unbeatable: true)
        let library = rendererDirectory(fixture.container, "x86_64-windows").appendingPathComponent("d3d11.dll")
        try FileManager.default.removeItem(at: library)
        let model = fixture.model
        model.launchGame(fixture.game)
        let id = try XCTUnwrap(model.pendingLaunch(in: fixture.container.id)?.id)
        let launch = try await settledLaunch(id, in: model)
        XCTAssertEqual(launch.outcome, .failed)
        XCTAssertTrue(launch.failure?.contains("DXMT") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: requestURL(id, paths: model.paths).path))
        XCTAssertEqual(RuntimeInfo.read(fixture.container).engine, "wine sikarugir 11.0 (revision 1)")
        await model.finishSession()
    }

    @MainActor
    func testUnbeatableOptOutRestoresSavedBackendAndNormalSteamArguments() async throws {
        let fixture = try makeFixture(unbeatable: true)
        let model = fixture.model
        let container = fixture.container
        try UnbeatableEngine(container).select(compatibility: true) {}
        var preset = model.preset(fixture.game.id)
        preset.unbeatableCompatibility = false
        let saved = await model.savePreset(preset, for: fixture.game)
        XCTAssertTrue(saved)
        XCTAssertEqual(try fixture.store.load().presets[fixture.game.id]?.unbeatableCompatibility, false)
        model.launchGame(fixture.game)
        let id = try XCTUnwrap(model.pendingLaunch(in: container.id)?.id)
        let launch = try await settledLaunch(id, in: model)
        XCTAssertEqual(launch.outcome, .pending, launch.failure ?? "Expected a submitted launch")
        let request = try String(contentsOf: requestURL(id, paths: model.paths), encoding: .utf8)
        XCTAssertTrue(request.contains("-applaunch 2240620"))
        XCTAssertFalse(request.contains("-force-d3d11"))
        XCTAssertEqual(RuntimeInfo.read(container).engine, "wine sikarugir 11.0 (revision 1)")
        XCTAssertEqual(try readPlist(container)["D3DMETAL"] as? Int, 1)
        model.stopTracking(id)
        await model.finishSession()
    }

    @MainActor
    func testEnginePreparationReleasesItsChildBeforeSteamUsesTheSameLaunch() async throws {
        let registry = TaskRegistry()
        let id = UUID()
        let owner = try XCTUnwrap(registry.acquire(in: UUID(), id: id, title: "Game"))
        let engine = try XCTUnwrap(registry.reserveSpawn(activityID: id, title: "WS11", requestName: nil, locksScope: true, for: owner))
        XCTAssertTrue(engine.commit())
        XCTAssertFalse(registry.canSpawn(for: owner, activityID: id))
        engine.publishSubmission()
        XCTAssertTrue(registry.finishSpawn(engine, activityID: id, owner: owner))
        XCTAssertTrue(registry.canSpawn(for: owner, activityID: id))
        let steam = try XCTUnwrap(registry.reserveSpawn(activityID: id, title: "Steam", requestName: "game.vbs", locksScope: false, for: owner))
        XCTAssertFalse(registry.finishSpawn(engine, activityID: id, owner: owner))
        XCTAssertTrue(registry.protectedRequestNames.contains("game.vbs"))
        XCTAssertTrue(registry.finishSpawn(steam, activityID: id, owner: owner))
        registry.release(owner)
    }

    private struct Fixture {
        let model: AppModel
        let store: StateStore
        let container: ContainerRecord
        let game: GameRecord
        let baseline: [String: Any]
    }

    @MainActor
    private func makeFixture(unbeatable: Bool = false) throws -> Fixture {
        let fm = FileManager.default
        // The shader-cache opener rejects symlinks, including macOS's /var alias.
        let physical = try XCTUnwrap(realpath(fm.temporaryDirectory.path, nil))
        defer { free(physical) }
        let temporary = URL(fileURLWithPath: String(cString: physical))
        let root = temporary.appendingPathComponent("Harbor Translation " + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let store = StateStore(root: root.appendingPathComponent("Data"))
        let container = ContainerRecord(name: "Translation fixture", wrapperPath: root.appendingPathComponent("Fixture.app").path,
                                        origin: unbeatable ? .managed : .linked)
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
        let appID = unbeatable ? "2240620" : "42"
        let manifest = #" "AppState" { "appid" "\#(appID)" "name" "Fixture Game" "installdir" "Fixture Game" "StateFlags" "4" } "#
        try manifest.write(to: steamapps.appendingPathComponent("appmanifest_\(appID).acf"), atomically: true, encoding: .utf8)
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
        if unbeatable {
            try container.id.uuidString.write(toFile: container.layout.managedMarker, atomically: true, encoding: .utf8)
            try original.write(to: container.layout.managedBaseline)
            let support = URL(fileURLWithPath: container.layout.wineRoot).deletingLastPathComponent()
            for (name, revision) in [("wine", 1), ("harbor-wine-alternate", 0)] {
                let engine = support.appendingPathComponent(name)
                try fm.createDirectory(at: engine.appendingPathComponent("bin"), withIntermediateDirectories: true)
                for tool in ["wine", "wineserver"] {
                    try Data("fixture".utf8).write(to: engine.appendingPathComponent("bin/" + tool))
                    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: engine.appendingPathComponent("bin/" + tool).path)
                }
                try "wine sikarugir 11.0 (revision \(revision))".write(to: engine.appendingPathComponent("version"), atomically: true, encoding: .utf8)
                if revision == 0 {
                    try container.id.uuidString.write(to: engine.appendingPathComponent(".harbor-unbeatable"), atomically: true, encoding: .utf8)
                    try Data().write(to: engine.appendingPathComponent("no_d3dmetal"))
                }
            }
            preset = try JSONDecoder().decode(GamePreset.self, from: Data(#"{"renderer":"d3dmetal","unbeatableCompatibility":true}"#.utf8))
        }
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
