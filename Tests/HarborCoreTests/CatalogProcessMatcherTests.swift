import XCTest
@testable import HarborCore

final class CatalogProcessMatcherTests: XCTestCase {
    private var temp: URL!
    private var container: ContainerRecord!
    private var engine: String { container.wrapperPath + "/Contents/SharedSupport/wine/bin/wine64" }
    private let start = Date(timeIntervalSince1970: 1_700_000_000.654321)

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        container = ContainerRecord(name: "Fixture", wrapperPath: temp.appendingPathComponent("A.app").path)
        let dos = URL(fileURLWithPath: container.prefix + "/dosdevices")
        try FileManager.default.createDirectory(at: dos, withIntermediateDirectories: true)
        let drive = URL(fileURLWithPath: container.prefix + "/drive_c")
        try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: dos.appendingPathComponent("c:"), withDestinationURL: drive)
        try FileManager.default.createSymbolicLink(at: dos.appendingPathComponent("s:"), withDestinationURL: drive)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: temp) }

    private func app(_ filename: String = "Editor.exe") -> WindowsApplication {
        WindowsApplication(containerID: container.id, name: "Editor",
                           executablePath: container.prefix + "/drive_c/Tools/" + filename, workingDirectory: "/fixture")
    }

    private func game(_ root: String = "C:\\Steam", title: String = "The Game") -> GameRecord {
        GameRecord(containerID: container.id, appID: "123", name: title, libraryID: root, libraryWindowsPath: root,
                   installDirectory: container.prefix + "/drive_c/" + String(root.dropFirst(3)) + "/steamapps/common/The Game",
                   sizeOnDisk: 0, availability: .ready)
    }

    private func rows(_ commands: [String]) -> [ProcessEntry] {
        commands.enumerated().map { ProcessEntry(pid: Int32($0.offset + 20), command: $0.element) }
    }

    func testExternalWindowlessLocalRequiresExactAbsolutePathAndAcceptsDriveAliases() {
        let app = app("图形 Editor.exe")
        let matcher = CatalogProcessMatcher(games: [], applications: [app], containers: [container])
        let command = "S:/tools/图形 EDITOR.EXE"
        let result = matcher.match(rows([command, "图形 Editor.exe", "C:Tools/图形 Editor.exe", "C:/Other/图形 Editor.exe",
                                         "C:/Tools/图形 Editor.exe -open", "C:/Tools/../Tools/图形 Editor.exe"]),
                                   windowPIDs: [21, 22, 23, 24, 25]) { _ in (engine, start) }
        XCTAssertEqual(result[app.catalogKey], [CatalogLiveProcess(hostPID: 20, executable: command, startedAt: start, hasWindow: false)])
    }

    func testSteamDirectoryBoundaryHelpersAndUnconfirmedSidecar() {
        let g = game(), root = g.windowsGamePath!
        let matcher = CatalogProcessMatcher(games: [g], applications: [], containers: [container])
        let ignored = [root + "2/TheGame.exe", root + "/../TheGame.exe", root + "/TheGame.exe.bak", root + "/TheGame.dll",
                       root + "/UnityCrashHandler64.exe", root + "/CrashReportClient.exe", root + "/steamwebhelper.exe",
                       root + "/Launcher.exe", root + "/_CommonRedist/TheGame.exe"]
        let main = root + "/Binaries/Win64/TheGame-Win64-Shipping.exe"
        let result = matcher.match(rows([main] + ignored), windowPIDs: [21, 22, 23]) { _ in (engine, start) }
        XCTAssertEqual(result[g.id], [CatalogLiveProcess(hostPID: 20, executable: main, startedAt: start, hasWindow: false)])
        XCTAssertNil(matcher.match(rows(ignored), windowPIDs: []) { _ in (engine, start) }[g.id])
        // Neither a single PID nor window ownership proves that this is the game.
        XCTAssertEqual(matcher.match(rows([root + "/Telemetry.exe"]), windowPIDs: [20]) { _ in (engine, start) }[g.id], [])
    }

    func testMultipleInstancesRemainAmbiguousRegardlessOfWindows() {
        let a = app()
        let matcher = CatalogProcessMatcher(games: [], applications: [a], containers: [container])
        let matches = matcher.match(rows(["C:/Tools/Editor.exe", "S:/Tools/Editor.exe"]), windowPIDs: [21]) { pid in
            (engine, start.addingTimeInterval(Double(pid) / 1_000_000))
        }[a.catalogKey]
        XCTAssertEqual(matches?.map(\.hostPID), [20, 21])
        XCTAssertEqual(matches?.map(\.hasWindow), [false, true])
        XCTAssertNotEqual(matches?.first?.startedAt, matches?.last?.startedAt)
    }

    func testSharedEngineEvenWithNoSecondRowAndSiblingBoundary() throws {
        let a = app(), other = ContainerRecord(name: "B", wrapperPath: temp.path + "/B.app")
        let root = URL(fileURLWithPath: container.wrapperPath + "/Contents/SharedSupport/wine")
        let link = URL(fileURLWithPath: other.wrapperPath + "/Contents/SharedSupport/wine")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        let matcher = CatalogProcessMatcher(games: [], applications: [a], containers: [container, other])
        let ps = rows(["C:/Tools/Editor.exe"])
        XCTAssertEqual(matcher.match(ps, windowPIDs: [20]) { _ in (engine, start) }[a.catalogKey], [])
        XCTAssertNil(matcher.match(ps, windowPIDs: []) { _ in (root.path + "-other/bin/wine", start) }[a.catalogKey])
    }

    func testWrappersWithPrivateRootsButAHardLinkedLoaderCannotClaimEachOthersProcess() throws {
        let a = app(), other = ContainerRecord(name: "B", wrapperPath: temp.path + "/B.app")
        let first = URL(fileURLWithPath: engine)
        let second = URL(fileURLWithPath: other.wrapperPath + "/Contents/SharedSupport/wine/bin/wine64")
        for file in [first, second] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try Data().write(to: first)
        try FileManager.default.linkItem(at: first, to: second)
        let matcher = CatalogProcessMatcher(games: [], applications: [a], containers: [container, other])
        XCTAssertEqual(matcher.match(rows(["C:/Tools/Editor.exe"]), windowPIDs: []) { _ in (second.path, start) }[a.catalogKey], [])
    }

    func testConflictingCatalogRowsAndDuplicateInstallsNeverReturnSolePID() {
        let g = game(), duplicateInstall = game("C:\\Steam2")
        var a = app()
        a.executablePath = g.installDirectory! + "/TheGame.exe"
        let ps = rows([g.windowsGamePath! + "/TheGame.exe"])
        let overlapping = CatalogProcessMatcher(games: [g], applications: [a], containers: [container])
            .match(ps, windowPIDs: [20]) { _ in (engine, start) }
        XCTAssertEqual(overlapping[g.id], [])
        XCTAssertEqual(overlapping[a.catalogKey], [])
        let twoInstalls = CatalogProcessMatcher(games: [duplicateInstall, g], applications: [], containers: [container])
        XCTAssertEqual(twoInstalls.match(ps, windowPIDs: []) { _ in (engine, start) }[g.id], [])
        XCTAssertNil(twoInstalls.match([], windowPIDs: []) { _ in (engine, start) }[g.id])
    }

    func testUnverifiedPIDOverridesAnotherConfirmedCandidateAndMissingMappingIsNotIdle() {
        let a = app()
        var unmapped = app()
        unmapped.executablePath = "/no-such-drive/Unmapped.exe"
        let matcher = CatalogProcessMatcher(games: [], applications: [a, unmapped], containers: [container])
        let ps = rows(["C:/Tools/Editor.exe", "C:/Tools/Editor.exe"])
        let result = matcher.match(ps, windowPIDs: []) { $0 == 20 ? (engine, start) : nil }
        XCTAssertEqual(result[a.catalogKey], [])
        XCTAssertEqual(result[unmapped.catalogKey], [])
    }

    func testListingFailureIsDistinctFromAValidListWithNoMatches() throws {
        XCTAssertThrowsError(try CatalogProcessMatcher.parseProcessList(""))
        XCTAssertThrowsError(try CatalogProcessMatcher.parseProcessList("  12 /bin/sleep\nmalformed\n"))
        let entries = try CatalogProcessMatcher.parseProcessList("    0 kernel_task\n   12 C:\\Program Files\\工具.exe\n")
        XCTAssertEqual(entries.map(\.pid), [0, 12])
        XCTAssertEqual(entries.last?.command, "C:\\Program Files\\工具.exe")
        XCTAssertTrue(CatalogProcessMatcher(games: [], applications: [app()], containers: [container])
            .match(entries, windowPIDs: []) { _ in XCTFail("unrelated PID inspected"); return nil }.isEmpty)
    }
}
