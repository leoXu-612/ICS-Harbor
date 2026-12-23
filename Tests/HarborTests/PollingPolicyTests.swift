import XCTest
@testable import Harbor

final class PollingPolicyTests: XCTestCase {
    func testAdaptiveCadenceAndExplicitOverride() {
        for front in [true, false] {
            XCTAssertEqual(PollingPolicy.interval(foreground: front, pending: true, running: false, highFrequency: false), 2)
            XCTAssertEqual(PollingPolicy.interval(foreground: front, pending: false, running: false, highFrequency: true), 2)
        }
        XCTAssertEqual(PollingPolicy.interval(foreground: true, pending: false, running: true, highFrequency: false), 6)
        XCTAssertEqual(PollingPolicy.interval(foreground: true, pending: false, running: false, highFrequency: false), 18)
        XCTAssertEqual(PollingPolicy.interval(foreground: false, pending: false, running: true, highFrequency: false), 30)
        XCTAssertNil(PollingPolicy.interval(foreground: false, pending: false, running: false, highFrequency: false))
    }
}
