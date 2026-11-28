import Foundation
import HarborCore
import XCTest
@testable import Harbor

final class CatalogNavigationTests: XCTestCase {
    @MainActor
    private func makeModel() -> AppModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("HarborNavigation-" + UUID().uuidString)
        return AppModel(store: StateStore(root: root))
    }

    @MainActor
    func testProgrammaticNavigationReplacesSelectionAcrossSources() async {
        let appID = UUID()
        let firstGameID = UUID().uuidString + ":123"
        let secondGameID = UUID().uuidString + ":123"
        let model = makeModel()
        model.selectedCatalogID = .local(appID)

        model.navigate(.source(.steam), selecting: .steam(firstGameID))
        XCTAssertEqual(model.section, .source(.steam))
        XCTAssertEqual(model.selectedCatalogID, .steam(firstGameID))
        XCTAssertFalse(model.sourceSettingsVisible)

        model.navigate(.library, selecting: .steam(secondGameID))
        XCTAssertEqual(model.section, .library)
        XCTAssertEqual(model.selectedCatalogID, .steam(secondGameID))

        model.navigate(.source(.local), selecting: .local(appID))
        XCTAssertEqual(model.section, .source(.local))
        XCTAssertEqual(model.selectedCatalogID, .local(appID))
        XCTAssertFalse(model.sourceSettingsVisible)

        model.navigate(.source(.local))
        XCTAssertNil(model.selectedCatalogID)
    }

    @MainActor
    func testSettingsAndPlannedSourceRoutesClearSelection() async {
        let appID = UUID()
        let model = makeModel()
        model.selectedCatalogID = .local(appID)

        model.openSourceSettings(.local)
        XCTAssertEqual(model.section, .source(.local))
        XCTAssertTrue(model.sourceSettingsVisible)
        XCTAssertNil(model.selectedCatalogID)

        model.navigate(.source(.local), selecting: .local(appID))
        XCTAssertFalse(model.sourceSettingsVisible)
        XCTAssertEqual(model.selectedCatalogID, .local(appID))

        for source in [CatalogSource.epic, .gog] {
            model.navigate(.library, selecting: .local(appID))
            model.navigate(.source(source))
            XCTAssertEqual(model.section, .source(source))
            XCTAssertTrue(model.sourceSettingsVisible)
            XCTAssertNil(model.selectedCatalogID)
        }
    }

    func testSourceSidebarOrderAndLabels() {
        let sections = CatalogSource.allCases.map(AppSection.source)
        XCTAssertEqual(sections, [.source(.steam), .source(.local), .source(.epic), .source(.gog)])
        XCTAssertEqual(sections.map(\.title), ["Steam", "本地导入", "Epic Games", "GOG"])
        XCTAssertEqual(sections.map(\.symbol),
                       ["circle.hexagongrid.fill", "tray.and.arrow.down", "shield.lefthalf.filled", "square.grid.3x3.square"])
    }
}
