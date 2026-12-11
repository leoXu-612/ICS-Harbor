import XCTest
@testable import Harbor
@testable import HarborCore

final class RuntimeOperationsTests: XCTestCase {
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("HarborRuntimeOps-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    @MainActor
    func testReservationBlocksSameContainerAndReleasesAfterFailure() async throws {
        let root = try directory()
        let first = ContainerRecord(name: "First", wrapperPath: root.appendingPathComponent("First.app").path)
        let second = ContainerRecord(name: "Second", wrapperPath: root.appendingPathComponent("Second.app").path)
        let model = AppModel(store: StateStore(root: root), initialState: AppState())
        model.state.containers = [first, second]
        model.containerSignals[first.id] = LaunchEvidence()
        model.containerSignals[second.id] = LaunchEvidence()
        model.runtime[first.id] = RuntimeInfo(engine: "", renderer: "", hasSteam: true, initialized: true, applicationReady: true)
        model.runtime[second.id] = model.runtime[first.id]

        await model.withMaintenance(in: first, unavailable: "busy") { model, owner in
            await Task.yield()
            XCTAssertTrue(model.isWorking(in: first.id))
            XCTAssertFalse(model.isWorking(in: second.id))
            XCTAssertNil(model.reserveMaintenance(in: first))
            XCTAssertFalse(model.isWorking(in: first.id, excluding: owner))
            XCTAssertTrue(model.steamPowerDisabled(first))
            XCTAssertFalse(model.steamPowerDisabled(second))
            model.beginLaunch(container: first, game: nil)
            XCTAssertNil(model.pendingLaunch(in: first.id))
            throw HarborError.unavailable("fixture failure")
        }

        XCTAssertFalse(model.isWorking(in: first.id))
        let owner = try XCTUnwrap(model.reserveMaintenance(in: first))
        model.taskRegistry.release(owner)
    }

    @MainActor
    func testAutomaticDriveRestorationSkipsReservedContainer() async throws {
        let root = try directory()
        let first = ContainerRecord(name: "First", wrapperPath: root.appendingPathComponent("First.app").path)
        let second = ContainerRecord(name: "Second", wrapperPath: root.appendingPathComponent("Second.app").path)
        let model = AppModel(store: StateStore(root: root), initialState: AppState())
        model.state.containers = [first, second]
        model.state.bindings = [first, second].map {
            DriveBinding(containerID: $0.id, letter: "D", volumeUUID: "fixture", volumeName: "Fixture")
        }
        for c in [first, second] {
            try FileManager.default.createDirectory(atPath: c.prefix + "/dosdevices", withIntermediateDirectories: true)
        }

        let owner = try XCTUnwrap(model.reserveMaintenance(in: first))
        defer { model.taskRegistry.release(owner) }
        let volumes = [MountedVolume(name: "Fixture", path: root.path, uuid: "fixture")]
        let warnings = await model.restoreDriveBindings(model.state.bindings, containers: [first, second], volumes: volumes)
        XCTAssertTrue(warnings.isEmpty)
        XCTAssertThrowsError(try FileManager.default.destinationOfSymbolicLink(atPath: first.prefix + "/dosdevices/d:"))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: second.prefix + "/dosdevices/d:"),
                       root.resolvingSymlinksInPath().path)
        XCTAssertTrue(model.isWorking(in: first.id))
        XCTAssertFalse(model.isWorking(in: second.id))
    }

    func testFreshNativeEvidenceBlocksGraphicsAndDriveMutation() throws {
        let root = try directory()
        let container = ContainerRecord(name: "Fixture", wrapperPath: root.appendingPathComponent("Wine.app").path)
        let engine = URL(fileURLWithPath: container.layout.wineRoot)
        try FileManager.default.createDirectory(at: engine, withIntermediateDirectories: true)
        let plist = URL(fileURLWithPath: container.wrapperPath).appendingPathComponent("Contents/Info.plist")
        let original = try PropertyListSerialization.data(fromPropertyList: ["DXVK": 0], format: .xml, options: 0)
        try original.write(to: plist)
        let backups = root.appendingPathComponent("Backups")
        try RuntimeControl.authorizeLinked(container, root: backups, busy: false)
        let devices = URL(fileURLWithPath: container.prefix).appendingPathComponent("dosdevices")
        try FileManager.default.createDirectory(at: devices, withIntermediateDirectories: true)
        let link = devices.appendingPathComponent("p:")
        let raw = devices.appendingPathComponent("p::")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/missing-fixture")
        try FileManager.default.createSymbolicLink(atPath: raw.path, withDestinationPath: "/dev/fixture")
        let executable = engine.appendingPathComponent("wine64")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: executable)
        // macOS can terminate a copied platform binary after its first PID sample.
        // Sign the disposable copy locally so its lifetime spans every preflight.
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", executable.path]
        try sign.run()
        sign.waitUntilExit()
        XCTAssertEqual(sign.terminationStatus, 0)
        let startedAfter = Date()
        let child = Process()
        child.executableURL = executable
        child.arguments = ["15"]
        try child.run()
        defer {
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
        }

        let identity = try XCTUnwrap(RuntimeMaintenance.ProcessIdentity.read(child.processIdentifier, before: Date()))
        XCTAssertEqual(identity.executable, executable.resolvingSymlinksInPath().path)
        XCTAssertNil(RuntimeMaintenance.ProcessIdentity.read(identity.pid, before: startedAfter))
        XCTAssertThrowsError(try RuntimeMaintenance.requireIdle(container, message: "fixture busy")) {
            XCTAssertEqual($0.localizedDescription, "fixture busy")
        }
        XCTAssertThrowsError(try RuntimeMaintenance.applyGraphics(.init(renderer: .dxvk), container: container, backupRoot: backups))
        try RuntimeMaintenance.applyGraphics(.init(renderer: .dxvk), container: container, backupRoot: backups,
                                             leaveBusyConfiguration: true)
        XCTAssertEqual(try Data(contentsOf: plist), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: backups.path), ["RuntimeControls"])

        let binding = DriveBinding(containerID: container.id, letter: "P", volumeUUID: "fixture", volumeName: "Fixture")
        let volumes = [MountedVolume(name: "Fixture", path: root.path, uuid: "fixture")]
        XCTAssertThrowsError(try DriveMapper.repairBinding(binding, container: container, volumes: volumes) {
            try RuntimeMaintenance.requireIdle(container, message: "fixture busy")
        })
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), "/missing-fixture")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: raw.path), "/dev/fixture")
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: devices.path)), Set(["p:", "p::"]))
        XCTAssertTrue(child.isRunning)
    }

    func testForceManagedRuntimeRejectsMissingOwnership() throws {
        let root = try directory()
        let container = ContainerRecord(name: "Fixture", wrapperPath: root.appendingPathComponent("Wine.app").path, origin: .managed)
        try FileManager.default.createDirectory(atPath: container.prefix, withIntermediateDirectories: true)
        XCTAssertThrowsError(try RuntimeMaintenance.managedServer(in: container, among: [container]))
    }
}
