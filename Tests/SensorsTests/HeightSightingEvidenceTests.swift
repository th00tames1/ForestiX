import Foundation
import simd
import XCTest
@testable import Sensors

final class HeightSightingEvidenceTests: XCTestCase {
    private let k = simd_float3x3(columns: (.init(500, 0, 0), .init(1.25, 510, 0), .init(321, 239, 1)))
    private let jpeg = Data([0xff, 0xd8, 0xff, 0xd9])

    private func sighting(timestamp: Double, pixel: SIMD2<Double>, recorded: Bool = true) throws -> HeightReticleSighting {
        var pose = matrix_identity_float4x4
        pose.columns.3 = .init(4, 5, 6, 1)
        return try XCTUnwrap(HeightReticleSighting(timestamp: timestamp, cameraPoseWorld: pose,
            imagePixel: pixel, intrinsics: k, rawImageSize: recorded ? .init(640, 480) : nil))
    }

    func testGeometryDoesNotDependOnJPEGOrDepthAndDoesNotChangeSighting() throws {
        let shot = try sighting(timestamp: 12.25, pixel: .init(322.5, 235.5))
        let ordinary = try sighting(timestamp: 12.25, pixel: .init(322.5, 235.5), recorded: false)
        let evidence = try XCTUnwrap(shot.rawSighting)
        XCTAssertNil(ordinary.rawSighting)
        XCTAssertEqual(ordinary.elevationRad, shot.elevationRad)
        XCTAssertEqual(ordinary.markerAtHorizontalDistance(10), shot.markerAtHorizontalDistance(10))
        XCTAssertNil(shot.jpeg)
        XCTAssertNil(shot.depth)
        XCTAssertEqual(evidence.sourceFrameId, "ar_frame_time_bits:4028800000000000")
        XCTAssertEqual(evidence.cameraFrameSeconds, 12.25)
        XCTAssertEqual(evidence.coordinateSpace, "camera_pixels_native")
        XCTAssertEqual(evidence.imagePixel, [322.5, 235.5])
        XCTAssertEqual(evidence.imageWidth, 640)
        XCTAssertEqual(evidence.imageHeight, 480)
        XCTAssertEqual(evidence.intrinsics, [500, 0, 0, 1.25, 510, 0, 321, 239, 1])
        XCTAssertEqual(evidence.cameraPose, RawCaptureMatrix.flat(shot.cameraPoseWorld))

        // An unused nonfinite input must not break the live angle or write
        // a diagnostic that JSON cannot encode.
        var invalid = k
        invalid.columns.1.x = .nan
        let stillMeasured = try XCTUnwrap(HeightReticleSighting(timestamp: 12.25,
            cameraPoseWorld: shot.cameraPoseWorld, imagePixel: .init(322.5, 235.5),
            intrinsics: invalid, rawImageSize: .init(640, 480)))
        XCTAssertEqual(stillMeasured.elevationRad, ordinary.elevationRad)
        XCTAssertNil(stillMeasured.rawSighting)
    }

