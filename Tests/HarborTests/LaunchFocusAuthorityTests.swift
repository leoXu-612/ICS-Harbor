import Foundation
import HarborCore
import XCTest
@testable import Harbor

final class LaunchFocusAuthorityTests: XCTestCase {
    private func fixture() throws -> (ContainerRecord, ContainerRecord) {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("HarborFocus-" + UUID().uuidString)
        let first = ContainerRecord(name: "First", wrapperPath: root.appendingPathComponent("First.app").path)
        let second = ContainerRecord(name: "Second", wrapperPath: root.appendingPathComponent("Second.app").path)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try fm.removeItem(at: root) }
        try fm.createDirectory(at: URL(fileURLWithPath: first.layout.wineRoot), withIntermediateDirectories: true)
        try fm.createDirectory(at: URL(fileURLWithPath: second.layout.wineRoot).deletingLastPathComponent(),
                               withIntermediateDirectories: true)
        return (first, second)
    }

    func testSeparateEnginesRequireTheRegisteredWrapperAndItsExecutable() throws {
        let (first, second) = try fixture()
        let secondRoot = URL(fileURLWithPath: second.layout.wineRoot)
        try FileManager.default.createDirectory(at: secondRoot, withIntermediateDirectories: false)
        let firstRoot = URL(fileURLWithPath: first.layout.wineRoot).resolvingSymlinksInPath().standardizedFileURL.path
        let executable = firstRoot + "/bin/wine64-preloader"
        let containers = [first, second]

        XCTAssertTrue(LaunchProbe.canActivate(42, container: first, containers: containers) { _ in executable })
        XCTAssertFalse(LaunchProbe.canActivate(42, container: second, containers: containers) { _ in executable })
        XCTAssertFalse(LaunchProbe.canActivate(42, container: first, containers: containers) { _ in nil })
    }

    func testSymlinkSharedEngineRefusesActivationForBothWrappers() throws {
        let (first, second) = try fixture()
        let firstRoot = URL(fileURLWithPath: first.layout.wineRoot)
        let secondRoot = URL(fileURLWithPath: second.layout.wineRoot)
        try FileManager.default.createSymbolicLink(at: secondRoot, withDestinationURL: firstRoot)
        let executable = firstRoot.resolvingSymlinksInPath().standardizedFileURL.path + "/bin/wine64-preloader"
        let containers = [first, second]

        XCTAssertFalse(LaunchProbe.canActivate(42, container: first, containers: containers) { _ in executable })
        XCTAssertFalse(LaunchProbe.canActivate(42, container: second, containers: containers) { _ in executable })
        XCTAssertFalse(LaunchProbe.canActivate(42, container: second, containers: [first]) { _ in executable })
        let stale = ContainerRecord(id: first.id, name: first.name, wrapperPath: second.wrapperPath)
        XCTAssertFalse(LaunchProbe.canActivate(42, container: stale, containers: [first]) { _ in executable })
    }
}
