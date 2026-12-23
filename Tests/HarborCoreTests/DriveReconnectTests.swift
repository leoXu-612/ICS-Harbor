import XCTest
@testable import HarborCore

final class DriveReconnectTests: XCTestCase {
    func testBoundLibraryDoesNotIndexAnotherVolumesManifests() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let container = ContainerRecord(name: "Linked", wrapperPath: root.appendingPathComponent("Wine.app").path)
        let devices = URL(fileURLWithPath: container.layout.dosDevices, isDirectory: true)
        try fm.createDirectory(at: devices, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: container.steamRoot + "/steamapps", withIntermediateDirectories: true)
        let config = container.steamRoot + "/steamapps/libraryfolders.vdf"
        let vdf = #""libraryfolders" { "1" { "path" "P:\\SteamLibrary" "apps" { "312520" "123" } } }"#
        try vdf.write(toFile: config, atomically: true, encoding: .utf8)
        let elements = root.appendingPathComponent("Elements")
        let other = root.appendingPathComponent("Other")
        for (volume, id) in [(elements, "312520"), (other, "730")] {
            let apps = volume.appendingPathComponent("SteamLibrary/steamapps")
            try fm.createDirectory(at: apps.appendingPathComponent("common/Game"), withIntermediateDirectories: true)
            let manifest = #""AppState" { "appid" "\#(id)" "name" "Game" "installdir" "Game" "StateFlags" "4" }"#
            try manifest.write(to: apps.appendingPathComponent("appmanifest_\(id).acf"), atomically: true, encoding: .utf8)
        }
        let binding = DriveBinding(containerID: container.id, letter: "P", volumeUUID: "elements", volumeName: "Elements")
        let volumes = [MountedVolume(name: "Elements", path: elements.path, uuid: "elements")]
        let link = devices.appendingPathComponent("p:")
        let raw = devices.appendingPathComponent("p::")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: other.path)
        try fm.createSymbolicLink(atPath: raw.path, withDestinationPath: "/dev/rdisk5s1")
        XCTAssertEqual(DriveMapper.restoreBindings([binding], containers: [container], volumes: volumes).count, 1)
        let snapshot = SteamScanner.scan(container, bindings: [binding], volumes: volumes)
        XCTAssertEqual(snapshot.libraries.first?.isOnline, false)
        XCTAssertEqual(snapshot.libraries.first?.mappedTarget, other.path)
        XCTAssertEqual(snapshot.games.map(\.appID), ["312520"])
        XCTAssertEqual(snapshot.games.first?.availability, .offline)
        let preflight = SteamScanner.scan(container, includeGames: false, bindings: [binding], volumes: volumes)
        XCTAssertEqual(preflight.libraries.first?.isOnline, false)
        XCTAssertTrue(preflight.games.isEmpty)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), other.path)
        XCTAssertTrue(DriveMapper.hasRawMapping(container: container, letter: binding.letter))

        XCTAssertThrowsError(try DriveMapper.repairBinding(binding, container: container, volumes: []))
        try DriveMapper.repairBinding(binding, container: container, volumes: volumes)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), elements.resolvingSymlinksInPath().path)
        XCTAssertFalse(DriveMapper.hasRawMapping(container: container, letter: binding.letter))
        let repaired = SteamScanner.scan(container, bindings: [binding], volumes: volumes)
        XCTAssertEqual(repaired.games.map(\.appID), ["312520"])
        XCTAssertEqual(repaired.games.first?.availability, .ready)
        let repairedPreflight = SteamScanner.scan(container, includeGames: false, bindings: [binding], volumes: volumes)
        XCTAssertEqual(repairedPreflight.libraries.first?.isOnline, true)
        XCTAssertTrue(repairedPreflight.games.isEmpty)
        XCTAssertEqual(try String(contentsOfFile: config), vdf)
    }

    func testReconnectRestoresMissingLetterAndExistingLibraryWithoutChangingSteamRegistration() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let container = ContainerRecord(name: "Linked", wrapperPath: root.appendingPathComponent("Wine.app").path)
        let devices = container.layout.dosDevices
        try fm.createDirectory(atPath: devices, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: container.steamRoot + "/steamapps", withIntermediateDirectories: true)
        let vdf = #""libraryfolders" { "1" { "path" "P:\\SteamLibrary" "apps" { "312520" "123" } } }"#
        let config = container.steamRoot + "/steamapps/libraryfolders.vdf"
        try vdf.write(toFile: config, atomically: true, encoding: .utf8)
        let volume = root.appendingPathComponent("Elements")
        let apps = volume.appendingPathComponent("SteamLibrary/steamapps")
        try fm.createDirectory(at: apps.appendingPathComponent("common/Rain World"), withIntermediateDirectories: true)
        try #""AppState" { "appid" "312520" "name" "Rain World" "installdir" "Rain World" "StateFlags" "4" }"#.write(to: apps.appendingPathComponent("appmanifest_312520.acf"), atomically: true, encoding: .utf8)
        let binding = DriveBinding(containerID: container.id, letter: "P", volumeUUID: "volume-id", volumeName: "Elements")
        let link = devices + "/p:"
        try fm.createSymbolicLink(atPath: link, withDestinationPath: volume.path)
        XCTAssertEqual(SteamScanner.scan(container).games.first?.availability, .ready)
        // Reproduce the observed disappearance of the Wine drive link on disconnect.
        try fm.removeItem(atPath: link)
        XCTAssertTrue(DriveMapper.restoreBindings([binding], containers: [container], volumes: []).isEmpty)
        XCTAssertEqual(SteamScanner.scan(container).games.first?.availability, .offline)
        let remounted = root.appendingPathComponent("Elements 1")
        try fm.moveItem(at: volume, to: remounted)
        let mounted = MountedVolume(name: "Elements", path: remounted.path, uuid: "volume-id")
        XCTAssertTrue(DriveMapper.restoreBindings([binding], containers: [container], volumes: [mounted]).isEmpty)
        XCTAssertEqual(SteamScanner.scan(container).games.first?.availability, .ready)
        XCTAssertEqual(try String(contentsOfFile: config), vdf)
        XCTAssertTrue(DriveMapper.restoreBindings([binding], containers: [container], volumes: [mounted]).isEmpty)
    }

    func testReconnectNeverAdoptsSameNameDiskOrOverwritesExistingMapping() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let container = ContainerRecord(name: "Linked", wrapperPath: root.appendingPathComponent("Wine.app").path)
        let devices = container.layout.dosDevices
        try fm.createDirectory(atPath: devices, withIntermediateDirectories: true)
        let binding = DriveBinding(containerID: container.id, letter: "P", volumeUUID: "right", volumeName: "Elements")
        let link = devices + "/p:"
        _ = DriveMapper.restoreBindings([binding], containers: [container], volumes: [.init(name: "Elements", path: root.path, uuid: "wrong")])
        XCTAssertFalse(fm.fileExists(atPath: link))
        try fm.createSymbolicLink(atPath: link, withDestinationPath: "/missing-other-drive")
        XCTAssertEqual(DriveMapper.restoreBindings([binding], containers: [container], volumes: [.init(name: "Elements", path: root.path, uuid: "right")]).count, 1)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link), "/missing-other-drive")
    }
}
