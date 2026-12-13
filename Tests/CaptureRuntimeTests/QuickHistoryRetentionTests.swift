import XCTest
import Foundation
import Models
#if canImport(UI)
@testable import UI
#else
@testable import CaptureRuntime
#endif

final class QuickHistoryRetentionTests: XCTestCase {
    func testMapSelectionKeepsExactPlotEvenWhenAnotherPlotIsActive() {
        let plotA = UUID(), plotB = UUID()
        let selected = QuickTreeKey(plotID: plotA, number: 7)
        let other = QuickTreeKey(plotID: plotB, number: 7)
        XCTAssertNotEqual(selected.rowID, other.rowID)
        XCTAssertEqual(QuickTreeKey.captureTarget(scopedTo: selected, nextNumber: 10, activePlotID: plotB), selected)
        XCTAssertEqual(QuickTreeKey.captureTarget(scopedTo: nil, nextNumber: 10, activePlotID: plotB),
                       QuickTreeKey(plotID: plotB, number: 10))
        let legacySelection = QuickTreeKey(plotID: nil, number: 7)
        XCTAssertEqual(QuickTreeKey.captureTarget(scopedTo: legacySelection, nextNumber: 10, activePlotID: plotB), legacySelection)
    }

    func testMapAndLogPreferDbhPositionOverNewerHeightWithoutChangingEitherReading() {
        let plot = UUID(), time = Date(timeIntervalSince1970: 1_760_000_000)
        let height = QuickMeasureEntry(kind: .height, value: 20, sigma: nil, confidenceRaw: "green", method: "test",
            createdAt: time.addingTimeInterval(10), treeNumber: 7, plotID: plot, latitude: 44, longitude: -122)
        let dbh = QuickMeasureEntry(kind: .dbh, value: 30, sigma: nil, confidenceRaw: "green", method: "test",
            createdAt: time, treeNumber: 7, plotID: plot, latitude: 45, longitude: -123)
        XCTAssertEqual(QuickMeasureEntry.preferredTreePosition(in: [height, dbh]), dbh)
        let noFix = dbh.settingPosition(latitude: nil, longitude: nil)
        XCTAssertEqual(QuickMeasureEntry.preferredTreePosition(in: [height, noFix]), height)
        XCTAssertNil(QuickMeasureEntry.preferredTreePosition(in: [noFix]))
    }

    func testRemeasurePrefillsOnlyTheReadingBeingReplaced() {
        let dbh = QuickMeasureEntry(kind: .dbh, value: 28, sigma: nil, confidenceRaw: "green", method: "test",
            damageCodes: ["legacy-code", "scar"], note: "DBH note")
        let height = QuickMeasureEntry(kind: .height, value: 20, sigma: nil, confidenceRaw: "green", method: "test",
            damageCodes: ["broken top"], note: "Height note")
        let dbhDraft = QuickRemeasureDetails(reading: dbh, kind: .dbh)
        XCTAssertEqual(dbhDraft.note, "DBH note")
        XCTAssertEqual(dbhDraft.damageCodes, ["legacy-code", "scar"])
        let heightDraft = QuickRemeasureDetails(reading: height, kind: .height)
        XCTAssertEqual(heightDraft.note, "Height note")
        XCTAssertEqual(heightDraft.damageCodes, ["broken top"])
        for draft in [QuickRemeasureDetails(reading: dbh, kind: .height), QuickRemeasureDetails(reading: nil, kind: .dbh)] {
            XCTAssertNil(draft.note)
            XCTAssertEqual(draft.damageCodes, [])
        }
    }

