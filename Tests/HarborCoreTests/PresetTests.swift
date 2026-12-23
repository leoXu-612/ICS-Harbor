import XCTest
@testable import HarborCore

final class PresetTests: XCTestCase {
    func testD3DMetalPresetEnablesDX12AndRestoresOriginalRenderer() throws {
        let renderer = try XCTUnwrap(Renderer(rawValue: "d3dmetal"))
        let preset = GamePreset(renderer: renderer)
        XCTAssertEqual(try JSONDecoder().decode(GamePreset.self, from: JSONEncoder().encode(preset)), preset)
        let (container, backups, original) = try fixture()
        try RuntimeControl.authorizeLinked(container, root: backups, busy: false)
        try LaunchPolicy.apply(preset, container: container, backupRoot: backups, busy: false)
        XCTAssertEqual(try current(container)["D3DMETAL"] as? Int, 1)
        XCTAssertEqual(try current(container)["DXVK"] as? Int, 0)
        XCTAssertEqual(RuntimeControl.effectiveRenderer(preset, baseline: [:]), "D3DMetal")
        XCTAssertThrowsError(try LaunchPolicy.apply(.init(), container: container, backupRoot: backups, busy: true))
        try LaunchPolicy.apply(.init(), container: container, backupRoot: backups, busy: false)
        let baseline = try PropertyListSerialization.propertyList(from: original, format: nil) as! [String: Any]
        XCTAssertEqual(NSDictionary(dictionary: try current(container)), NSDictionary(dictionary: baseline))
    }

