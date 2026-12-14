import XCTest

final class InteractionTests: XCTestCase {
    @MainActor
    func testOfflineNavigationAndPreferences() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        func tap(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertTrue(element.wait(for: \.isHittable, toEqual: true, timeout: 8), element.description, file: file, line: line)
            element.tap()
        }
        XCTAssertTrue(app.staticTexts["还没有主播"].waitForExistence(timeout: 8))
        tap(app.buttons["emptyAdd"])
        tap(app.buttons["添加"])
        XCTAssertTrue(app.staticTexts["请输入有效的授权直播链接"].waitForExistence(timeout:5))
        tap(app.buttons["关闭"])
        tap(app.buttons["通知"])
        XCTAssertTrue(app.staticTexts["没有通知"].waitForExistence(timeout: 5))
        tap(app.buttons["返回"])
        tap(app.tabBars.buttons["图库"])
        XCTAssertTrue(app.staticTexts["还没有录像"].waitForExistence(timeout: 5))
        tap(app.buttons["去添加主播"])
        tap(app.buttons["关闭"])
        let search = app.textFields["搜索主播"]
        tap(search)
        search.typeText("offline")
        XCTAssertTrue(app.staticTexts["没有找到“offline”"].waitForExistence(timeout: 5))
        search.typeText("\n")
        tap(app.buttons["清除"])
        XCTAssertTrue(app.staticTexts["还没有主播"].waitForExistence(timeout: 5))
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
        XCTAssertTrue(app.segmentedControls.buttons["关"].isSelected)
        tap(app.segmentedControls.buttons["通用"])
        let clock = app.switches["clockActivity"]
        tap(clock)
        let icon = app.buttons["计时图标"]
        XCTAssertTrue(icon.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(icon.value as? String, "已显示")
        icon.swipeLeft()
        XCTAssertTrue(app.staticTexts["计时样式预览 · 右滑或轻点显示图标"].waitForExistence(timeout: 3))
        XCTAssertEqual(icon.value as? String, "已隐藏")
        icon.swipeRight()
        XCTAssertTrue(app.staticTexts["计时样式预览 · 左滑或轻点隐藏图标"].waitForExistence(timeout: 3))
        XCTAssertEqual(icon.value as? String, "已显示")
        tap(icon)
        XCTAssertEqual(icon.value as? String, "已隐藏")
        tap(icon)
        XCTAssertEqual(icon.value as? String, "已显示")
        tap(clock)
        let mini = app.switches["小窗播放"]
        XCTAssertTrue(mini.waitForExistence(timeout: 5))
        XCTAssertEqual(mini.value as? String, "1")
        tap(mini)
        tap(app.segmentedControls.buttons["深色"])
        app.terminate()
        app.launch()
        tap(app.tabBars.buttons["设置"])
        XCTAssertTrue(automatic.waitForExistence(timeout: 5))
        XCTAssertEqual(automatic.value as? String, changed)
        XCTAssertTrue(app.segmentedControls.buttons["720p"].isSelected)
        tap(app.segmentedControls.buttons["存储"])
        XCTAssertTrue(app.segmentedControls.buttons["关"].isSelected)
        tap(app.segmentedControls.buttons["通用"])
        XCTAssertTrue(app.segmentedControls.buttons["深色"].isSelected)
        XCTAssertEqual(mini.value as? String, "0")
    }
}