    private func fixture() throws -> (URL,UserDefaults,URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("forestix-retain-"+UUID().uuidString)
        try FileManager.default.createDirectory(at: root,withIntermediateDirectories: true)
        let suite = "forestix-retain-"+UUID().uuidString,ud = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { try? FileManager.default.removeItem(at: root); ud.removePersistentDomain(forName: suite) }
        return (root,ud,root.appendingPathComponent("quick.jsonl"))
    }
    private func reading(_ number: Int,id: UUID = UUID()) throws -> QuickMeasureEntry {
        try QuickMeasureEntry(id: id,kind: .dbh,value: 25+Double(number)/1000,sigma: 1,confidenceRaw: "green",method: "manualVisual",
            treeNumber: number,treeName: "00\(number)",plotID: UUID(uuidString: "00000000-0000-4000-8000-000000000007"),note: "synthetic,\n🌲",truth: 26.5).identifyingMeasurement()
    }
    @MainActor func testMapSpeciesEditPersistsAcrossReadingsButNotAcrossPlots() throws {
        let (_, ud, url) = try fixture()
        let history = QuickMeasureHistory(defaults: ud, capacity: 2, sidecarURL: url)
        let plotID = UUID(), otherPlot = UUID()
        let time = Date(timeIntervalSince1970: 1_760_000_000)
        let dbh = try QuickMeasureEntry(kind: .dbh, value: 38.125, sigma: 1.25, confidenceRaw: "yellow", method: "lidarChordSilhouette",
            createdAt: time, treeNumber: 7, treeName: "Synthetic 7", plotID: plotID,
            speciesCode: "DF", note: "DBH note", latitude: 44, longitude: -123, photoPath: "synthetic.jpg", truth: 38).identifyingMeasurement()
        let height = try QuickMeasureEntry(kind: .height, value: 23.45, sigma: 0.8, confidenceRaw: "yellow", method: "vioWalkoffTangent",
            createdAt: time.addingTimeInterval(10), treeNumber: 7, plotID: plotID,
            speciesCode: "DF", note: "Height note", truth: 24).identifyingMeasurement()
        let neighbour = try QuickMeasureEntry(kind: .height, value: 22, sigma: 0.9, confidenceRaw: "yellow", method: "vioWalkoffTangent",
            createdAt: time.addingTimeInterval(20), treeNumber: 7, plotID: otherPlot, speciesCode: "WH").identifyingMeasurement()
        for reading in [dbh, height, neighbour] { try history.saveCapturedReading(reading) }
        XCTAssertEqual(history.speciesCode(forTreeOf: dbh), "DF")

        try history.saveTreeReadingEdit(dbh, typedValue: nil, note: dbh.note, changeSpecies: true, speciesCode: "GF")

        let reopened = QuickMeasureHistory(defaults: ud, capacity: 2, sidecarURL: url)
        XCTAssertEqual(reopened.entries, [neighbour, height.settingDetails(speciesCode: "GF", note: height.note),
                                          dbh.settingDetails(speciesCode: "GF", note: dbh.note)])
        XCTAssertEqual(reopened.speciesCode(forTreeOf: dbh), "GF")
        XCTAssertEqual(reopened.speciesCode(forTreeOf: neighbour), "WH")
    }

