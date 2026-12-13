import XCTest
import Models
import Sensors
import simd
#if canImport(UI)
@testable import UI
#else
@testable import CaptureRuntime
#endif

func heightReticleTestFrame(_ angle: Double, timestamp: TimeInterval = 10,
                            position: SIMD3<Float> = .init(0, 0, 10)) -> HeightReticleSighting? {
    var pose = matrix_identity_float4x4
    pose.columns.3 = .init(position.x, position.y, position.z, 1)
    let intrinsics = simd_float3x3(columns: (.init(500, 0, 0), .init(0, 500, 0), .init(500, 500, 1)))
    return HeightReticleSighting(timestamp: timestamp, cameraPoseWorld: pose,
        imagePixel: .init(500, 500 - 500 * tan(angle)), intrinsics: intrinsics, trackedTrunk: .zero)
}

final class HeightDirectBaseCaptureTests: XCTestCase {
    @MainActor func testInitialHeightAnchorAndDBHShareFiveMeterUpperLimit() {
        XCTAssertEqual(HeightScanViewModel.anchorMaxRangeM, 5)
        XCTAssertEqual(HeightScanViewModel.anchorMaxRangeM, DBHEstimator.usableTapDepthM.upperBound)
    }

    @MainActor func testFirstTapAfterWalkCapturesBaseAndKeepsOriginalHeightMath() throws {
        let vm = HeightScanViewModel(calibration: .identity)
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
        let base = try XCTUnwrap(heightReticleTestFrame(-0.1))
        let top = try XCTUnwrap(heightReticleTestFrame(0.6, timestamp: 11, position: .init(0, 0.4, 11)))
        vm.captureBase(sighting: base)
        XCTAssertEqual(vm.state, .aimTopArmed)
        XCTAssertEqual(vm.measurementId, id)
        XCTAssertEqual(vm.dhMeters, 10, accuracy: 0.001)
        vm.captureTop(sighting: top)
        let height = try XCTUnwrap(vm.result).heightM
        XCTAssertEqual(height, 10 * (tan(Float(0.6)) - tan(Float(-0.1))), accuracy: 0.001)
        XCTAssertEqual(vm.alphaBaseSampleCount, 1)
        XCTAssertEqual(vm.alphaTopSampleCount, 1)
        XCTAssertEqual(vm.sceneMarkers.count, 3)
        let markers = vm.sceneMarkers.map(\.worldPosition)
        XCTAssertTrue(markers.contains { simd_distance($0, .init(0, 10 * tan(-0.1), 0)) < 0.001 })
        XCTAssertTrue(markers.contains { simd_distance($0, .init(0, 0.4 + 10 * tan(0.6), 1)) < 0.001 })
        XCTAssertGreaterThan(try XCTUnwrap(vm.aimDriftM), 1)
    }
    @MainActor func testMissingAngleDoesNotConsumeWalkingTap() {
        let vm = HeightScanViewModel(calibration: .identity)
        vm.anchorHere(anchorPointWorld: .zero, standingPointWorld: .init(1, 0, 0))
        vm.captureBase(sighting: nil)
        XCTAssertEqual(vm.state, .walking)
        XCTAssertNotNil(vm.anchorFailureReason)
        XCTAssertNil(vm.result)
    }
    @MainActor func testProtocolRefusalStillPreventsBaseCapture() {
        let vm = HeightScanViewModel(calibration: .identity)
        vm.anchorHere(anchorPointWorld: .zero, standingPointWorld: .init(1, 0, 0))
        vm.fieldCapturePermission = { _, _ in "protocol mismatch" }
        vm.captureBase(sighting: heightReticleTestFrame(-0.1))
        XCTAssertEqual(vm.state, .walking)
        XCTAssertNil(vm.result)
    }

    @MainActor func testRapidSecondShutterTapDoesNotCaptureTheNextHeightStage() throws {
        let vm = HeightScanViewModel(calibration: .identity)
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
        vm.handleShutterTap(clock: { now }) {
            vm.captureBase(sighting: heightReticleTestFrame(-0.1))
        }
        XCTAssertEqual(vm.state, .aimTopArmed)
        now += 0.12
        vm.handleShutterTap(clock: { now }) { vm.captureTop(sighting: heightReticleTestFrame(-0.1)) }
        XCTAssertEqual(vm.state, .aimTopArmed)
        XCTAssertNil(vm.result)

        now += 0.45
        vm.handleShutterTap(clock: { now }) { vm.captureTop(sighting: heightReticleTestFrame(0.6)) }
        let height = try XCTUnwrap(vm.result).heightM
        XCTAssertEqual(height, 10 * (tan(Float(0.6)) - tan(Float(-0.1))), accuracy: 0.001)
    }

    @MainActor func testRefusedShutterTapCanRetryImmediatelyAndRetakeResetsGuard() {
        let vm = HeightScanViewModel(calibration: .identity)
        vm.anchorHere(anchorPointWorld: .zero, standingPointWorld: .init(1, 0, 0))

        vm.handleShutterTap(clock: { 100 }) {
            vm.captureBase(sighting: nil)
        }
        XCTAssertEqual(vm.state, .walking)
        vm.handleShutterTap(clock: { 100.05 }) {
            vm.captureBase(sighting: heightReticleTestFrame(-0.1))
        }
        XCTAssertEqual(vm.state, .aimTopArmed)

        vm.retake()
        vm.handleShutterTap(clock: { 100.1 }) {
            vm.anchorHere(anchorPointWorld: .zero, standingPointWorld: .init(1, 0, 0))
        }
        XCTAssertEqual(vm.state, .walking)
    }
}
