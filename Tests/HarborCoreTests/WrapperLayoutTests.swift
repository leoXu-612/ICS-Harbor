import XCTest
@testable import HarborCore

final class WrapperLayoutTests: XCTestCase {
    func testPathsKeepRecordedSpellingAndSteamCommandsStayByteCompatible() throws {
        let path = "/Volumes/A Drive/路径/../Wrapper.app/"
        let container = ContainerRecord(name: "Fixture", wrapperPath: path)

        XCTAssertEqual(container.prefix, path + "/Contents/SharedSupport/prefix")
        XCTAssertEqual(container.launcher, path + "/Contents/MacOS/launcher")
        XCTAssertEqual(container.layout.wineRoot, path + "/Contents/SharedSupport/wine")
        XCTAssertEqual(container.steamRoot, path + "/Contents/SharedSupport/prefix/drive_c/Program Files (x86)/Steam")
        XCTAssertEqual(container.steamExecutable, path + "/Contents/SharedSupport/prefix/drive_c/Program Files (x86)/Steam/Steam.exe")
        XCTAssertEqual(try LaunchPolicy.batch(appID: nil), "@echo off\r\n\"C:\\Program Files (x86)\\Steam\\Steam.exe\"\r\n")
        XCTAssertEqual(try LaunchPolicy.batch(appID: "730"), "@echo off\r\n\"C:\\Program Files (x86)\\Steam\\Steam.exe\" -applaunch 730\r\n")
        XCTAssertEqual(LaunchPolicy.shutdownBatch, "@echo off\r\n\"C:\\Program Files (x86)\\Steam\\Steam.exe\" -shutdown\r\n")
    }

    func testDiscoveryManualLinkingAndSteamLaunchKeepDistinctRequirements() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("HarborWrapper-" + UUID().uuidString)
        let wrapper = home.appendingPathComponent("Applications/Sikarugir/Runtime.app")
        let alias = home.appendingPathComponent("Linked Runtime.app")
        let aliasURL = URL(fileURLWithPath: home.path + "/./" + alias.lastPathComponent)
        let launcher = wrapper.appendingPathComponent("Contents/MacOS/launcher")
        let wine = wrapper.appendingPathComponent("Contents/SharedSupport/wine/bin/wine")
        let steam = wrapper.appendingPathComponent("Contents/SharedSupport/prefix/drive_c/Program Files (x86)/Steam/Steam.exe")
        try fm.createDirectory(at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        addTeardownBlock { try? fm.removeItem(at: home) }
        try Data().write(to: launcher)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        try fm.createDirectory(at: wine.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: wine)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: wine.path)
        try fm.createSymbolicLink(at: alias, withDestinationURL: wrapper)

        let linked = try ContainerDiscovery.validateWrapper(aliasURL)
        XCTAssertEqual(linked.wrapperPath, aliasURL.standardizedFileURL.path)
        XCTAssertEqual(linked.name, "Linked Runtime")
        XCTAssertEqual(linked.origin, .linked)
        XCTAssertTrue(ContainerDiscovery.discover(home: home.path).isEmpty)
        XCTAssertThrowsError(try LaunchPolicy.validateSteamRuntime(linked)) {
            guard case HarborError.unavailable("尚未找到启动器或 Steam.exe，请先准备运行环境。") = $0 else {
                return XCTFail("Unexpected error: \($0)")
            }
        }

        try fm.removeItem(at: wine)
        try fm.createDirectory(at: steam.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: steam)
        XCTAssertEqual(ContainerDiscovery.discover(home: home.path).map(\.wrapperPath), [wrapper.path])
        XCTAssertThrowsError(try ContainerDiscovery.validateWrapper(aliasURL)) {
            guard case HarborError.invalid("请选择 Sikarugir Wine 容器 .app，而不是 Mac 原生 Steam。") = $0 else {
                return XCTFail("Unexpected error: \($0)")
            }
        }
        XCTAssertNoThrow(try LaunchPolicy.validateSteamRuntime(linked))
        XCTAssertFalse(RuntimeInfo.read(linked).initialized)
    }
}