    @MainActor func testMapNoteOnlyEditDoesNotPropagateExistingSpeciesConflict() throws {
        let (_, ud, url) = try fixture()
        let history = QuickMeasureHistory(defaults: ud, sidecarURL: url)
        let dbh = try reading(7).settingDetails(speciesCode: "GF", note: "old")
        let height = try QuickMeasureEntry.typed(kind: .height, value: 16, treeNumber: 7, plotID: dbh.plotID,
            speciesCode: "DF").identifyingMeasurement()
        for entry in [dbh, height] { try history.saveCapturedReading(entry) }
        try history.saveTreeReadingEdit(dbh, typedValue: nil, note: "new", changeSpecies: false, speciesCode: "DF")
        let reopened = QuickMeasureHistory(defaults: ud, sidecarURL: url)
        XCTAssertEqual(reopened.entries.first { $0.id == dbh.id }, dbh.settingDetails(speciesCode: "GF", note: "new"))
        XCTAssertEqual(reopened.entries.first { $0.id == height.id }, height)
    }
    @MainActor func test1001CapturedRowsSurviveSmallCacheThresholdReopenAndReplacementRewrite() throws {
        let (_,ud,url) = try fixture(); let h = QuickMeasureHistory(defaults: ud,capacity: 3,sidecarURL: url)
        var originals: [QuickMeasureEntry] = []
        for i in 1...1001 { let row = try reading(i); originals.append(row); try h.saveCapturedReading(row) }
        XCTAssertEqual(h.entries.count,1001); XCTAssertTrue(h.isNearCapacity)
        XCTAssertEqual(try FieldQuickResultProofReader.entries(url: url).count,1001)
        let cache = try JSONDecoder().decode([QuickMeasureEntry].self,from: XCTUnwrap(ud.data(forKey: QuickMeasureHistory.Keys.entries)))
        XCTAssertEqual(cache.count,3)
        let reopened = QuickMeasureHistory(defaults: ud,capacity: 3,sidecarURL: url)
        XCTAssertEqual(Set(reopened.entries.map(\.id)),Set(originals.map(\.id)))
        let replacement = try reading(1)
        let plan = try reopened.captureReplacementSnapshots(replacement,replacing: true)
        XCTAssertEqual(plan.count,1)
        let old = try JSONDecoder().decode(QuickMeasureEntry.self,from: Data(plan[0].payloadJSON.utf8))
        XCTAssertEqual(old,originals[0]); XCTAssertEqual(old.truth,26.5)
        XCTAssertEqual(try reopened.saveCapturedReading(replacement,replacing: true,expectedReplacements: plan),[originals[0].id])
        let all = try FieldQuickResultProofReader.entries(url: url)
        XCTAssertEqual(all.count,1001)
        for original in originals.dropFirst() { XCTAssertEqual(all.first { $0.id == original.id },original) }
    }
    @MainActor func testLegacyAppendAndReplaceAlsoRetainUnrelatedRowsBeyondThreshold() throws {
        let (_,ud,url) = try fixture(); let h = QuickMeasureHistory(defaults: ud,capacity: 2,sidecarURL: url)
        let rows = try (1...8).map { try reading($0) }; rows.forEach(h.append)
        XCTAssertEqual(h.entries.count,8)
        h.replaceReading(try reading(1))
        XCTAssertEqual(h.entries.count,8)
        let reopened = QuickMeasureHistory(defaults: ud,capacity: 2,sidecarURL: url)
        for old in rows.dropFirst() { XCTAssertEqual(reopened.entries.first { $0.id == old.id },old) }
    }
    @MainActor func testReplacementCASRejectsIndependentMetadataEditWithoutChangingJournal() throws {
        let (_,ud,url) = try fixture(); let h = QuickMeasureHistory(defaults: ud,capacity: 2,sidecarURL: url)
        let old = try reading(7),new = try reading(7); try h.saveCapturedReading(old)
        let plan = try h.captureReplacementSnapshots(new,replacing: true)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String:Any]); fields["note"] = "independent edit"
        let edited = try JSONDecoder().decode(QuickMeasureEntry.self,from: JSONSerialization.data(withJSONObject: fields)); h.update(edited)
        let bytes = try Data(contentsOf: url)
        XCTAssertThrowsError(try h.saveCapturedReading(new,replacing: true,expectedReplacements: plan))
        XCTAssertEqual(try Data(contentsOf: url),bytes); XCTAssertEqual(h.entries,[edited])
    }
    @MainActor func testFieldLogDeletionRemovesOnlyConfirmedReadingsAfterReopen() throws {
        let (_, ud, url) = try fixture()
        let history = QuickMeasureHistory(defaults: ud, capacity: 1, sidecarURL: url)
        let dbh = try reading(7)
        let height = QuickMeasureEntry.typed(kind: .height, value: 16, treeNumber: 7, plotID: dbh.plotID)
        let otherTree = try reading(8)
        for entry in [dbh, height, otherTree] { try history.saveCapturedReading(entry) }
        try history.deleteFieldLogReadings([dbh, height])
        XCTAssertEqual(history.entries.map(\.id), [otherTree.id])
        XCTAssertEqual(QuickMeasureHistory(defaults: ud, capacity: 1, sidecarURL: url).entries.map(\.id), [otherTree.id])
        try history.deleteFieldLogReadings(history.entries)
        XCTAssertTrue(QuickMeasureHistory(defaults: ud, capacity: 1, sidecarURL: url).entries.isEmpty)
    }

    @MainActor func testFieldLogDeletionWithStaleSelectionLeavesJournalUntouched() throws {
        let (_, ud, url) = try fixture()
        let history = QuickMeasureHistory(defaults: ud, capacity: 2, sidecarURL: url)
        let dbh = try reading(7), other = try reading(8)
        try history.saveCapturedReading(dbh); try history.saveCapturedReading(other)
        history.delete(id: other.id)
        let bytes = try Data(contentsOf: url)
        XCTAssertThrowsError(try history.deleteFieldLogReadings([dbh, other]))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertEqual(history.entries.map(\.id), [dbh.id])
    }

    @MainActor func testFieldLogDeletionDoesNotDropAnUnrelatedReadingAfterAJournalWriteFailure() throws {
        let (_, ud, url) = try fixture()
        let history = QuickMeasureHistory(defaults: ud, capacity: 2, sidecarURL: url)
        let selected = try reading(7), other = try reading(8)
        try history.saveCapturedReading(selected)
        let existingJournal = try Data(contentsOf: url)
        history.append(other)
        // Model a legacy best-effort append whose cache write succeeded but whose journal write didn't.
        try existingJournal.write(to: url, options: .atomic)
        XCTAssertThrowsError(try history.deleteFieldLogReadings([selected]))
        XCTAssertEqual(try Data(contentsOf: url), existingJournal)
        XCTAssertEqual(Set(history.entries.map(\.id)), [selected.id, other.id])
    }

    @MainActor func testStartupRecoversThreeTornReplacementsWithoutTimeOrValueMatching() async throws {
        let (root,ud,url) = try fixture(),h = QuickMeasureHistory(defaults: ud,capacity: 2,sidecarURL: url)
        let field = root.appendingPathComponent("field"),a = FieldStudyArchive(root: field)
        var c = FieldStudyConfiguration(); c.enabled = true; c.studyId = "SYNTHETIC"; c.operatorId = "TEST"
        try a.saveConfiguration(c,developerMode: true)
        var ids: [String] = []
        for i in 0..<3 {
            let id = UUID(),entry = try reading(7,id: id),plan = try h.captureReplacementSnapshots(entry,replacing: i>0)
            var session = FieldMeasurementSession(now: 0)
            try session.begin(id: id.uuidString,configuration: c,target: nil,kind: .dbh,
                runtime: ["application.mode":"quick","application.plot_id":"SYNTHETIC-PLOT","application.tree_number":"7"],references: [],rawRequested: false,aiEnabled: false,typed: true,now: 1)
            try a.createMeasurement(XCTUnwrap(session.current))
            try session.finish(id: id.uuidString,value: entry.value,sigma: entry.sigma,valid: true,reason: nil,ai: .init(),now: 3)
            try a.prepareResultSave(.init(snapshot: XCTUnwrap(session.current),expected: .init(id: id.uuidString,store: "quick_history",kind: .dbh,value: entry.value,measurementId: id.uuidString),replacements: plan))
            try h.saveCapturedReading(entry,replacing: i>0,expectedReplacements: plan)
            ids.append(id.uuidString)
        }
        let store = FieldStudyStore(root: field)
        store.attachResultSaveReader { intent in try FieldQuickResultProofReader.read(url: url,recordIds: [intent.expected.id]+intent.replacementSnapshots.map { $0.result.id }) }
        for _ in 0..<2000 { if store.loaded { break }; try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(store.issues.isEmpty,String(describing: store.issues))
        XCTAssertTrue(store.archive.scanResultSaves().values.allSatisfy(\.completed))
        for id in ids.dropLast() { XCTAssertEqual(try store.archive.measurement(id: id).selection,.superseded) }
        let latest = try store.archive.measurement(id: XCTUnwrap(ids.last))
        XCTAssertEqual(latest.selection,.accepted); XCTAssertNil(latest.timing?.acceptedElapsedSeconds)
        XCTAssertEqual(h.entries.count,1)
        let parents = store.archive.scanResultSaves().values.flatMap(\.replacementSnapshots)
        XCTAssertEqual(parents.count,2); XCTAssertTrue(parents.allSatisfy { $0.payloadJSON.contains("synthetic") && $0.payloadJSON.contains("26.5") })
    }
}
