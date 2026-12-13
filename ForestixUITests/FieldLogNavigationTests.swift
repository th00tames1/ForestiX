import XCTest

final class FieldLogNavigationTests: XCTestCase {
    @MainActor func testMapLogSwitchesSourcesAndReturnsToMap() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-tc.regionPickerSeen", "YES", "-tc.mapMode", "measure"]
        app.launch()

        let log = app.buttons["mapHome.log"]
        XCTAssertTrue(log.waitForExistence(timeout: 30))
        log.tap()

        let quick = app.buttons["fieldLog.source.quick"]
        let cruise = app.buttons["fieldLog.source.cruise"]
        XCTAssertTrue(quick.waitForExistence(timeout: 10))
        XCTAssertTrue(cruise.exists)
        XCTAssertTrue(quick.isSelected)
        XCTAssertTrue(app.buttons["fieldLog.moreMenu"].exists)
        cruise.tap()
        XCTAssertTrue(cruise.isSelected)
        XCTAssertFalse(app.buttons["fieldLog.moreMenu"].exists)
        quick.tap()
        XCTAssertTrue(quick.isSelected)
        XCTAssertTrue(app.buttons["fieldLog.moreMenu"].exists)

        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(log.waitForExistence(timeout: 10))
        log.tap()
        XCTAssertTrue(quick.waitForExistence(timeout: 10))
        XCTAssertTrue(quick.isSelected)
    }
}
