import AppKit
import HarborCore
import SwiftUI
import XCTest
@testable import Harbor

final class MainWindowLayoutTests: XCTestCase {
    @MainActor
    func testLongLaunchMessagesKeepSplitViewInsideWindow() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel(store: StateStore(root: root), initialState: AppState())
        let message = "已修正 NieR 显示配置，使用主屏：Display。备份：/Users/test/Library/Application Support/Harbor/ConfigurationBackups/NieR-display-\(UUID())"
        model.notice = message
        var launch = LaunchProgress(containerID: UUID(), appID: "123", title: "Test")
        launch.fail(message, at: Date())
        model.launchProgress[launch.id] = launch
        model.focusedLaunchID = launch.id

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 560),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: ContentView(model: model))
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        func splitView(in view: NSView) -> NSSplitView? {
            if let split = view as? NSSplitView { return split }
            for child in view.subviews {
                if let split = splitView(in: child) { return split }
            }
            return nil
        }
        let split = try XCTUnwrap(splitView(in: host))
        XCTAssertEqual(split.bounds.height, host.bounds.height, accuracy: 1)
    }
}