    func testD3DMetalRejectsDXMTOnlyOptions() throws {
        let renderer = try XCTUnwrap(Renderer(rawValue: "d3dmetal"))
        let (container, backups, original) = try fixture(dxmt: true)
        try RuntimeControl.authorizeLinked(container, root: backups, busy: false)
        var preset = GamePreset(renderer: renderer)
        preset.forceSDR = .enabled
        XCTAssertThrowsError(try LaunchPolicy.apply(preset, container: container, backupRoot: backups, busy: false))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: container.wrapperPath + "/Contents/Info.plist")), original)
    }

    private func fixture(origin: ContainerOrigin = .linked, dxmt: Bool = false) throws -> (ContainerRecord, URL, Data) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("HarborPresetTests-" + UUID().uuidString)
        let container = ContainerRecord(name: "Fixture", wrapperPath: root.appendingPathComponent("Runtime.app").path, origin: origin)
        let contents = URL(fileURLWithPath: container.wrapperPath + "/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let original: [String: Any] = ["D3DMETAL":0,"DXVK":0,"WINEESYNC":1,"WINEMSYNC":1,"METAL_HUD":1,"WINEDEBUG":"original-channels","Program Flags":"original flags","CLI Custom Commands":"original commands","custom-user-key":"keep"]
        let data = try PropertyListSerialization.data(fromPropertyList: original, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        if origin == .managed {
            try data.write(to: contents.appendingPathComponent("HarborBaseline.plist"))
            try container.id.uuidString.write(to: contents.appendingPathComponent("HarborManagedRuntime"), atomically: true, encoding: .utf8)
        }
        if dxmt {
            let cacheCalls = ["CacheReader_alloc_init", "CacheReader_get", "CacheWriter_alloc_init", "CacheWriter_set"]
            for arch in ["x86_64-windows", "i386-windows"] {
                let folder = dxmtDirectory(container, architecture: arch)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try writeSymbols([
                    "d3d11.preferredMaxFrameRate", "dxgi.handleAltTab", "DXMT_METALFX_SPATIAL_SWAPCHAIN",
                    "d3d11.metalSpatialUpscaleFactor", "DXMT_SHADER_CACHE", "DXMT_SHADER_CACHE_PATH", "DXMT_LOG_LEVEL"
                ], to: folder.appendingPathComponent("d3d11.dll"))
                try writeSymbols(["dxgi.forceSDR", "DXMT_LOG_LEVEL"], to: folder.appendingPathComponent("dxgi.dll"))
                try writeSymbols(cacheCalls, to: folder.appendingPathComponent("winemetal.dll"))
            }
            let unix = dxmtDirectory(container, architecture: "x86_64-unix")
            try FileManager.default.createDirectory(at: unix, withIntermediateDirectories: true)
            try writeSymbols(cacheCalls + ["__wine_unix_call_funcs", "__wine_unix_call_wow64_funcs"],
                             to: unix.appendingPathComponent("winemetal.so"))
        }
        return (container, root.appendingPathComponent("backups"), data)
    }
    private func dxmtDirectory(_ container: ContainerRecord, architecture: String) -> URL {
        URL(fileURLWithPath: container.layout.contents + "/Frameworks/renderer/dxmt/wine/" + architecture)
    }
    private func writeSymbols(_ symbols: [String], to file: URL) throws {
        // Capability data fixture. The tests never execute these files.
        var data: Data
        if file.pathExtension == "dll" {
            let machine: [UInt8] = file.deletingLastPathComponent().lastPathComponent == "i386-windows" ? [0x4c, 0x01] : [0x64, 0x86]
            data = Data(repeating: 0, count: 0x40)
            data[0] = 0x4d
            data[1] = 0x5a
            data[0x3c] = 0x40
            data.append(contentsOf: [0x50, 0x45, 0, 0] + machine)
        } else {
            data = Data([0xcf, 0xfa, 0xed, 0xfe, 7, 0, 0, 1])
        }
        data.append(contentsOf: (symbols.joined(separator: "\0") + "\0").utf8)
        try data.write(to: file)
    }
    private func current(_ container: ContainerRecord) throws -> [String: Any] {
        try PropertyListSerialization.propertyList(from: Data(contentsOf: URL(fileURLWithPath: container.wrapperPath + "/Contents/Info.plist")), format: nil) as! [String: Any]
    }
    func testLegacyPresetDecodesWithoutMakingProtectedDefaultsAnOverride() throws {
        let old = Data(#"{"renderer":"inherit","sync":"inherit","metalHUD":false}"#.utf8)
        let preset = try JSONDecoder().decode(GamePreset.self, from: old)
        XCTAssertFalse(preset.modifiesRuntime); XCTAssertEqual(preset.hud, .inherit)
        XCTAssertEqual(preset.metalFXScale, .inherit)
        XCTAssertEqual(preset.dxmtShaderCache, .inherit)
        XCTAssertEqual(preset.dxmtLogLevel, .inherit)
        XCTAssertEqual(try preset.runtimeEnvironment(shaderCacheDirectory: nil), [:])
        XCTAssertTrue(preset.showProgress); XCTAssertFalse(preset.focusOnWindow)
        XCTAssertEqual(preset.waitThreshold, .seconds45)
        let legacyOn = try JSONDecoder().decode(GamePreset.self, from: Data(#"{"renderer":"dxmt","sync":"enabled","metalHUD":true}"#.utf8))
        XCTAssertEqual(legacyOn.hud, .enabled); XCTAssertEqual(legacyOn.sync, .enabled)
    }
    func testDetailedPresetRoundTripAndFiniteEnvironment() throws {
        var p = GamePreset(renderer: .dxmt, sync: .msync)
        p.frameLimit = .fps60; p.forceSDR = .enabled; p.handleAltTab = .disabled
        p.hud = .disabled; p.logging = .warnings; p.showProgress = false; p.focusOnWindow = true; p.waitThreshold = .seconds180
        XCTAssertEqual(try JSONDecoder().decode(GamePreset.self, from: JSONEncoder().encode(p)), p)
        XCTAssertEqual(p.runtimeEnvironment["DXMT_CONFIG"], "d3d11.preferredMaxFrameRate=60;dxgi.forceSDR=True;dxgi.handleAltTab=False")
        XCTAssertEqual(p.runtimeEnvironment["MTL_HUD_ENABLED"], "0")
        XCTAssertFalse(p.runtimeEnvironment.values.contains { $0.contains("\n") || $0.contains("&") || $0.contains("%") })
    }
    func testTranslationPresetRoundTripAndSummary() throws {
        var preset = GamePreset(renderer: .dxmt, sync: .msync)
        preset.frameLimit = .fps60
        preset.metalFXScale = .scale150
        preset.dxmtShaderCache = .enabled
        preset.dxmtLogLevel = .none
        preset.logging = .silent

        let encoded = try JSONEncoder().encode(preset)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(json["metalFXScale"] as? String, "scale150")
        XCTAssertEqual(json["dxmtShaderCache"] as? String, "enabled")
        XCTAssertEqual(json["dxmtLogLevel"] as? String, "none")
        XCTAssertEqual(json["logging"] as? String, "silent")
        XCTAssertEqual(try JSONDecoder().decode(GamePreset.self, from: encoded), preset)
        XCTAssertEqual(preset.runtimeEnvironment, [
            "DXMT_CONFIG": "d3d11.preferredMaxFrameRate=60;d3d11.metalSpatialUpscaleFactor=1.5",
            "DXMT_METALFX_SPATIAL_SWAPCHAIN": "1", "DXMT_LOG_LEVEL": "none"
        ])
        XCTAssertEqual(preset.summary, "DXMT · MetalFX 1.5× · 60 FPS · M-Sync · Harbor 着色器缓存 · DXMT 关闭日志（静音） · Wine 日志静音")
        XCTAssertEqual(WineLogLevel.silent.channels, "-all")
    }

    func testExactMetalFXAndDXMTLogEnvironments() throws {
        var preset = GamePreset()
        let scales: [(MetalFXScale, String)] = [(.scale125, "1.25"), (.scale150, "1.5"), (.scale200, "2.0")]
        for (scale, factor) in scales {
            preset.metalFXScale = scale
            XCTAssertEqual(try preset.runtimeEnvironment(shaderCacheDirectory: nil), [
                "DXMT_METALFX_SPATIAL_SWAPCHAIN": "1", "DXMT_CONFIG": "d3d11.metalSpatialUpscaleFactor=\(factor)"
            ])
        }
        preset.metalFXScale = .disabled
        XCTAssertEqual(try preset.runtimeEnvironment(shaderCacheDirectory: nil), ["DXMT_METALFX_SPATIAL_SWAPCHAIN": "0"])
        preset.metalFXScale = .inherit
        let levels: [(DXMTLogLevel, String)] = [(.none, "none"), (.error, "error"), (.warn, "warn")]
        for (level, value) in levels {
            preset.dxmtLogLevel = level
            XCTAssertEqual(try preset.runtimeEnvironment(shaderCacheDirectory: nil), ["DXMT_LOG_LEVEL": value])
        }
    }

    func testShaderCacheRequiresAnAbsoluteLocalFileURL() throws {
        let root = FileManager.default.temporaryDirectory
        let directory = root.appendingPathComponent("DXMT Shader Cache 100%", isDirectory: true)
        var preset = GamePreset()
        preset.dxmtShaderCache = .enabled
        let overrides = try preset.runtimeEnvironment(shaderCacheDirectory: directory)
        XCTAssertEqual(overrides, [
            "DXMT_SHADER_CACHE": "1", "DXMT_SHADER_CACHE_PATH": directory.path
        ])
        XCTAssertEqual(overrides["DXMT_SHADER_CACHE_PATH"]?.split(separator: "/").last, "DXMT Shader Cache 100%")
        let inherited = ["DXMT_SHADER_CACHE": "0", "DXMT_SHADER_CACHE_PATH": "/external/cache"]
        XCTAssertEqual(inherited.merging(overrides) { _, selected in selected }, overrides)

        let invalid: [URL?] = [
            nil, try XCTUnwrap(URL(string: "https://example.invalid/cache")),
            try XCTUnwrap(URL(string: "file:cache")),
            try XCTUnwrap(URL(string: "cache", relativeTo: root)),
            try XCTUnwrap(URL(string: "file://example.invalid/cache")),
            try XCTUnwrap(URL(string: "file:///tmp/cache?query")),
            try XCTUnwrap(URL(string: "file:///tmp/cache#fragment")),
            try XCTUnwrap(URL(string: "file:///tmp/cache%00other"))
        ]
        for url in invalid {
            XCTAssertThrowsError(try preset.runtimeEnvironment(shaderCacheDirectory: url), "\(String(describing: url))") {
                guard case HarborError.invalid("Harbor 着色器缓存需要有效的本地绝对目录。") = $0 else {
                    return XCTFail("Unexpected error: \($0)")
                }
            }
        }
        for value: ParameterOverride in [.inherit, .disabled] {
            preset.dxmtShaderCache = value
            XCTAssertEqual(try preset.runtimeEnvironment(shaderCacheDirectory: nil), [:])
            XCTAssertEqual(try preset.runtimeEnvironment(shaderCacheDirectory: directory), [:])
        }
        XCTAssertEqual(preset.summary, "DXMT 缓存沿用原设置")
    }
    func testIndependentSyncPathsAndLegacyPair() {
        for (mode, e, m): (SyncMode, Int, Int) in [(.msync,0,1),(.esync,1,0),(.disabled,0,0),(.enabled,1,1)] {
            let result = LaunchPolicy.applying(.init(sync: mode), to: ["other":"keep"])
            XCTAssertEqual(result["WINEESYNC"] as? Int, e); XCTAssertEqual(result["WINEMSYNC"] as? Int, m)
            XCTAssertEqual(result["other"] as? String, "keep")
        }
    }
    func testHUDAndLoggingInheritanceDoesNotForceNewValues() {
        let base: [String: Any] = ["METAL_HUD":1,"WINEDEBUG":"user-defined"]
        let inherited = LaunchPolicy.applying(.init(), to: base)
        XCTAssertEqual(inherited["METAL_HUD"] as? Int, 1)
        XCTAssertEqual(inherited["WINEDEBUG"] as? String, "user-defined")
        var p = GamePreset(); p.hud = .disabled; p.logging = .errors
        let result = LaunchPolicy.applying(p, to: base)
        XCTAssertEqual(result["METAL_HUD"] as? Int, 0)
        XCTAssertEqual(result["WINEDEBUG"] as? String, "-all,err+all")
    }
    func testStartupOnlyPreferencesDoNotRequireRuntimePermission() {
        var p = GamePreset(); p.showProgress = false; p.focusOnWindow = true; p.waitThreshold = .seconds90
        XCTAssertFalse(p.modifiesRuntime); XCTAssertTrue(p.runtimeEnvironment.isEmpty)
    }
    func testLinkedAuthorizationCopiesOriginalWithoutChangingIt() throws {
        let (container, backups, original) = try fixture()
        XCTAssertFalse(RuntimeControl.isAuthorized(container, root: backups))
        try RuntimeControl.authorizeLinked(container, root: backups, busy: false)
        XCTAssertTrue(RuntimeControl.isAuthorized(container, root: backups)); XCTAssertEqual(container.origin, .linked)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: container.wrapperPath + "/Contents/Info.plist")), original)
        XCTAssertEqual(try RuntimeControl.baseline(container, root: backups)["custom-user-key"] as? String, "keep")
    }
    func testManagedEligibilityStillRequiresTheMatchingMarkerForBaselineWrites() throws {
        let (container, backups, original) = try fixture(origin: .managed)
        let marker = URL(fileURLWithPath: container.wrapperPath + "/Contents/HarborManagedRuntime")
        let info = URL(fileURLWithPath: container.wrapperPath + "/Contents/Info.plist")
        try FileManager.default.removeItem(at: marker)

        XCTAssertTrue(RuntimeControl.isAuthorized(container, root: backups))
        XCTAssertFalse(RuntimeControl.hasManagedOwnership(container))
        XCTAssertThrowsError(try LaunchPolicy.apply(.init(renderer: .dxvk), container: container, backupRoot: backups, busy: false)) {
            guard case HarborError.protected("托管标记不匹配，未修改运行时。") = $0 else {
                return XCTFail("Unexpected error: \($0)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: info), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backups.path))

        try "\(container.id.uuidString)\nother".write(to: marker, atomically: true, encoding: .utf8)
        XCTAssertFalse(RuntimeControl.hasManagedOwnership(container))
        try "  \(container.id.uuidString)\r\n".write(to: marker, atomically: true, encoding: .utf8)
        XCTAssertTrue(RuntimeControl.hasManagedOwnership(container))
        XCTAssertEqual(try RuntimeControl.baseline(container, root: backups)["custom-user-key"] as? String, "keep")
    }

    func testLinkedMarkerDoesNotAuthorizeChangesOrRequireABaselineForInheritance() throws {
        let (linked, backups, original) = try fixture()
        let marker = URL(fileURLWithPath: linked.wrapperPath + "/Contents/HarborManagedRuntime")
        try linked.id.uuidString.write(to: marker, atomically: true, encoding: .utf8)

        XCTAssertFalse(RuntimeControl.isAuthorized(linked, root: backups))
        XCTAssertFalse(RuntimeControl.hasManagedOwnership(linked))
        XCTAssertNoThrow(try LaunchPolicy.apply(.init(), container: linked, backupRoot: backups, busy: true))
        XCTAssertThrowsError(try LaunchPolicy.apply(.init(renderer: .dxvk), container: linked, backupRoot: backups, busy: false)) {
            guard case HarborError.protected("未授权修改关联容器的图形配置。") = $0 else {
                return XCTFail("Unexpected error: \($0)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: linked.wrapperPath + "/Contents/Info.plist")), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backups.path))
    }

    func testLinkedApprovalBindsToTheCanonicalWrapperAndRequiresItsSavedBaseline() throws {
        let (container, backups, original) = try fixture()
        let fm = FileManager.default
        let folder = backups.deletingLastPathComponent()
        let actual = URL(fileURLWithPath: container.wrapperPath)
        let alias = folder.appendingPathComponent("Alias Runtime.app")
        try fm.createSymbolicLink(at: alias, withDestinationURL: actual)
        var linkedThroughAlias = container
        linkedThroughAlias.wrapperPath = folder.path + "/./" + alias.lastPathComponent
        try RuntimeControl.authorizeLinked(linkedThroughAlias, root: backups, busy: false)

        let approvalDirectory = backups.appendingPathComponent("RuntimeControls/" + container.id.uuidString)
        let approvalBytes = try Data(contentsOf: approvalDirectory.appendingPathComponent("approval.json"))
        let approval = try XCTUnwrap(JSONSerialization.jsonObject(with: approvalBytes) as? [String: Any])
        let baseline = approvalDirectory.appendingPathComponent("baseline.plist")
        XCTAssertEqual(approval["wrapperPath"] as? String, actual.standardizedFileURL.resolvingSymlinksInPath().path)
        XCTAssertEqual(try Data(contentsOf: baseline), original)
        XCTAssertTrue(RuntimeControl.isAuthorized(linkedThroughAlias, root: backups))
        XCTAssertTrue(RuntimeControl.isAuthorized(container, root: backups))

        let replacement = folder.appendingPathComponent("Other Runtime.app")
        try fm.copyItem(at: actual, to: replacement)
        try fm.removeItem(at: alias)
        try fm.createSymbolicLink(at: alias, withDestinationURL: replacement)
        XCTAssertFalse(RuntimeControl.isAuthorized(linkedThroughAlias, root: backups))
        XCTAssertTrue(RuntimeControl.isAuthorized(container, root: backups))
        try fm.removeItem(at: baseline)
        XCTAssertFalse(RuntimeControl.isAuthorized(container, root: backups))
    }

    func testBusyAuthorizationAndRetargetedPathAreRejected() throws {
        let (container, backups, _) = try fixture()
        XCTAssertThrowsError(try RuntimeControl.authorizeLinked(container, root: backups, busy: true))
        XCTAssertFalse(RuntimeControl.isAuthorized(container, root: backups))
        try RuntimeControl.authorizeLinked(container, root: backups, busy: false)
        var moved = container; moved.wrapperPath += "-other"
        XCTAssertFalse(RuntimeControl.isAuthorized(moved, root: backups))
        XCTAssertThrowsError(try RuntimeControl.baseline(moved, root: backups))
    }
    func testAuthorizedOverridesPreserveUnrelatedKeysAndRestoreBaseline() throws {
        let (container, backups, original) = try fixture()
        try RuntimeControl.authorizeLinked(container, root: backups, busy: false)
        var p = GamePreset(renderer: .dxvk, sync: .esync); p.hud = .disabled; p.logging = .warnings
        try LaunchPolicy.apply(p, container: container, backupRoot: backups, busy: false)
        let changed = try current(container)
        XCTAssertEqual(changed["DXVK"] as? Int, 1); XCTAssertEqual(changed["WINEMSYNC"] as? Int, 0)
        XCTAssertEqual(changed["Program Flags"] as? String, "original flags")
        XCTAssertEqual(changed["CLI Custom Commands"] as? String, "original commands")
        try RuntimeControl.authorizeLinked(container, root: backups, busy: false)
        XCTAssertEqual(try RuntimeControl.baseline(container, root: backups)["DXVK"] as? Int, 0)
        XCTAssertThrowsError(try LaunchPolicy.apply(.init(), container: container, backupRoot: backups, busy: true))
        try LaunchPolicy.apply(.init(), container: container, backupRoot: backups, busy: false)
        let baseline = try PropertyListSerialization.propertyList(from: original, format: nil) as! [String: Any]
        XCTAssertEqual(NSDictionary(dictionary: try current(container)), NSDictionary(dictionary: baseline))
    }
    func testSessionOnlyOverridesCannotLeakIntoWarmDefaultGame() throws {
        let (container, backups, _) = try fixture(dxmt: true)
        try RuntimeControl.authorizeLinked(container, root: backups, busy: false)
        var p = GamePreset(); p.frameLimit = .fps60
        try LaunchPolicy.apply(p, container: container, backupRoot: backups, busy: false)
        XCTAssertEqual((try current(container)["HarborSessionEnvironment"] as? [String: String])?["DXMT_CONFIG"], "d3d11.preferredMaxFrameRate=60")
        XCTAssertThrowsError(try LaunchPolicy.apply(.init(), container: container, backupRoot: backups, busy: true))
        try LaunchPolicy.apply(.init(), container: container, backupRoot: backups, busy: false)
        XCTAssertNil(try current(container)["HarborSessionEnvironment"])
    }
    func testMissingDXMTCapabilityFailsBeforeWriting() throws {
        let (container, backups, original) = try fixture()
        try RuntimeControl.authorizeLinked(container, root: backups, busy: false)
        var p = GamePreset(); p.frameLimit = .fps60
        XCTAssertThrowsError(try LaunchPolicy.apply(p, container: container, backupRoot: backups, busy: false))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: container.wrapperPath + "/Contents/Info.plist")), original)
    }
    func testDXMTOptionsAreRejectedForDXVK() throws {
        let (container, backups, original) = try fixture(dxmt: true)
        try RuntimeControl.authorizeLinked(container, root: backups, busy: false)
        var p = GamePreset(renderer: .dxvk); p.forceSDR = .enabled
        XCTAssertThrowsError(try LaunchPolicy.apply(p, container: container, backupRoot: backups, busy: false))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: container.wrapperPath + "/Contents/Info.plist")), original)
    }
    func testDXMTCapabilitiesRequireBothArchitecturesOfEachConsumer() throws {
        for architecture in ["x86_64-windows", "i386-windows"] {
            let (container, _, _) = try fixture(dxmt: true)
            let full = DXMTCapabilities.read(container)
            XCTAssertTrue(full.frameLimit && full.forceSDR && full.handleAltTab)
            XCTAssertTrue(full.metalFXSpatial && full.shaderCachePath && full.logLevel)

            let folder = dxmtDirectory(container, architecture: architecture)
            let d3d11 = folder.appendingPathComponent("d3d11.dll")
            let dxgi = folder.appendingPathComponent("dxgi.dll")
            let original = try Data(contentsOf: d3d11)
            try FileManager.default.removeItem(at: d3d11)
            let missingD3D11 = DXMTCapabilities.read(container)
            XCTAssertFalse(missingD3D11.frameLimit || missingD3D11.handleAltTab)
            XCTAssertFalse(missingD3D11.metalFXSpatial || missingD3D11.shaderCachePath || missingD3D11.logLevel)
            XCTAssertTrue(missingD3D11.forceSDR)

            try original.write(to: d3d11)
            try FileManager.default.removeItem(at: dxgi)
            let missingDXGI = DXMTCapabilities.read(container)
            XCTAssertFalse(missingDXGI.forceSDR || missingDXGI.logLevel)
            XCTAssertTrue(missingDXGI.metalFXSpatial && missingDXGI.shaderCachePath)
        }
    }

    func testDXMTCapabilitiesRequireSymbolsInTheCorrectDLL() throws {
        let (container, _, _) = try fixture(dxmt: true)
        let folder = dxmtDirectory(container, architecture: "i386-windows")
        let d3d11 = folder.appendingPathComponent("d3d11.dll")
        let dxgi = folder.appendingPathComponent("dxgi.dll")
        try writeSymbols(["d3d11.metalSpatialUpscaleFactor", "DXMT_SHADER_CACHE_PATH", "DXMT_LOG_LEVEL"], to: dxgi)
        try writeSymbols(["DXMT_METALFX_SPATIAL_SWAPCHAIN", "dxgi.forceSDR"], to: d3d11)
        let wrongConsumer = DXMTCapabilities.read(container)
        XCTAssertFalse(wrongConsumer.metalFXSpatial || wrongConsumer.shaderCachePath || wrongConsumer.logLevel || wrongConsumer.forceSDR)

        try writeSymbols(["d3d11.metalSpatialUpscaleFactor", "DXMT_SHADER_CACHE_PATH", "DXMT_SHADER_CACHE", "DXMT_LOG_LEVEL"], to: d3d11)
        try writeSymbols(["dxgi.forceSDR"], to: dxgi)
        let missingSwitchAndDXGILog = DXMTCapabilities.read(container)
        XCTAssertFalse(missingSwitchAndDXGILog.metalFXSpatial || missingSwitchAndDXGILog.logLevel)
        XCTAssertTrue(missingSwitchAndDXGILog.shaderCachePath && missingSwitchAndDXGILog.forceSDR)
    }

    func testShaderCacheRequiresWindowsAndUnixBridges() throws {
        for arch in ["x86_64-windows", "i386-windows", "x86_64-unix"] {
            let (container, _, _) = try fixture(dxmt: true)
            let folder = dxmtDirectory(container, architecture: arch)
            let bridge = folder.appendingPathComponent(arch.hasSuffix("-unix") ? "winemetal.so" : "winemetal.dll")
            try FileManager.default.removeItem(at: bridge)
            let capabilities = DXMTCapabilities.read(container)
            XCTAssertFalse(capabilities.shaderCachePath)
            XCTAssertTrue(capabilities.logLevel)
        }
    }

    func testNewDXMTOverridesValidateAndResetIndividually() throws {
        let (compatible, _, _) = try fixture(dxmt: true)
        let (unsupported, _, _) = try fixture()
        let full = DXMTCapabilities.read(compatible)
        let missing = DXMTCapabilities.read(unsupported)
        let inherited = GamePreset()
        var metalFX = inherited
        metalFX.metalFXScale = .scale125
        var cache = inherited
        cache.dxmtShaderCache = .enabled
        var dxmtLog = inherited
        dxmtLog.dxmtLogLevel = .warn
        for var preset in [metalFX, cache, dxmtLog] {
            XCTAssertTrue(preset.hasDXMTOverrides && preset.modifiesRuntime)
            XCTAssertTrue(preset.runtimeParametersDiffer(from: inherited))
            XCTAssertTrue(inherited.runtimeParametersDiffer(from: preset))
            XCTAssertNoThrow(try full.validate(preset, renderer: "DXMT"))
            XCTAssertThrowsError(try missing.validate(preset, renderer: "DXMT")) {
                guard case HarborError.unavailable = $0 else { return XCTFail("Unexpected error: \($0)") }
            }
            for backend in ["D3DMetal", "DXVK"] {
                XCTAssertThrowsError(try full.validate(preset, renderer: backend)) {
                    guard case HarborError.invalid = $0 else { return XCTFail("Unexpected error: \($0)") }
                }
            }
            preset.logging = .silent
            preset.resetDXMT()
            XCTAssertFalse(preset.hasDXMTOverrides)
            XCTAssertEqual(preset.logging, .silent)
            XCTAssertNoThrow(try missing.validate(preset, renderer: "D3DMetal"))
        }
        var silent = inherited
        silent.logging = .silent
        XCTAssertTrue(silent.runtimeParametersDiffer(from: inherited))
        XCTAssertTrue(silent.modifiesRuntime)
    }

    func testTranslationOverridesRequireIdleAndAuthorizedContainer() throws {
        let (container, backups, original) = try fixture(dxmt: true)
        let directory = backups.deletingLastPathComponent().appendingPathComponent("Shader Cache")
        var metalFX = GamePreset()
        metalFX.metalFXScale = .disabled
        var cache = GamePreset()
        cache.dxmtShaderCache = .enabled
        var dxmtLog = GamePreset()
        dxmtLog.dxmtLogLevel = .error
        var wineLog = GamePreset()
        wineLog.logging = .silent
        let presets = [metalFX, cache, dxmtLog, wineLog]
        for preset in presets {
            XCTAssertThrowsError(try LaunchPolicy.apply(preset, container: container, backupRoot: backups,
                                                        busy: false, shaderCacheDirectory: directory)) {
                guard case HarborError.protected("未授权修改关联容器的图形配置。") = $0 else {
                    return XCTFail("Unexpected error: \($0)")
                }
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: backups.path))
        try RuntimeControl.authorizeLinked(container, root: backups, busy: false)
        for preset in presets {
            XCTAssertThrowsError(try LaunchPolicy.apply(preset, container: container, backupRoot: backups,
                                                        busy: true, shaderCacheDirectory: directory)) {
                guard case HarborError.protected("切换或恢复预设需要先结束这个托管容器。运行中的环境未被修改。") = $0 else {
                    return XCTFail("Unexpected error: \($0)")
                }
            }
        }
        XCTAssertEqual(try Data(contentsOf: container.layout.infoPlist), original)
    }

    func testCheckedShaderCacheLaunchLedgerAndLegacyApply() throws {
        let (container, backups, original) = try fixture(origin: .managed, dxmt: true)
        let directory = backups.deletingLastPathComponent().appendingPathComponent("Shader Cache")
        var preset = GamePreset()
        preset.dxmtShaderCache = .enabled
        preset.metalFXScale = .scale200
        preset.dxmtLogLevel = .warn
        preset.logging = .silent

        XCTAssertThrowsError(try LaunchPolicy.apply(preset, container: container, backupRoot: backups, busy: false)) {
            guard case HarborError.invalid = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        XCTAssertThrowsError(try LaunchPolicy.apply(preset, container: container, backupRoot: backups) {
            XCTFail("Unresolved cache path reached the write callback")
            return true
        }) {
            guard case HarborError.invalid = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: backups.path))
        XCTAssertEqual(try Data(contentsOf: container.layout.infoPlist), original)

        var checked = false
        try LaunchPolicy.apply(preset, container: container, backupRoot: backups, shaderCacheDirectory: directory) {
            checked = true
            return true
        }
        XCTAssertTrue(checked)
        let plist = try current(container)
        XCTAssertEqual(plist["HarborSessionEnvironment"] as? [String: String],
                       try preset.runtimeEnvironment(shaderCacheDirectory: directory))
        XCTAssertEqual(plist["WINEDEBUG"] as? String, "-all")
        XCTAssertEqual(plist["custom-user-key"] as? String, "keep")
        let otherDirectory = directory.appendingPathComponent("Other")
        XCTAssertThrowsError(try LaunchPolicy.apply(preset, container: container, backupRoot: backups,
                                                    busy: true, shaderCacheDirectory: otherDirectory))
        XCTAssertThrowsError(try LaunchPolicy.apply(.init(), container: container, backupRoot: backups, busy: true))
        try LaunchPolicy.apply(.init(), container: container, backupRoot: backups, busy: false)
        let restored = try current(container)
        XCTAssertNil(restored["HarborSessionEnvironment"])
        XCTAssertEqual(restored["WINEDEBUG"] as? String, "original-channels")
    }

    func testConfigurableWaitThresholdDoesNotChangeCheckpoints() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var p = LaunchProgress(containerID: UUID(), appID: "730", title: "Fixture", now: start)
        p.warningDelay = 90; p.automaticDisplay = false; p.checkedFiles(at: start)
        XCTAssertFalse(p.isTakingLong(at: start.addingTimeInterval(60)))
        XCTAssertTrue(p.isTakingLong(at: start.addingTimeInterval(91)))
        XCTAssertEqual(p.completedCount, 1); XCTAssertEqual(p.automaticDisplay, false)
    }
    func testRuntimeParametersDifferMatchesModifiesRuntimeFields() {
        let base = GamePreset()
        var harborOnly = base
        harborOnly.showProgress = false
        harborOnly.focusOnWindow = true
        harborOnly.waitThreshold = .seconds180
        XCTAssertFalse(harborOnly.runtimeParametersDiffer(from: base))

        var hudOnly = base; hudOnly.hud = .enabled
        XCTAssertTrue(hudOnly.runtimeParametersDiffer(from: base))
        XCTAssertTrue(base.runtimeParametersDiffer(from: hudOnly))

        var loggingOnly = base; loggingOnly.logging = .warnings
        XCTAssertTrue(loggingOnly.runtimeParametersDiffer(from: base))

        var rendererOnly = base; rendererOnly.renderer = .dxmt
        XCTAssertTrue(rendererOnly.runtimeParametersDiffer(from: base))

        var syncOnly = base; syncOnly.sync = .msync
        XCTAssertTrue(syncOnly.runtimeParametersDiffer(from: base))

        var frameLimitOnly = base; frameLimitOnly.frameLimit = .fps60
        XCTAssertTrue(frameLimitOnly.runtimeParametersDiffer(from: base))

        var forceSDROnly = base; forceSDROnly.forceSDR = .enabled
        XCTAssertTrue(forceSDROnly.runtimeParametersDiffer(from: base))

        var altTabOnly = base; altTabOnly.handleAltTab = .enabled
        XCTAssertTrue(altTabOnly.runtimeParametersDiffer(from: base))
    }
}
