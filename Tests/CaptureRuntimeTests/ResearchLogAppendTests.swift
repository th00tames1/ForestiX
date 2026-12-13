import XCTest
#if canImport(UI)
@testable import UI
#else
@testable import CaptureRuntime
#endif

final class ResearchLogAppendTests: XCTestCase {
    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("forestix-research-csv-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root.appendingPathComponent("synthetic.csv")
    }

    func testAppendsMultilineNotesWithoutChangingSchemaOrEarlierBytes() throws {
        let file = try fixture()
        let log = ResearchLog(fileURL: file)
        log.record(["tree_id": "synthetic", "measure_type": "height", "measured_value": "12"])
        let first = try XCTUnwrap(log.snapshotRecords())
        let original = try Data(contentsOf: file)
        let note = "first, line\nsecond \"line\""
        log.record(["tree_id": "synthetic", "measure_type": "height", "measured_value": "13", "note": note])

        let records = try XCTUnwrap(log.snapshotRecords())
        XCTAssertEqual(records.first, ResearchLog.columns)
        XCTAssertEqual(Array(records.prefix(2)), first)
        XCTAssertEqual(records.count, 3)
        XCTAssertEqual(records.last?[try XCTUnwrap(ResearchLog.columns.firstIndex(of: "note"))], note)
        XCTAssertEqual(records.last?[try XCTUnwrap(ResearchLog.columns.firstIndex(of: "repeat"))], "2")
        XCTAssertEqual(try Data(contentsOf: file).prefix(original.count), original)
    }

    func testIncompleteExistingTailIsKeptByteForByteWhenAppendIsRefused() throws {
        let file = try fixture()
        let log = ResearchLog(fileURL: file)
        let original = Data((ResearchLog.columns.joined(separator: ",") + "\nexisting,\"interrupted").utf8)
        try original.write(to: file)
        log.record(["tree_id": "synthetic", "measure_type": "height", "measured_value": "12"])
        _ = log.snapshotRecords() // serialize behind the queued append
        XCTAssertEqual(try Data(contentsOf: file), original)
    }
}
