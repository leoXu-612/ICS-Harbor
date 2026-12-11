import Darwin
import Foundation
import XCTest
@testable import Harbor

final class StorageMaintenanceTests: XCTestCase {
    private let fs = FileManager.default
    private let day: TimeInterval = 24 * 60 * 60

    private func fixture() throws -> URL {
        // Foundation can spell the macOS temporary directory through the /var symlink.
        let physicalPath = try XCTUnwrap(realpath(fs.temporaryDirectory.path, nil))
        defer { free(physicalPath) }
        let root = URL(fileURLWithPath: String(cString: physicalPath)).appendingPathComponent(UUID().uuidString)
        try fs.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    @discardableResult
    private func write(_ path: String, in root: URL, modified: Date? = nil, content: String = "old") throws -> URL {
        let url = root.appendingPathComponent(path)
        try fs.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
        if let modified { try setModified(modified, on: url) }
        return url
    }

    private func setModified(_ date: Date, on url: URL) throws {
        try fs.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    private func assertExists(_ path: String, in root: URL, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(fs.fileExists(atPath: root.appendingPathComponent(path).path), path, file: file, line: line)
    }

    func testStartupKeepsLatestFortyAndEveryRecentRecord() async throws {
        let root = try fixture()
        let cutoff = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) + 60)
        for index in 0..<42 {
            try write("Logs/\(index).log", in: root, modified: cutoff.addingTimeInterval(-30 * day + Double(index)))
        }
        for index in 0..<44 {
            try write("LaunchRequests/\(index).cmd", in: root, modified: cutoff.addingTimeInterval(-day))
        }
        try write("LaunchRequests/boundary.cmd", in: root, modified: cutoff.addingTimeInterval(-14 * day))
        try write("LaunchRequests/expired.cmd", in: root, modified: cutoff.addingTimeInterval(-14 * day - 1))

        let removed = try await StorageMaintenance(root: root).retainOnStartup(protecting: .init(), before: cutoff)

        XCTAssertEqual(removed, [.logs: 2, .launchRequests: 1])
        for index in 2..<42 { assertExists("Logs/\(index).log", in: root) }
        for index in 0..<44 { assertExists("LaunchRequests/\(index).cmd", in: root) }
        assertExists("LaunchRequests/boundary.cmd", in: root)
        XCTAssertFalse(fs.fileExists(atPath: root.appendingPathComponent("LaunchRequests/expired.cmd").path))
    }

    func testStartupProtectsTaskIDsAndGeneratedRequestNames() async throws {
        let root = try fixture()
        let taskID = UUID()
        let steam = UUID().uuidString + ".vbs"
        let activeBundle = "Display-" + UUID().uuidString
        let expiredBundle = "Display-" + UUID().uuidString
        let old = Date().addingTimeInterval(-40 * day)
        let recent = Date().addingTimeInterval(-day)
        for index in 0..<40 {
            try write("Logs/\(index).log", in: root, modified: recent)
            try write("LaunchRequests/\(index).cmd", in: root, modified: recent)
        }
        let retained = ["Logs/\(taskID.uuidString.lowercased()).log", "LaunchRequests/\(taskID).cmd",
                        "LaunchRequests/\(taskID).vbs", "LaunchRequests/\(taskID).exit",
                        "LaunchRequests/\(steam)", "LaunchRequests/\(activeBundle)/request.vbs"]
        for path in retained { try write(path, in: root, modified: old) }
        try write("Logs/expired.log", in: root, modified: old)
        try write("LaunchRequests/\(expiredBundle)/request.vbs", in: root, modified: old)
        let protected = try write("Containers/keep", in: root, modified: old)
        let linkedBundle = root.appendingPathComponent("LaunchRequests/Display-" + UUID().uuidString)
        try setModified(old, on: protected.deletingLastPathComponent())
        try fs.createSymbolicLink(at: linkedBundle, withDestinationURL: protected.deletingLastPathComponent())
        for bundle in [activeBundle, expiredBundle] {
            try setModified(old, on: root.appendingPathComponent("LaunchRequests/\(bundle)"))
        }

        let protection = StorageMaintenance.Protection(taskIDs: [taskID], requestNames: [steam, activeBundle])
        let removed = try await StorageMaintenance(root: root).retainOnStartup(protecting: protection)

        XCTAssertEqual(removed, [.logs: 1, .launchRequests: 1])
        for path in retained { assertExists(path, in: root) }
        assertExists("Containers/keep", in: root)
        XCTAssertNoThrow(try fs.destinationOfSymbolicLink(atPath: linkedBundle.path))
        XCTAssertFalse(fs.fileExists(atPath: root.appendingPathComponent("LaunchRequests/\(expiredBundle)").path))
    }

    func testStartupUsesRecentChildModificationForDisplayBundles() async throws {
        let root = try fixture()
        let old = Date().addingTimeInterval(-40 * day)
        let bundle = "LaunchRequests/Display-" + UUID().uuidString
        try write(bundle + "/request.vbs", in: root, modified: old)
        try write(bundle + "/report.json", in: root, modified: Date().addingTimeInterval(-2 * day))
        try setModified(old, on: root.appendingPathComponent(bundle))
        for index in 0..<40 {
            try write("LaunchRequests/\(index).cmd", in: root, modified: Date().addingTimeInterval(-day))
        }

        let removed = try await StorageMaintenance(root: root).retainOnStartup(protecting: .init())

        XCTAssertEqual(removed, [.logs: 0, .launchRequests: 0])
        assertExists(bundle + "/request.vbs", in: root)
        assertExists(bundle + "/report.json", in: root)
    }