    func testWriterUsesArchivedImageRelationAndKeepsOriginalReplayPose() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("raw-height-sighting-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try RawCaptureStore.$testingRootDirectory.withValue(root) {
            let base = try sighting(timestamp: 12.25, pixel: .init(324, 290))
            let top = try sighting(timestamp: 13.5, pixel: .init(305, 120))
            let baseRaw = try XCTUnwrap(base.rawSighting)
            let topRaw = try XCTUnwrap(top.rawSighting)
            func image(for shot: RawHeightSighting) -> RawCapturedImage {
                .init(role: "reference", file: nil, width: shot.imageWidth, height: shot.imageHeight,
                      cameraFrameSeconds: shot.cameraFrameSeconds, imageSensorSeconds: nil,
                      timeSource: "synthetic", intrinsics: shot.intrinsics, cameraPose: shot.cameraPose,
                      viewToImage: nil, coordinateSpace: shot.coordinateSpace, sourceFrameId: shot.sourceFrameId)
            }
            let standing = SIMD3<Float>(10, 1.5, 0)
            let height = 10 * (tan(top.elevationRad) - tan(base.elevationRad))
            func write(baseImage: RawCapturedImage?, topImage: RawCapturedImage?, topJPEG: Data?) throws -> RawCaptureManifest {
                let id = UUID().uuidString
                let outcome = RawCaptureRecorder.recordHeight(id: id, anchorWorld: .zero,
                    anchorHitType: "estimatedPlane", anchorDistanceM: 1, anchorPose: matrix_identity_float4x4,
                    basePitchRad: base.elevationRad, baseStanding: standing, baseRotationPose: base.cameraPoseWorld,
                    topPitchRad: top.elevationRad, topPose: top.cameraPoseWorld, dHM: 10, poseSamples: [],
                    trackingDropped: false, calibration: .identity, context: .quick, gps: nil,
                    baseJPEG: jpeg, topJPEG: topJPEG, baseImageMetadata: baseImage, topImageMetadata: topImage,
                    captureEvidence: .init(measurementId: id, resultSeconds: 14,
                        displayedResult: .init(value: Double(height), sigma: nil, tier: nil, method: nil, valid: true)),
                    heightAngleSource: "view_center", baseSighting: baseRaw, topSighting: topRaw)
                guard case .saved = outcome else { throw XCTUnwrapFailure(outcome) }
                return try XCTUnwrap(RawCaptureStore.loadManifest(id: id))
            }
            let verified = try write(baseImage: image(for: baseRaw), topImage: image(for: baseRaw), topJPEG: jpeg)
            let h = try XCTUnwrap(verified.height)
            XCTAssertEqual(h.anchor.hitType, "estimatedPlane")
            XCTAssertEqual(h.base.sighting?.rgbFrameRelation, .same)
            XCTAssertEqual(h.top.sighting?.rgbFrameRelation, .different)
            XCTAssertEqual(h.base.cameraPose.suffix(4).map { $0 }, [10, 1.5, 0, 1])
            XCTAssertEqual(h.base.sighting?.cameraPose.suffix(4).map { $0 }, [4, 5, 6, 1])
            XCTAssertEqual(h.top.cameraPose, h.top.sighting?.cameraPose)
            XCTAssertEqual(h.base.pitchDeg, Double(base.elevationRad * 180 / .pi))
            XCTAssertEqual(h.top.pitchDeg, Double(top.elevationRad * 180 / .pi))
            XCTAssertEqual(verified.resultLive.frameCount, 0)
            XCTAssertEqual(verified.replaySelfcheck.status, "pass")
            XCTAssertEqual(try XCTUnwrap(RawCaptureReplay.rerunHeight(manifest: verified)).result.heightM, height, accuracy: 0.0001)

            let incomplete = try XCTUnwrap(write(baseImage: nil, topImage: image(for: topRaw), topJPEG: nil).height)
            XCTAssertEqual(incomplete.base.sighting?.rgbFrameRelation, .unverified)
            XCTAssertEqual(incomplete.top.sighting?.rgbFrameRelation, .unavailable)
            XCTAssertEqual(incomplete.top.sighting?.imagePixel, topRaw.imagePixel)

            // The existing evidence writer's alternate filename still counts
            // if it successfully writes the matching original bytes.
            let fallback = try RawCaptureEvidenceIO.attachImage(image(for: baseRaw), data: jpeg,
                file: nil, role: "base", directory: root)
            XCTAssertEqual(fallback?.file?.file, "image_base.jpg")
            XCTAssertEqual(baseRaw.comparingRecordedRGB(file: nil, evidence: fallback).rgbFrameRelation, .same)
        }
    }

    func testLegacyOrMalformedOptionalSightingDoesNotPoisonAimDecoder() throws {
        typealias Aim = RawCaptureManifest.HeightBundle.Aim
        let shot = try sighting(timestamp: 12.25, pixel: .init(323, 240))
        let aim = Aim(pitchDeg: 13, cameraPose: RawCaptureMatrix.flat(shot.cameraPoseWorld),
                      depthFile: "synthetic.bin", width: 2, height: 3, sighting: shot.rawSighting)
        let decoded = try JSONDecoder().decode(Aim.self, from: JSONEncoder().encode(aim))
        XCTAssertEqual(decoded.sighting, aim.sighting)
        var encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(aim)) as? [String: Any])
        let original = try XCTUnwrap(encoded.removeValue(forKey: "sighting") as? [String: Any])
        let legacy = try JSONDecoder().decode(Aim.self, from: JSONSerialization.data(withJSONObject: encoded))
        XCTAssertNil(legacy.sighting)
        XCTAssertEqual(legacy.pitchDeg, aim.pitchDeg)
        XCTAssertEqual(legacy.cameraPose, aim.cameraPose)
        XCTAssertEqual(legacy.depthFile, aim.depthFile)
        XCTAssertEqual(legacy.width, aim.width)
        for (key, unexpected): (String, Any) in [("rgb_frame_relation", "future"), ("image_pixel", [1])] {
            var changed = original
            changed[key] = unexpected
            encoded["sighting"] = changed
            let malformed = try JSONDecoder().decode(Aim.self, from: JSONSerialization.data(withJSONObject: encoded))
            XCTAssertNil(malformed.sighting)
            XCTAssertEqual(malformed.pitchDeg, aim.pitchDeg)
            XCTAssertEqual(malformed.cameraPose, aim.cameraPose)
        }
    }

    private struct XCTUnwrapFailure: Error, CustomStringConvertible {
        let description: String
        init(_ outcome: RawCaptureOutcome) { description = "Height evidence write failed: \(outcome)" }
    }
}
