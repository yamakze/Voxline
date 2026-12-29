import XCTest

final class PlaybackUITests: XCTestCase {
    @MainActor
    func testProofreadingSubtitlesSurviveFullScreenTransitions() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VOXLINE_SCENE"] = "proofreading"
        app.launchEnvironment["VOXLINE_TEST_VIDEO"] = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("VoxlineMediaTests/Fixtures/multi-audio.mov").path
        app.launchArguments = ["-AppleLanguages", "(en)"]
        app.launch()
        let title = app.navigationBars["Harbour"]
        let video = app.otherElements["Video"].firstMatch
        let expand = app.buttons["Fullscreen Button"]
        XCTAssertTrue(title.waitForExistence(timeout: 8))
        for _ in 0..<2 {
            XCTAssertTrue(video.waitForExistence(timeout: 5))
            if !expand.exists {
                // Reveal controls away from the central play button on the one-second fixture.
                video.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.3)).tap()
            }
            XCTAssertTrue(expand.waitForExistence(timeout: 3))
            expand.tap()
            XCTAssertTrue(title.waitForNonExistence(timeout: 5))
            XCTAssertTrue(app.staticTexts["The harbour at dawn."].firstMatch.waitForExistence(timeout: 3))
            XCTAssertTrue(app.staticTexts["清晨的港口。"].firstMatch.exists)
            video.swipeDown()
            XCTAssertTrue(title.waitForExistence(timeout: 5))
        }
    }
}
