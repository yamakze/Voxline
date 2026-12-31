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

        for (index, expectedNavTitles) in [(0, ["任务", "Tasks"]), (1, ["设置", "Settings"])] {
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

    @MainActor
    func testEmptyTranslationServiceListOpensEditor() {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)"]
        app.launch()
        app.tabBars.buttons["设置"].tap()
        app.buttons["翻译服务"].tap()
        let addService = app.buttons["添加翻译服务"]
        XCTAssertTrue(addService.waitForExistence(timeout: 5))
        let empty = XCTAttachment(screenshot: app.screenshot())
        empty.name = "Empty translation services"
        empty.lifetime = .keepAlways
        add(empty)
        addService.tap()
        XCTAssertTrue(app.navigationBars["添加翻译服务"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testResolverDetailsAndConfigurationLeaveSwitchUnchanged() {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)"]
        app.launch()
        app.tabBars.buttons["设置"].tap()
        app.buttons["媒体解析器"].tap()

        let toggle = app.switches["Direct URL"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        let original = toggle.value as? String
        XCTAssertNotNil(original)
        let details = app.buttons["解析器详情"].firstMatch
        details.tap()
        XCTAssertTrue(app.staticTexts["匹配域名：所有域名"].waitForExistence(timeout: 3))
        XCTAssertEqual(toggle.value as? String, original)
        details.tap()
        app.buttons["配置"].firstMatch.tap()
        let sheet = app.navigationBars["配置：Bilibili"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        sheet.buttons["取消"].tap()
        XCTAssertTrue(toggle.waitForExistence(timeout: 3))
        XCTAssertEqual(toggle.value as? String, original)
        XCTAssertFalse(app.buttons["复制脚本"].exists)
        app.staticTexts["Bilibili"].firstMatch.press(forDuration: 1)
        XCTAssertTrue(app.buttons["复制脚本"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["删除"].exists)
    }

    @MainActor
    func testInvalidScriptURLShowsErrorInImportSheet() {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXXL"]
        app.launch()
        let settings = app.tabBars.buttons["设置"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        settings.tap()
        app.buttons["媒体解析器"].tap()
        app.buttons["导入脚本"].tap()
        app.buttons["从链接导入脚本"].tap()
        let field = app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("file:///invalid.js")
        app.navigationBars["从链接导入解析器"].buttons["导入"].tap()
        let error = app.staticTexts["请输入有效的 HTTP 或 HTTPS 链接。"]
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertTrue(error.isHittable)
        XCTAssertTrue(field.exists)
    }

    @MainActor
    func testResourceActionsFollowTranscriptionProvider() {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXXL"]
        app.launch()
        let create = app.buttons["新建任务"]
        XCTAssertTrue(create.waitForExistence(timeout: 10))
        create.tap()
        app.segmentedControls.buttons["处理选项"].tap()
        let manage = app.buttons["管理模型"]
        XCTAssertTrue(manage.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["模型文件"].exists)
        let provider = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '转写方式'")).firstMatch
        let whisper = XCTAttachment(screenshot: app.screenshot())
        whisper.name = "WhisperKit resources"
        whisper.lifetime = .keepAlways
        add(whisper)
        provider.tap()
        app.buttons["TinyASR"].tap()
        let language = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '原文语言'")).firstMatch
        XCTAssertTrue(app.staticTexts["模型文件"].waitForNonExistence(timeout: 3))
        XCTAssertFalse(app.staticTexts["语言包"].exists)
        language.tap()
        app.buttons["阿尔巴尼亚语"].tap()
        XCTAssertTrue(app.staticTexts["语言包"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH '语言包' AND label ENDSWITH '下载'")).firstMatch.isHittable)
        let tiny = XCTAttachment(screenshot: app.screenshot())
        tiny.name = "TinyASR resources"
        tiny.lifetime = .keepAlways
        add(tiny)
        manage.tap()
        let models = app.navigationBars["模型管理"]
        XCTAssertTrue(models.waitForExistence(timeout: 5))
        for engine in ["TinyASR", "WhisperKit"] {
            let header = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", engine)).firstMatch
            XCTAssertTrue(header.waitForExistence(timeout: 3))
            header.tap()
            XCTAssertTrue(app.buttons["下载"].firstMatch.waitForExistence(timeout: 3))
            let expanded = XCTAttachment(screenshot: app.screenshot())
            expanded.name = "\(engine) models"
            expanded.lifetime = .keepAlways
            add(expanded)
            header.tap()
            XCTAssertTrue(app.buttons["下载"].firstMatch.waitForNonExistence(timeout: 3))
        }
        models.buttons["完成"].tap()
        XCTAssertTrue(provider.waitForExistence(timeout: 5))
        provider.tap()
        app.buttons["OpenAI"].tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label ENDSWITH '添加服务…'")).firstMatch.waitForExistence(timeout: 3))
        XCTAssertFalse(manage.exists)
    }

    @MainActor
    func testLinkImportDisclosesResolverOptionsAndReturnsToDraft() {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXXL"]
        app.launch()
        let create = app.buttons["新建任务"]
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["新建或导入任务"].exists, "Expected a clean UI test container")
        XCTAssertTrue(create.waitForExistence(timeout: 5))
        create.tap()
        let link = app.buttons["从链接导入"]
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        link.tap()
        let bar = app.navigationBars["从链接导入"]
        XCTAssertTrue(bar.waitForExistence(timeout: 5))
        let resolve = bar.buttons["解析"]
        XCTAssertTrue(resolve.exists)
        XCTAssertFalse(resolve.isEnabled)
        XCTAssertFalse(app.buttons["下载并导入"].exists)
        XCTAssertFalse(app.buttons["管理解析器"].exists)
        let closed = XCTAttachment(screenshot: app.screenshot())
        closed.name = "Link import"
        closed.lifetime = .keepAlways
        add(closed)
        app.buttons["高级选项"].tap()
        XCTAssertTrue(app.buttons["管理解析器"].waitForExistence(timeout: 3))
        let opened = XCTAttachment(screenshot: app.screenshot())
        opened.name = "Resolver options"
        opened.lifetime = .keepAlways
        add(opened)
        let field = app.textFields.firstMatch
        field.tap()
        field.typeText("https://example.invalid/video.mp4")
        XCTAssertTrue(resolve.isEnabled)
        bar.buttons["取消"].tap()
        XCTAssertTrue(link.waitForExistence(timeout: 3))
    }
}
