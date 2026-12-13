import Foundation
import XCTest
import Common
@testable import Sensors

final class RawExportStagingTests: XCTestCase {
    func testPreparingAnotherRawZIPDoesNotReplaceThePriorSaveSource() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("raw-save-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let manifest = root.appendingPathComponent("manifest.json")
        let original = Data(#"{"synthetic":true}"#.utf8)
        try original.write(to: manifest)
        try RawCaptureStore.$testingRootDirectory.withValue(root) {
            let first = try RawCaptureStore.exportZIPStreaming()
            defer { try? FileManager.default.removeItem(at: first) }
            let firstBytes = try Data(contentsOf: first)
            try Data([1, 2, 3]).write(to: root.appendingPathComponent("evidence.bin"))

            let second = try RawCaptureStore.exportZIPStreaming()
            defer { try? FileManager.default.removeItem(at: second) }
            XCTAssertNotEqual(first, second)
            XCTAssertEqual(try Data(contentsOf: first), firstBytes)
            XCTAssertEqual(try ZipReader.entries(in: firstBytes).map(\.name), ["raw-captures/manifest.json"])
            XCTAssertEqual(Set(try ZipReader.entries(in: Data(contentsOf: second)).map(\.name)),
                           ["raw-captures/manifest.json", "raw-captures/evidence.bin"])
            XCTAssertEqual(try Data(contentsOf: manifest), original)
        }
    }

    func testRawZIPRefusesAFileLinkOutsideTheCaptureFolder() throws {
        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.appendingPathComponent("raw-save-link-test-\(UUID().uuidString)")
        let raw = fixture.appendingPathComponent("raw", isDirectory: true)
        try fm.createDirectory(at: raw, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fixture) }
        let other = fixture.appendingPathComponent("outside.txt")
        let original = Data("synthetic external file".utf8)
        try original.write(to: other)
        try fm.createSymbolicLink(at: raw.appendingPathComponent("evidence.txt"), withDestinationURL: other)

        try RawCaptureStore.$testingRootDirectory.withValue(raw) {
            XCTAssertThrowsError(try RawCaptureStore.exportZIPStreaming())
        }
        XCTAssertEqual(try Data(contentsOf: other), original)
    }
}
