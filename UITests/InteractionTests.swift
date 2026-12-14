import XCTest

final class InteractionTests: XCTestCase {
    @MainActor
    func testOfflineNavigationAndPreferences() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        func tap(_ element: XCUIElement) {
            XCTAssertTrue(element.waitForExistence(timeout: 8), element.description)
            element.tap()
        }
        tap(app.buttons["添加主播"])
        tap(app.alerts.buttons["知道了"])
        tap(app.buttons["切换添加来源"])
        tap(app.buttons["多彩"])
        XCTAssertTrue(app.textFields["粘贴多彩 RTMP(S) 授权地址"].waitForExistence(timeout: 5))
        tap(app.buttons["通知"])
        XCTAssertTrue(app.staticTexts["暂无通知"].waitForExistence(timeout: 5))
        tap(app.buttons["返回"])
        tap(app.tabBars.buttons["图库"])
        XCTAssertTrue(app.staticTexts["这里还没有录像"].waitForExistence(timeout: 5))
        tap(app.tabBars.buttons["设置"])
        let automatic = app.switches["开播自动录制"]
        XCTAssertTrue(automatic.waitForExistence(timeout: 5))
        let original = automatic.value as? String
        XCTAssertNotNil(original)
        tap(automatic)
        let changed = automatic.value as? String
        XCTAssertNotEqual(original, changed)
        tap(app.segmentedControls.buttons["720p"])
        tap(app.segmentedControls.buttons["存储"])
        tap(app.segmentedControls.buttons["永久"])
        XCTAssertFalse(app.buttons["已选择永久保留"].isEnabled)
        tap(app.segmentedControls.buttons["通用"])
        tap(app.segmentedControls.buttons["深色"])
        app.terminate()
        app.launch()
        tap(app.tabBars.buttons["设置"])
        XCTAssertTrue(automatic.waitForExistence(timeout: 5))
        XCTAssertEqual(automatic.value as? String, changed)
        XCTAssertTrue(app.segmentedControls.buttons["720p"].isSelected)
        tap(app.segmentedControls.buttons["存储"])
        XCTAssertTrue(app.segmentedControls.buttons["永久"].isSelected)
        tap(app.segmentedControls.buttons["通用"])
        XCTAssertTrue(app.segmentedControls.buttons["深色"].isSelected)
    }
}
