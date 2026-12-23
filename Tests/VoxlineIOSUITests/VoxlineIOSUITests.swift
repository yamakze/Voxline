import XCTest

final class VoxlineIOSUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testAppLaunchesAndNavigatesRootTabs() throws {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))

        let tabBar = app.tabBars.firstMatch
        XCTAssertTrue(tabBar.waitForExistence(timeout: 5), "Root TabView should render a tab bar")

        let buttons = tabBar.buttons.allElementsBoundByIndex
        XCTAssertGreaterThanOrEqual(buttons.count, 2, "Expected Tasks and Settings tabs")

        for (index, expectedNavTitles) in [(0, ["任务", "Task"]), (1, ["设置", "Settings"])] {
            let button = buttons[index]
            XCTAssertTrue(button.waitForExistence(timeout: 3) && button.isHittable, "Tab \(index) must be hittable")
            button.tap()
            XCTAssertTrue(button.isSelected, "Tab \(index) must become selected after tapping")

            let navPredicate = NSPredicate(format: "identifier IN %@ OR label IN %@", expectedNavTitles, expectedNavTitles)
            let navBar = app.navigationBars.matching(navPredicate).firstMatch
            XCTAssertTrue(navBar.waitForExistence(timeout: 5), "Expected navigation bar \(expectedNavTitles) after tapping tab \(index)")
            XCTAssertEqual(app.state, .runningForeground)
        }

        let titles = ["存储管理", "Storage Management"]
        let storage = NSPredicate(format: "identifier IN %@ OR label IN %@", titles, titles)
        let link = app.buttons.matching(storage).firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        link.tap()
        let storageBar = app.navigationBars.matching(storage).firstMatch
        XCTAssertTrue(storageBar.waitForExistence(timeout: 5))
        storageBar.buttons.firstMatch.tap()
        XCTAssertTrue(link.waitForExistence(timeout: 5))
    }
}
