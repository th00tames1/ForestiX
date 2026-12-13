import Common
import XCTest

final class MeasurementExitActionTests: XCTestCase {
    func testLeaveWithoutPromptBeforeAResultOrAfterARejectedNonMeasurement() {
        XCTAssertEqual(MeasurementExitAction(isBusy: false, hasUnsavedResult: false), .leave)
    }

    func testConfirmDiscardWhenAValidResultCanStillBeSaved() {
        XCTAssertEqual(MeasurementExitAction(isBusy: false, hasUnsavedResult: true), .confirmDiscard)
    }

    func testWaitForAnInFlightSaveRegardlessOfResultVisibility() {
        XCTAssertEqual(MeasurementExitAction(isBusy: true, hasUnsavedResult: false), .waitForSave)
        XCTAssertEqual(MeasurementExitAction(isBusy: true, hasUnsavedResult: true), .waitForSave)
    }
}
