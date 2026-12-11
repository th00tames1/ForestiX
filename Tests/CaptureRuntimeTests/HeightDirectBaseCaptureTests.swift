import XCTest
import Models
import Sensors
#if canImport(UI)
@testable import UI
#else
@testable import CaptureRuntime
#endif

final class HeightDirectBaseCaptureTests: XCTestCase {
    @MainActor func testInitialHeightAnchorAndDBHShareFiveMeterUpperLimit() {
        XCTAssertEqual(HeightScanViewModel.anchorMaxRangeM, 5)
        XCTAssertEqual(HeightScanViewModel.anchorMaxRangeM, DBHEstimator.usableTapDepthM.upperBound)
    }

    @MainActor func testFirstTapAfterWalkCapturesBaseAndKeepsOriginalHeightMath() throws {
        let pitch = IMUPitchBuffer()
        let vm = HeightScanViewModel(calibration: .identity, pitchBuffer: pitch)
        vm.anchorHere(anchorPointWorld: .zero, standingPointWorld: .init(1, 0, 0))
        let id = vm.measurementId
        XCTAssertEqual(vm.state, .walking)
        // Five station pauses are part of the SAME walk, not five new origins.
        for station in 1...5 {
            vm.updateLiveHint(standingPointWorld:.init(Float(station),0,0))
            XCTAssertEqual(vm.measurementId,id)
            XCTAssertEqual(vm.state,.walking)
            XCTAssertEqual(vm.dhMeters,Float(station),accuracy:0.001)
        }
        pitch.append(timestamp: 10, pitchRad: -0.1)
        vm.captureBase(at: 10, standingPointWorld: .init(10, 0, 0))
        XCTAssertEqual(vm.state, .aimTopArmed)
        XCTAssertEqual(vm.measurementId, id)
        XCTAssertEqual(vm.dhMeters, 10, accuracy: 0.001)
        vm.captureTopDirect(alphaTopRad: 0.6)
        let height = try XCTUnwrap(vm.result).heightM
        XCTAssertEqual(height, 10 * (tan(Float(0.6)) - tan(Float(-0.1))), accuracy: 0.001)
    }
    @MainActor func testMissingAngleDoesNotConsumeWalkingTap() {
        let vm = HeightScanViewModel(calibration: .identity, pitchBuffer: IMUPitchBuffer())
        vm.anchorHere(anchorPointWorld: .zero, standingPointWorld: .init(1, 0, 0))
        vm.captureBase(at: 10, standingPointWorld: .init(10, 0, 0))
        XCTAssertEqual(vm.state, .walking)
        XCTAssertNotNil(vm.anchorFailureReason)
        XCTAssertNil(vm.result)
    }
    @MainActor func testProtocolRefusalStillPreventsBaseCapture() {
        let pitch = IMUPitchBuffer()
        let vm = HeightScanViewModel(calibration: .identity, pitchBuffer: pitch)
        vm.anchorHere(anchorPointWorld: .zero, standingPointWorld: .init(1, 0, 0))
        vm.fieldCapturePermission = { _, _ in "protocol mismatch" }
        pitch.append(timestamp: 10, pitchRad: -0.1)
        vm.captureBase(at: 10, standingPointWorld: .init(10, 0, 0))
        XCTAssertEqual(vm.state, .walking)
        XCTAssertNil(vm.result)
    }

    @MainActor func testRapidSecondShutterTapDoesNotCaptureTheNextHeightStage() throws {
        let pitch = IMUPitchBuffer()
        let vm = HeightScanViewModel(calibration: .identity, pitchBuffer: pitch)
        var now: TimeInterval = 100
        vm.handleShutterTap(clock: { now }) {
            vm.anchorHere(anchorPointWorld: .zero, standingPointWorld: .init(1, 0, 0))
            now += 0.6  // Simulate capture work delaying an already queued second tap.
        }
        XCTAssertEqual(vm.state, .walking)
        now += 0.10
        vm.handleShutterTap(clock: { now }) { XCTFail("A second tap cannot become the base sighting") }
        XCTAssertEqual(vm.state, .walking)

        now += 0.45
        pitch.append(timestamp: 10, pitchRad: -0.1)
        vm.handleShutterTap(clock: { now }) {
            vm.captureBase(at: 10, standingPointWorld: .init(10, 0, 0))
        }
        XCTAssertEqual(vm.state, .aimTopArmed)
        now += 0.12
        vm.handleShutterTap(clock: { now }) { vm.captureTopDirect(alphaTopRad: -0.1) }
        XCTAssertEqual(vm.state, .aimTopArmed)
        XCTAssertNil(vm.result)

        now += 0.45
        vm.handleShutterTap(clock: { now }) { vm.captureTopDirect(alphaTopRad: 0.6) }
        let height = try XCTUnwrap(vm.result).heightM
        XCTAssertEqual(height, 10 * (tan(Float(0.6)) - tan(Float(-0.1))), accuracy: 0.001)
    }

    @MainActor func testRefusedShutterTapCanRetryImmediatelyAndRetakeResetsGuard() {
        let pitch = IMUPitchBuffer()
        let vm = HeightScanViewModel(calibration: .identity, pitchBuffer: pitch)
        vm.anchorHere(anchorPointWorld: .zero, standingPointWorld: .init(1, 0, 0))

        vm.handleShutterTap(clock: { 100 }) {
            vm.captureBase(at: 10, standingPointWorld: .init(10, 0, 0))
        }
        XCTAssertEqual(vm.state, .walking)
        pitch.append(timestamp: 10, pitchRad: -0.1)
        vm.handleShutterTap(clock: { 100.05 }) {
            vm.captureBase(at: 10, standingPointWorld: .init(10, 0, 0))
        }
        XCTAssertEqual(vm.state, .aimTopArmed)

        vm.retake()
        vm.handleShutterTap(clock: { 100.1 }) {
            vm.anchorHere(anchorPointWorld: .zero, standingPointWorld: .init(1, 0, 0))
        }
        XCTAssertEqual(vm.state, .walking)
    }
}
