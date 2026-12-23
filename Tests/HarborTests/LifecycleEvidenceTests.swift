import Darwin
import Foundation
import XCTest
@testable import Harbor
@testable import HarborCore

final class LifecycleEvidenceTests: XCTestCase {
    func testStaleBirthOrWrongEngineCannotDispatchAWindowClose() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let container = ContainerRecord(name: "Fixture", wrapperPath: root.appendingPathComponent("Fixture.app").path)
        let engine = URL(fileURLWithPath: container.layout.wineRoot)
        let current = try XCTUnwrap(NativeProcessEvidence.resolvedExecutablePath(getpid()))
        let birth = try XCTUnwrap(NativeProcessEvidence.startTime(getpid()))
        let date = Date(timeIntervalSince1970: Double(birth.seconds) + Double(birth.microseconds) / 1_000_000)
        try FileManager.default.createDirectory(at: engine.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: engine, withDestinationURL: URL(fileURLWithPath: current).deletingLastPathComponent())
        for expected in [date.addingTimeInterval(-1), date] {
            if expected == date { try FileManager.default.removeItem(at: engine) }
            do {
                try await CatalogWindowCloser.request(container: container, executable: #"C:\Fixture.exe"#, hostPID: getpid(),
                                                      expectedStartedAt: expected)
                XCTFail("A different PID generation or engine must fail before driver dispatch")
            } catch {
                XCTAssertEqual(error.localizedDescription, "目标进程或主窗口已不存在，请刷新后重试。")
            }
        }
    }

    func testSteamExitRechecksBirthAndExecutableBeforeCreatingCommand() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let container = ContainerRecord(name: "Fixture", wrapperPath: root.appendingPathComponent("Fixture.app").path)
        let engine = URL(fileURLWithPath: container.layout.wineRoot)
        let steam = URL(fileURLWithPath: container.steamExecutable)
        let requests = root.appendingPathComponent("Requests")
        try FileManager.default.createDirectory(at: steam.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: steam)
        let process = try XCTUnwrap(RuntimeMaintenance.ProcessIdentity.read(getpid(), before: Date()))
        try FileManager.default.createSymbolicLink(at: engine, withDestinationURL: URL(fileURLWithPath: process.executable).deletingLastPathComponent())
        let birth = try XCTUnwrap(NativeProcessEvidence.startTime(getpid()))
        let date = Date(timeIntervalSince1970: Double(birth.seconds) + Double(birth.microseconds) / 1_000_000)
        for (start, path) in [(date.addingTimeInterval(-1), process.executable), (date, "/wrong-engine/loader")] {
            let client = SteamProcessIdentity(pid: getpid(), startedAt: start)
            XCTAssertThrowsError(try SteamExitProbe.clientCommand(in: container, client: client, action: .shutdown,
                                                                 expectedExecutable: path, requestID: UUID(), requests: requests))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: requests.path))
    }
}
