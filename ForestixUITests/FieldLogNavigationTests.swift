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

        let picker = app.segmentedControls["fieldLog.source"]
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        let quick = picker.buttons["Quick Measure"]
        let cruise = picker.buttons["Cruise Projects"]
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