    func testSizeAndClearWorkOnlyWithinTheFourAllowlistedDirectories() async throws {
        let root = try fixture()
        let service = StorageMaintenance(root: root)
        let protected = ["state.json", "Containers/keep", "Backups/keep", "ConfigurationBackups/keep", "Other/keep"]
        for path in protected { try write(path, in: root) }

        for directory in StorageMaintenance.Directory.allCases {
            let missingSize = try await service.size(of: directory)
            XCTAssertEqual(missingSize, 0)
            try write("\(directory.rawValue)/nested/file", in: root, content: "12345")
            try write("\(directory.rawValue)/.hidden", in: root)
            let populatedSize = try await service.size(of: directory)
            XCTAssertEqual(populatedSize, 8)
            let removed = try await service.clear(directory, protecting: .init())
            XCTAssertEqual(removed, 2)
            XCTAssertEqual(try fs.contentsOfDirectory(atPath: root.appendingPathComponent(directory.rawValue).path), [])
        }
        for path in protected { assertExists(path, in: root) }
    }

    func testSymlinkAndHardLinkBoundaries() async throws {
        let root = try fixture()
        let service = StorageMaintenance(root: root)
        let target = try write("Containers/keep", in: root)
        try write("Cache/nested/eligible", in: root)
        try write("Cache/nested/Backups/keep", in: root)
        let logsLink = root.appendingPathComponent("Logs")
        let nestedLink = root.appendingPathComponent("Cache/nested/link")
        let danglingLink = root.appendingPathComponent("Cache/dangling")
        try fs.createSymbolicLink(at: logsLink, withDestinationURL: target.deletingLastPathComponent())
        try fs.createSymbolicLink(at: nestedLink, withDestinationURL: target.deletingLastPathComponent())
        try fs.createSymbolicLink(at: danglingLink, withDestinationURL: root.appendingPathComponent("missing"))
        try fs.linkItem(at: target, to: root.appendingPathComponent("Cache/hardlink"))

        let logsSize = try await service.size(of: .logs)
        let cacheSize = try await service.size(of: .cache)
        let logsRemoved = try await service.clear(.logs, protecting: .init())
        let cacheRemoved = try await service.clear(.cache, protecting: .init())
        XCTAssertEqual(logsSize, 0)
        XCTAssertEqual(cacheSize, 3)
        XCTAssertEqual(logsRemoved, 0)
        XCTAssertEqual(cacheRemoved, 1)
        for link in [logsLink, nestedLink, danglingLink] {
            XCTAssertNoThrow(try fs.destinationOfSymbolicLink(atPath: link.path))
        }
        for path in ["Containers/keep", "Cache/hardlink", "Cache/nested/Backups/keep"] { assertExists(path, in: root) }

        let linkedRoot = root.appendingPathComponent("Alias")
        try fs.createSymbolicLink(at: linkedRoot, withDestinationURL: root)
        do {
            _ = try await StorageMaintenance(root: linkedRoot).clear(.cache, protecting: .init())
            XCTFail("A symlink cannot serve as the Harbor root")
        } catch let error as POSIXError {
            XCTAssertTrue(error.code == .ELOOP || error.code == .ENOTDIR)
        }
    }

    func testClearKeepsActiveAndNewlyWrittenFilesEvenWithBackdatedModificationTimes() async throws {
        let root = try fixture()
        let old = Date().addingTimeInterval(-30 * day)
        let expired = try write("LaunchRequests/old.vbs", in: root, modified: old)
        let rewritten = try write("LaunchRequests/changed.vbs", in: root, modified: old)
        let active = try write("LaunchRequests/active.vbs", in: root, modified: old)
        try await Task.sleep(for: .milliseconds(5))
        let cutoff = Date()
        try await Task.sleep(for: .milliseconds(5))
        try Data("new".utf8).write(to: rewritten)
        try setModified(old, on: rewritten)
        let created = try write("LaunchRequests/new.vbs", in: root, modified: old)

        let service = StorageMaintenance(root: root)
        let removed = try await service.clear(.launchRequests, protecting: .init(requestNames: [active.lastPathComponent]), before: cutoff)

        XCTAssertEqual(removed, 1)
        XCTAssertFalse(fs.fileExists(atPath: expired.path))
        XCTAssertEqual(try Data(contentsOf: rewritten), Data("new".utf8))
        XCTAssertTrue(fs.fileExists(atPath: created.path))
        XCTAssertTrue(fs.fileExists(atPath: active.path))
    }

    func testCacheClearRefusesWhileAnyConsumerHoldsALease() async throws {
        let root = try fixture()
        let service = StorageMaintenance(root: root)
        try write("Cache/provision.tar", in: root)
        var first: StorageMaintenance.CacheUse? = try service.acquireCacheUse()
        var second: StorageMaintenance.CacheUse? = try service.acquireCacheUse()
        XCTAssertNotNil(first)
        first = nil
        do {
            _ = try await service.clear(.cache, protecting: .init())
            XCTFail("Clear must refuse while a cache consumer holds a lease")
        } catch StorageMaintenance.CacheError.inUse {
            assertExists("Cache/provision.tar", in: root)
        }
        XCTAssertNotNil(second)
        second = nil

        let removed = try await service.clear(.cache, protecting: .init())
        XCTAssertEqual(removed, 1)
    }
}
