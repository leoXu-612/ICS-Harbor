import CoreGraphics
import XCTest
@testable import Harbor

final class NativeWindowEvidenceTests: XCTestCase {
    func testWindowScopesUseDifferentOptionsAndSizeThresholds() {
        let layer = kCGWindowLayer as String
        let owner = kCGWindowOwnerPID as String
        let bounds = kCGWindowBounds as String
        func row(_ pid: Int32, layerNumber: Int = 0, width: Double = 121, height: Double = 101) -> [String: Any] {
            [layer: layerNumber, owner: pid, bounds: ["Width": width, "Height": height]]
        }

        let rows = [
            row(10), row(10), row(11, width: 120), row(12, height: 100),
            row(13, layerNumber: 1), [layer: 0, owner: Int32(14)], [layer: 0]
        ]
        XCTAssertEqual(NativeWindowEvidence.Scope.all.options, [.optionAll, .excludeDesktopElements])
        XCTAssertEqual(NativeWindowEvidence.Scope.largeOnScreen.options, [.optionOnScreenOnly, .excludeDesktopElements])
        XCTAssertEqual(NativeWindowEvidence.ownerPIDs(in: .all, rows: rows), [10, 11, 12, 14])
        XCTAssertEqual(NativeWindowEvidence.ownerPIDs(in: .largeOnScreen, rows: rows), [10])
        XCTAssertTrue(NativeWindowEvidence.ownerPIDs(in: .all, rows: []).isEmpty)
    }
}
