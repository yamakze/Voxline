import XCTest

final class PlaybackUITests: XCTestCase {
    @MainActor
    private func launchProofreading() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["VOXLINE_SCENE"] = "proofreading"
        app.launchEnvironment["VOXLINE_TEST_VIDEO"] = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("VoxlineMediaTests/Fixtures/multi-audio.mov").path
        app.launchArguments = ["-AppleLanguages", "(en)"]
        app.launch()
        XCTAssertTrue(app.navigationBars["Harbour"].waitForExistence(timeout: 8))
        return app
    }

    @MainActor
    func testSharedExportControlsAndRetranscriptionCancellation() {
        let app = launchProofreading()
        app.buttons["Media Actions"].tap()
        app.buttons["Export and Share"].tap()
        XCTAssertTrue(app.buttons["Export SRT Subtitles"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["Embed Subtitles"].isSelected)
        XCTAssertTrue(app.buttons["Export Video"].isEnabled)
        let timeline = app.sliders["Preview time"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["Update Preview"].isEnabled)
        app.buttons["Source"].firstMatch.tap()
        app.buttons["Burn In Subtitles"].tap()
        XCTAssertTrue(app.buttons["Update Preview"].isEnabled)
        app.switches["Enhance"].tap()
        XCTAssertTrue(app.buttons["No Subtitles"].isEnabled)
        XCTAssertTrue(timeline.exists)
        XCTAssertTrue(app.buttons["Burn In Subtitles"].isSelected)
        XCTAssertTrue(app.buttons["Source"].firstMatch.isSelected)
        XCTAssertTrue(app.buttons["Export SRT Subtitles"].isEnabled)
        app.buttons["Close"].tap()
        app.buttons["Media Actions"].tap()
        app.buttons["Transcribe Again"].tap()
        let warning = app.alerts["Transcribe this media again?"]
        XCTAssertTrue(warning.waitForExistence(timeout: 3))
        warning.buttons["Cancel"].tap()
        XCTAssertTrue(warning.waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["The harbour at dawn."].firstMatch.waitForExistence(timeout: 3))
    }

    @MainActor
    func testProofreadingSubtitlesSurviveFullScreenTransitions() {
        let app = launchProofreading()
        let title = app.navigationBars["Harbour"]
        let video = app.otherElements["Video"].firstMatch
        let expand = app.buttons["Fullscreen Button"]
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
