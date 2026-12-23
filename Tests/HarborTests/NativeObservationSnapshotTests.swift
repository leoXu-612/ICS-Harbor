import CoreGraphics
import Foundation
import XCTest
@testable import Harbor
@testable import HarborCore

final class NativeObservationSnapshotTests: XCTestCase {
    func testOneEnumerationServesLaunchCatalogAndSteamExitWithTheirOwnScopes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let container = ContainerRecord(name: "Fixture", wrapperPath: root.appendingPathComponent("Fixture.app").path)
        let executable = URL(fileURLWithPath: container.layout.wineRoot + "/bin/sleep")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.copyItem(atPath: "/bin/sleep", toPath: executable.path)
        let client = try runFixture(executable)
        defer { client.terminate(); client.waitUntilExit() }
        let gameProcess = try runFixture(executable)
        defer { gameProcess.terminate(); gameProcess.waitUntilExit() }

        let game = GameRecord(containerID: container.id, appID: "42", name: "Fixture", libraryID: "fixture",
                              libraryWindowsPath: #"C:\Games"#, installDirectory: root.appendingPathComponent("Fixture").path,
                              sizeOnDisk: 0, buildID: nil, availability: .ready, coverPath: nil, heroPath: nil)
        let entries = [
            ProcessEntry(pid: client.processIdentifier, command: WrapperLayout.windowsSteamExecutable),
            ProcessEntry(pid: gameProcess.processIdentifier, command: try XCTUnwrap(game.windowsGamePath) + #"\Fixture.exe"#),
            ProcessEntry(pid: 96, command: executable.path)
        ]
        let rows = [row(client.processIdentifier, onScreen: true),
                    row(gameProcess.processIdentifier, onScreen: false),
                    row(91, onScreen: true, width: 120), row(92, onScreen: true, height: 100),
                    row(93, onScreen: true, layer: 1), row(94, onScreen: nil), row(95, onScreen: true)]
        var processReads = 0
        var windowReads = 0
        let snapshot = try NativeObservationSnapshot.capture(readEntries: {
            processReads += 1
            return entries
        }, readWindowRows: { scope in
            windowReads += 1
            XCTAssertEqual(scope.options, [.optionAll, .excludeDesktopElements])
            return rows
        })
        let launch = try XCTUnwrap(LaunchProbe.sample(
            [container.id: LaunchProbeTarget(container: container, game: game, since: snapshot.sampledAt)],
            snapshot: snapshot
        )[container.id])
        let catalog = CatalogProcessProbe.snapshot(games: [game], applications: [], containers: [container], snapshot: snapshot)
        let steam = SteamExitProbe.clients(in: [container], containers: [container], snapshot: snapshot)

        XCTAssertEqual(processReads, 1)
        XCTAssertEqual(windowReads, 1)
        XCTAssertEqual(snapshot.allWindowPIDs, [client.processIdentifier, gameProcess.processIdentifier, 91, 92, 94, 95])
        XCTAssertEqual(snapshot.largeOnScreenWindowPIDs, [client.processIdentifier, 95])
        XCTAssertEqual(launch.visibleWindowPIDs, [client.processIdentifier])
        XCTAssertEqual(launch.gamePID, gameProcess.processIdentifier)
        XCTAssertEqual(launch.steamPID, client.processIdentifier)
        XCTAssertTrue(launch.runtimeRunning)
        let gameObservation = try XCTUnwrap(catalog[game.id]?.first)
        XCTAssertEqual(gameObservation.hostPID, gameProcess.processIdentifier)
        XCTAssertTrue(gameObservation.hasWindow)
        guard case .running(let identity)? = steam[container.id] else { return XCTFail("Expected the fixture Steam client") }
        XCTAssertEqual(identity.pid, client.processIdentifier)
        XCTAssertLessThan(identity.startedAt, snapshot.sampledAt)

        let olderSnapshot = NativeObservationSnapshot(sampledAt: identity.startedAt, entries: entries,
            largeOnScreenWindowPIDs: snapshot.largeOnScreenWindowPIDs, allWindowPIDs: snapshot.allWindowPIDs)
        XCTAssertEqual(SteamExitProbe.clients(in: [container], containers: [container], snapshot: olderSnapshot)[container.id],
                       .inconclusive)
        XCTAssertEqual(CatalogProcessProbe.snapshot(games: [game], applications: [], containers: [container],
                                                    snapshot: olderSnapshot)[game.id], [])

        let withoutWindows = try NativeObservationSnapshot.capture(readEntries: { entries }, readWindowRows: { _ in nil })
        XCTAssertTrue(ProcessProbe.isBusy(container, entries: withoutWindows.entries))
        XCTAssertEqual(SteamExitProbe.clients(in: [container], containers: [container], snapshot: withoutWindows), steam)
        let catalogWithoutWindows = CatalogProcessProbe.snapshot(games: [game], applications: [],
                                                                 containers: [container], snapshot: withoutWindows)
        XCTAssertEqual(catalogWithoutWindows[game.id]?.first?.hostPID, gameProcess.processIdentifier)
        XCTAssertEqual(catalogWithoutWindows[game.id]?.first?.hasWindow, false)
    }

    func testStrictProcessFailureThrowsAndMissingWindowMetadataIsEmpty() throws {
        enum FixtureError: Error { case processList }
        XCTAssertThrowsError(try NativeObservationSnapshot.capture(readEntries: { throw FixtureError.processList },
                                                                   readWindowRows: { _ in
            XCTFail("Window enumeration must be skipped after a failed process read")
            return []
        })) { XCTAssertEqual($0 as? FixtureError, .processList) }

        let entries = [ProcessEntry(pid: 42, command: "fixture")]
        let snapshot = try NativeObservationSnapshot.capture(readEntries: { entries }, readWindowRows: { _ in nil })
        XCTAssertEqual(snapshot.entries.map(\.pid), [42])
        XCTAssertTrue(snapshot.largeOnScreenWindowPIDs.isEmpty)
        XCTAssertTrue(snapshot.allWindowPIDs.isEmpty)
    }

    private func row(_ pid: Int32, onScreen: Bool?, width: Double = 400, height: Double = 300,
                     layer: Int = 0) -> [String: Any] {
        var row: [String: Any] = [kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer,
                                  kCGWindowBounds as String: ["Width": width, "Height": height]]
        row[kCGWindowIsOnscreen as String] = onScreen
        return row
    }

    private func runFixture(_ executable: URL) throws -> Process {
        let process = Process()
        process.executableURL = executable
        process.arguments = ["60"]
        try process.run()
        return process
    }
}
