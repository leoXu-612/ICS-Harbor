import XCTest
@testable import HarborCore

final class ProcessProbeTests: XCTestCase {
    func testProcessListParsingKeepsStrictAndBestEffortPolicies() throws {
        let command = "C:\\Program Files\\工具.exe"
        let mixed = "  0 kernel_task\nmalformed\n  12 \(command)  \n"
        let recovered = ProcessProbe.parseBestEffortEntries(mixed)
        XCTAssertEqual(recovered.map(\.pid), [0, 12])
        XCTAssertEqual(recovered.last?.command, command)
        XCTAssertThrowsError(try CatalogProcessMatcher.parseProcessList(mixed))
        XCTAssertThrowsError(try CatalogProcessMatcher.parseProcessList("-1 /bin/ps\n"))

        let tabSeparated = "  12\t\(command)  \n"
        XCTAssertEqual(try CatalogProcessMatcher.parseProcessList(tabSeparated).first?.command, command + "  ")
        XCTAssertTrue(ProcessProbe.parseBestEffortEntries(tabSeparated).isEmpty)
    }
}
