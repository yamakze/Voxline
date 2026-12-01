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

        // Verify the root tab bar or navigation chrome is interactive without crashing.
        let tabBar = app.tabBars.firstMatch
        if tabBar.waitForExistence(timeout: 5) {
            let buttons = tabBar.buttons.allElementsBoundByIndex
            for button in buttons where button.isHittable {
                button.tap()
                XCTAssertEqual(app.state, .runningForeground)
            }
        }
    }
}
