import Darwin
import Foundation
import HarborCore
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

    private func shaderContainer(in root: URL, name: String = "Fixture", withPrefix: Bool = true) throws -> ContainerRecord {
        let container = ContainerRecord(name: name, wrapperPath: root.appendingPathComponent(name + ".app").path)
        if withPrefix { try fs.createDirectory(atPath: container.prefix, withIntermediateDirectories: true) }
        return container
    }

    private func shaderDB(for container: ContainerRecord, using storage: StorageMaintenance) async throws -> URL {
        let prepared = try await storage.prepareShaderCache(for: container.id)
        defer { withExtendedLifetime(prepared.lease) {} }
        let db = prepared.directory.appendingPathComponent("shaders_fixture.db")
        try Data("fixture cache".utf8).write(to: db)
        return db
    }

    func testPrepareShaderCacheCreatesPrivateStablePerContainerPaths() async throws {
        let root = try fixture()
        let storage = StorageMaintenance(root: root)
        let id = UUID()
        async let first = storage.prepareShaderCache(for: id)
        async let repeated = storage.prepareShaderCache(for: id)
        let (one, two) = try await (first, repeated)
        let otherID = UUID()
        let other = try await storage.prepareShaderCache(for: otherID)
        let shaderRoot = root.appendingPathComponent("Cache/DXMTShaders", isDirectory: true)

        XCTAssertEqual(one.directory, shaderRoot.appendingPathComponent(id.uuidString, isDirectory: true))
        XCTAssertEqual(two.directory, one.directory)
        XCTAssertEqual(other.directory, shaderRoot.appendingPathComponent(otherID.uuidString, isDirectory: true))
        for directory in [shaderRoot, one.directory, other.directory] {
            var info = stat()
            XCTAssertEqual(lstat(directory.path, &info), 0)
            XCTAssertEqual(info.st_mode & S_IFMT, S_IFDIR)
            XCTAssertEqual(info.st_mode & 0o7777, 0o700)
            XCTAssertEqual(info.st_uid, geteuid())
        }
    }

    func testPrepareShaderCacheRejectsSymlinksAtEveryDirectoryBoundary() async throws {
        let id = UUID()
        for boundary in ["Harbor", "Harbor/Nested", "Harbor/Nested/Cache", "Harbor/Nested/Cache/DXMTShaders",
                         "Harbor/Nested/Cache/DXMTShaders/\(id.uuidString)"] {
            let fixture = try fixture()
            let link = fixture.appendingPathComponent(boundary)
            let target = fixture.appendingPathComponent("Outside", isDirectory: true)
            try write("Outside/Nested/keep", in: fixture)
            let parent = link.deletingLastPathComponent()
            try fs.createDirectory(at: parent, withIntermediateDirectories: true)
            if parent.lastPathComponent == "DXMTShaders" {
                try fs.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
            }
            try fs.createSymbolicLink(at: link, withDestinationURL: target)
            let storage = StorageMaintenance(root: fixture.appendingPathComponent("Harbor/Nested"))

            do {
                _ = try await storage.prepareShaderCache(for: id)
                XCTFail("Accepted shader cache through \(boundary)")
            } catch StorageMaintenance.CacheError.unsafeShaderCache {
                // A link below the opened Harbor root.
            } catch let error as POSIXError {
                XCTAssertTrue(error.code == .ELOOP || error.code == .ENOTDIR)
            }
            XCTAssertEqual(try fs.contentsOfDirectory(atPath: target.path), ["Nested"])
            XCTAssertEqual(try fs.contentsOfDirectory(atPath: target.appendingPathComponent("Nested").path), ["keep"])
            XCTAssertNoThrow(try fs.destinationOfSymbolicLink(atPath: link.path))
        }
    }

    func testUnsafeShaderDatabaseAndSidecarsPreventPreparationAndClear() async throws {
        let root = try fixture()
        let container = try shaderContainer(in: root)
        let storage = StorageMaintenance(root: root, requireIdle: { _, _ in })
        let db = try await shaderDB(for: container, using: storage)
        let outside = try write("Outside/keep", in: root)
        let journal = db.deletingLastPathComponent().appendingPathComponent(db.lastPathComponent + "-wal")

        for hardLink in [false, true] {
            if hardLink {
                try fs.linkItem(at: outside, to: journal)
            } else {
                try fs.createSymbolicLink(at: journal, withDestinationURL: outside)
            }
            do {
                _ = try await storage.prepareShaderCache(for: container.id)
                XCTFail("Accepted a linked shader database sidecar")
            } catch StorageMaintenance.CacheError.unsafeShaderCache {}
            let removed = try await storage.clear(.cache, protecting: .init(containers: [container]),
                                                  before: Date().addingTimeInterval(1))
            XCTAssertEqual(removed, 0)
            XCTAssertTrue(fs.fileExists(atPath: db.path))
            XCTAssertTrue(fs.fileExists(atPath: journal.path))
            XCTAssertEqual(try Data(contentsOf: outside), Data("old".utf8))
            try fs.removeItem(at: journal)
        }

        try fs.setAttributes([.posixPermissions: 0o755], ofItemAtPath: db.deletingLastPathComponent().path)
        do {
            _ = try await storage.prepareShaderCache(for: container.id)
            XCTFail("Accepted a shader cache with non-private permissions")
        } catch StorageMaintenance.CacheError.unsafeShaderCache {}
        XCTAssertTrue(fs.fileExists(atPath: db.path))
    }

    func testShaderCacheLeaseBlocksClearUntilReleased() async throws {
        let root = try fixture()
        let container = try shaderContainer(in: root)
        let storage = StorageMaintenance(root: root, requireIdle: { _, _ in })
        var prepared: (directory: URL, lease: StorageMaintenance.CacheUse)? =
            try await storage.prepareShaderCache(for: container.id)
        let directory = try XCTUnwrap(prepared?.directory)
        let db = directory.appendingPathComponent("shaders_fixture.db")
        try Data("fixture cache".utf8).write(to: db)
        let protection = StorageMaintenance.Protection(containers: [container])
        let cutoff = Date().addingTimeInterval(1)

        do {
            _ = try await storage.clear(.cache, protecting: protection, before: cutoff)
            XCTFail("Clear must refuse while prepare's lease is held")
        } catch StorageMaintenance.CacheError.inUse {
            XCTAssertTrue(fs.fileExists(atPath: db.path))
        }
        withExtendedLifetime(prepared) {}
        prepared = nil
        let removed = try await storage.clear(.cache, protecting: protection, before: cutoff)
        XCTAssertEqual(removed, 1)
        XCTAssertFalse(fs.fileExists(atPath: directory.path))
    }

    func testShaderCacheClearExcludesConcurrentPrepareDuringIdleCheck() async throws {
        let root = try fixture()
        let container = try shaderContainer(in: root)
        let checkingIdle = expectation(description: "clear reached the fresh idle check")
        let allowRemoval = DispatchSemaphore(value: 0)
        let storage = StorageMaintenance(root: root) { _, _ in
            checkingIdle.fulfill()
            guard allowRemoval.wait(timeout: .now() + 5) == .success else {
                throw HarborError.unavailable("Fixture idle check timed out")
            }
        }
        let db = try await shaderDB(for: container, using: storage)
        let cutoff = Date().addingTimeInterval(1)
        async let clearing = storage.clear(.cache, protecting: .init(containers: [container]), before: cutoff)
        await fulfillment(of: [checkingIdle], timeout: 5)
        do {
            _ = try await storage.prepareShaderCache(for: container.id)
            XCTFail("Prepare must refuse while a clear owns the cache")
        } catch StorageMaintenance.CacheError.clearing {}
        allowRemoval.signal()
        let removed = try await clearing
        XCTAssertEqual(removed, 1)
        XCTAssertFalse(fs.fileExists(atPath: db.path))
        let prepared = try await storage.prepareShaderCache(for: container.id)
        XCTAssertEqual(prepared.directory.path, db.deletingLastPathComponent().path)
    }

    func testShaderCacheClearPreservesWorkingLiveAndUnverifiedContainersAfterRestart() async throws {
        let root = try fixture()
        let idle = try shaderContainer(in: root, name: "Idle")
        let working = try shaderContainer(in: root, name: "Working")
        let live = try shaderContainer(in: root, name: "Live")
        let unverified = try shaderContainer(in: root, name: "Unverified")
        let offline = try shaderContainer(in: root, name: "Offline", withPrefix: false)
        let unregistered = try shaderContainer(in: root, name: "Unregistered")
        let initialStorage = StorageMaintenance(root: root)
        let removedDB = try await shaderDB(for: idle, using: initialStorage)
        var preserved: [URL] = []
        for container in [working, live, unverified, offline, unregistered] {
            preserved.append(try await shaderDB(for: container, using: initialStorage))
        }
        let ordinary = try write("Cache/component.tar", in: root)
        let engine = URL(fileURLWithPath: live.layout.wineRoot, isDirectory: true)
        try fs.createDirectory(at: engine, withIntermediateDirectories: true)
        let executable = engine.appendingPathComponent("wine64")
        try fs.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: executable)
        // Sign the disposable executable so macOS permits native process sampling.
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", executable.path]
        try sign.run()
        sign.waitUntilExit()
        XCTAssertEqual(sign.terminationStatus, 0)
        let child = Process()
        child.executableURL = executable
        child.arguments = ["15"]
        try child.run()
        defer {
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
        }
        let identity = try XCTUnwrap(RuntimeMaintenance.ProcessIdentity.read(child.processIdentifier, before: Date()))
        XCTAssertEqual(identity.executable, executable.resolvingSymlinksInPath().standardizedFileURL.path)

        let restartedStorage = StorageMaintenance(root: root) { container, message in
            switch container.id {
            case idle.id: return
            case live.id: try RuntimeMaintenance.requireIdle(container, message: message)
            case unverified.id: throw HarborError.unavailable("Incomplete process evidence")
            default: XCTFail("Should preserve \(container.name) before probing for runtime activity")
            }
        }
        let protection = StorageMaintenance.Protection(containers: [idle, working, live, unverified, offline],
                                                       workingContainerIDs: [working.id])

        let removed = try await restartedStorage.clear(.cache, protecting: protection, before: Date().addingTimeInterval(1))
        XCTAssertEqual(removed, 2)
        XCTAssertFalse(fs.fileExists(atPath: ordinary.path))
        XCTAssertFalse(fs.fileExists(atPath: removedDB.path))
        for db in preserved { XCTAssertTrue(fs.fileExists(atPath: db.path), db.path) }
        XCTAssertTrue(child.isRunning)
    }
}
