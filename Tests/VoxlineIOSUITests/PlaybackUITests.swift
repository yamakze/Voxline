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
        XCTAssertTrue(title.waitForExistence(timeout: 8))
        let expand = app.buttons.matching(NSPredicate(
            format: "identifier == %@ OR label CONTAINS[c] %@ OR label CONTAINS[c] %@",
            "Fullscreen Button", "full screen", "fullscreen"
        )).firstMatch
        for _ in 0..<2 {
            XCTAssertTrue(video.waitForExistence(timeout: 5))
            // AVKit installs controls asynchronously. Tapping during setup can hide them.
            for _ in 0..<2 {
                if expand.waitForExistence(timeout: 3) && expand.isHittable { break }
                video.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.3)).tap()
            }
            guard expand.waitForExistence(timeout: 5), expand.isHittable else {
                XCTFail("AVKit fullscreen control unavailable: \(app.buttons.debugDescription)")
                return
            }
            expand.tap()
            XCTAssertTrue(title.waitForNonExistence(timeout: 5))
            XCTAssertTrue(app.staticTexts["The harbour at dawn."].firstMatch.waitForExistence(timeout: 3))
            XCTAssertTrue(app.staticTexts["清晨的港口。"].firstMatch.exists)
            video.swipeDown()
            XCTAssertTrue(title.waitForExistence(timeout: 5))
        }
    }
}
