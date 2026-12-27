import XCTest
@testable import Nexora

final class AppNavigationTests: XCTestCase {
    func testMainTabsAreExactlyTheSupportedNavigation() {
        XCTAssertEqual(
            AppTab.allCases,
            [.home, .muscuLog, .chill, .settings]
        )
        XCTAssertEqual(
            AppTab.allCases.map(\.title),
            ["Accueil", "MuscuLog", "Chill", "Réglages"]
        )
    }

    func testLegacyModulesAreNotMainTabs() {
        XCTAssertFalse(AppTab.allCases.contains { $0.title == "LogBook" })
        XCTAssertFalse(AppTab.allCases.contains { $0.title == "Repas" })
    }
}
