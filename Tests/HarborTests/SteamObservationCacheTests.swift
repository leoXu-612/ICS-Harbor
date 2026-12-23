import Foundation
import XCTest
@testable import Harbor

final class SteamObservationCacheTests: XCTestCase {
    private let modifiedAt = Date(timeIntervalSince1970: 1_700_000_000)
    private let online = "[2025-04-02 12:00:00] LogOnResponse() OK"
    private let offline = "[2025-04-02 12:00:00] LogOnResponse() 'X'"

    func testUnchangedMetadataReusesParsedConnectionAndEitherChangeInvalidatesIt() throws {
        try withFixture { root in
            let path = root.appendingPathComponent("connection_log.txt").path
            let cache = SteamObservationCache()
            try write(online + " ", at: path, modifiedAt: modifiedAt)
            XCTAssertEqual(cache.connection(at: path, since: .distantPast), .online)

            // Keep the inode and both fingerprint fields unchanged to detect a re-read deterministically.
            try write(offline, at: path, modifiedAt: modifiedAt)
            XCTAssertEqual(cache.connection(at: path, since: .distantPast), .online)
            try FileManager.default.setAttributes([.modificationDate: modifiedAt + 1], ofItemAtPath: path)
            XCTAssertEqual(cache.connection(at: path, since: .distantPast), .offline)

            try write(online + "  ", at: path, modifiedAt: modifiedAt + 1)
            XCTAssertEqual(cache.connection(at: path, since: .distantPast), .online)
            XCTAssertEqual(cache.connection(at: path, since: .distantFuture), .unknown)

            try FileManager.default.removeItem(atPath: path)
            XCTAssertEqual(cache.connection(at: path, since: .distantPast), .unknown)
        }
    }

    func testContentCacheDistinguishesBothAppAndCutoff() throws {
        try withFixture { root in
            let path = root.appendingPathComponent("content_log.txt").path
            let cache = SteamObservationCache()
            let failure = "[2025-04-02 12:00:00] AppID 42 Disk write failure"
            try write(failure, at: path, modifiedAt: modifiedAt)
            XCTAssertTrue(cache.hasDiskFailure(at: path, appID: "42", since: .distantPast))
            try write(failure.replacingOccurrences(of: "42", with: "43"), at: path, modifiedAt: modifiedAt)
            XCTAssertTrue(cache.hasDiskFailure(at: path, appID: "42", since: .distantPast))
            XCTAssertTrue(cache.hasDiskFailure(at: path, appID: "43", since: .distantPast))
            XCTAssertFalse(cache.hasDiskFailure(at: path, appID: "44", since: .distantPast))
            XCTAssertFalse(cache.hasDiskFailure(at: path, appID: "43", since: .distantFuture))
        }
    }

    func testManifestReusesParsedTransferAndRecordsNewModificationTime() throws {
        try withFixture { root in
            let path = root.appendingPathComponent("appmanifest_42.acf").path
            let cache = SteamObservationCache()
            let manifest = #""AppState" { "StateFlags" "6" "BytesToDownload" "900" "BytesDownloaded" "100" }"#
            try write(manifest, at: path, modifiedAt: modifiedAt)
            let initial = try XCTUnwrap(cache.transfer(at: path))
            XCTAssertEqual(initial.completed, 100)
            XCTAssertEqual(initial.total, 900)
            XCTAssertEqual(initial.recordedAt, modifiedAt)

            try write(manifest.replacingOccurrences(of: "100", with: "200"), at: path, modifiedAt: modifiedAt)
            XCTAssertEqual(cache.transfer(at: path), initial)
            try FileManager.default.setAttributes([.modificationDate: modifiedAt + 1], ofItemAtPath: path)
            let updated = try XCTUnwrap(cache.transfer(at: path))
            XCTAssertEqual(updated.completed, 200)
            XCTAssertEqual(updated.recordedAt, modifiedAt + 1)
        }
    }

    func testEvictsTheLeastRecentlyUsedEntryAtCapacity() throws {
        try withFixture { root in
            let cache = SteamObservationCache(capacity: 2)
            let paths = ["one", "two", "three"].map { root.appendingPathComponent($0).path }
            let (first, second, third) = (paths[0], paths[1], paths[2])
            for path in paths { try write(online + " ", at: path, modifiedAt: modifiedAt) }
            XCTAssertEqual(cache.connection(at: first, since: .distantPast), .online)
            XCTAssertEqual(cache.connection(at: second, since: .distantPast), .online)
            try write(offline, at: first, modifiedAt: modifiedAt)
            try write(offline, at: second, modifiedAt: modifiedAt)
            XCTAssertEqual(cache.connection(at: first, since: .distantPast), .online)
            XCTAssertEqual(cache.connection(at: third, since: .distantPast), .online)
            XCTAssertEqual(cache.connection(at: first, since: .distantPast), .online)
            XCTAssertEqual(cache.connection(at: second, since: .distantPast), .offline)
        }
    }

    private func withFixture(_ test: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try test(root)
    }

    private func write(_ text: String, at path: String, modifiedAt: Date) throws {
        if !FileManager.default.fileExists(atPath: path) {
            try Data().write(to: URL(fileURLWithPath: path))
        }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(text.utf8))
        try FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: path)
    }
}
