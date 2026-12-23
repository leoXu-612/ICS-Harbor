import Foundation
import XCTest
@testable import Harbor
@testable import HarborCore

final class CatalogDispatchTests: XCTestCase {
    @MainActor
    func testCatalogClickSubmitsOneRequestAndPersistsOnlySuccessfulDispatches() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("HarborDispatch-" + UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let store = StateStore(root: root.appendingPathComponent("Data"))
        let c = ContainerRecord(name: "Fixture", wrapperPath: root.appendingPathComponent("Runtime.app").path)
        let launcher = URL(fileURLWithPath: c.launcher), drive = URL(fileURLWithPath: c.prefix + "/drive_c")
        let devices = URL(fileURLWithPath: c.layout.dosDevices)
        for folder in [launcher.deletingLastPathComponent(), drive, devices] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try fm.createSymbolicLink(at: devices.appendingPathComponent("c:"), withDestinationURL: drive)
        try fm.createSymbolicLink(at: devices.appendingPathComponent("z:"), withDestinationURL: root)
        try Data().write(to: URL(fileURLWithPath: c.prefix + "/system.reg"))
        let script = "#!/bin/sh\nprintf '%s\\n' \"$@\" >> \"$0.args\"\n"
        try script.write(to: launcher, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        let file = drive.appendingPathComponent("Fixture.exe")
        try Data([0x4d, 0x5a]).write(to: file)
        let app = WindowsApplication(containerID: c.id, name: "Fixture", executablePath: file.path, workingDirectory: drive.path)
        var state = AppState()
        state.containers = [c]
        state.applications = [app]
        try store.save(state)
        let model = await AppModel(store: store)
        model.catalogSnapshotReady = true
        let key = CatalogRecord.ID.local(app.id).catalogKey
        model.performQuickAction(.local(app))
        let id = try XCTUnwrap(model.pendingLaunch(in: c.id)?.id)
        model.performQuickAction(.local(app))
        XCTAssertEqual(model.launchProgress.count, 1)
        let deadline = ContinuousClock.now + .seconds(10)
        let receipt = URL(fileURLWithPath: launcher.path + ".args")
        while !fm.fileExists(atPath: receipt.path), ContinuousClock.now < deadline {
            if model.launchProgress[id]?.outcome == .failed { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        // The child can emit its receipt before the MainActor receives the spawn result.
        while model.state.lastLaunchedAt?[key] == nil, model.launchProgress[id]?.outcome != .failed,
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        await model.flushWrites()
        XCTAssertNotNil(try store.load().lastLaunchedAt?[key], model.launchProgress[id]?.failure ?? "request was not submitted")
        XCTAssertEqual(try String(contentsOf: receipt, encoding: .utf8).split(separator: "\n").map(String.init),
                       ["WSS-installer", model.paths.requests.appendingPathComponent(id.uuidString + ".vbs").path])
        let date = try XCTUnwrap(model.state.lastLaunchedAt?[key])
        model.stopTracking(id)
        while model.taskRegistry.protectedActivityIDs.contains(id), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try fm.removeItem(at: file)
        model.performQuickAction(.local(app))
        let rejected = try XCTUnwrap(model.pendingLaunch(in: c.id)?.id)
        XCTAssertNotEqual(rejected, id)
        let failureDeadline = ContinuousClock.now + .seconds(5)
        while model.launchProgress[rejected]?.isPending == true, ContinuousClock.now < failureDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(model.launchProgress[rejected]?.outcome, .failed)
        await model.flushWrites()
        XCTAssertEqual(try store.load().lastLaunchedAt?[key], date)
        XCTAssertEqual(try String(contentsOf: receipt, encoding: .utf8).split(separator: "\n").count, 2)
    }
}
