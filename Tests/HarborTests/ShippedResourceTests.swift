import Foundation
import XCTest
@testable import Harbor

final class ShippedResourceTests: XCTestCase {
    private func fixture() throws -> URL {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".app")
        addTeardownBlock { try FileManager.default.removeItem(at: app) }
        let contents = app.appendingPathComponent("Contents")
        let macOS = contents.appendingPathComponent("MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try Data().write(to: macOS.appendingPathComponent("Driver"))
        let plist = ["CFBundleExecutable": "Driver", "CFBundlePackageType": "APPL", "CFBundleIdentifier": "test.harbor.fixture"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        return app
    }

    private func placeResources(in directory: URL) throws {
        let resources = directory.appendingPathComponent("Harbor_Harbor.bundle/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        for resource in ShippedResource.allCases {
            try Data(resource.rawValue.utf8).write(to: resources.appendingPathComponent(resource.rawValue))
        }
    }

    func testInstalledBundleWinsEvenWhenDriverHasASiblingCopy() throws {
        let app = try fixture()
        let root = app.appendingPathComponent("Contents/Resources")
        try placeResources(in: root)
        try placeResources(in: app.appendingPathComponent("Contents/MacOS"))
        let bundle = try XCTUnwrap(Bundle(url: app))
        for resource in ShippedResource.allCases {
            let url = try XCTUnwrap(resource.url(in: bundle))
            XCTAssertTrue(url.path.hasPrefix(root.path + "/"))
            XCTAssertEqual(try Data(contentsOf: url), Data(resource.rawValue.utf8))
        }
    }

    func testOnlyWindowCloserUsesStandaloneDriverLayout() throws {
        let app = try fixture()
        try placeResources(in: app.appendingPathComponent("Contents/MacOS"))
        let bundle = try XCTUnwrap(Bundle(url: app))
        XCTAssertNotNil(ShippedResource.windowCloser.url(in: bundle))
        XCTAssertNil(ShippedResource.bootstrap.url(in: bundle))
        XCTAssertNil(ShippedResource.steamLibraryPrewarm.url(in: bundle))
        XCTAssertNil(ShippedResource.displayProbe.url(in: bundle))
    }
}
