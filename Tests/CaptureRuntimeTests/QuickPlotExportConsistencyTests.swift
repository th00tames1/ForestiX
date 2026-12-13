import Common
import Foundation
import Sensors
import XCTest
#if canImport(UI)
@testable import UI
#else
@testable import CaptureRuntime
#endif

final class QuickPlotExportConsistencyTests: XCTestCase {
    @MainActor
    func testQuickPlotCalculationsUseRingAndAllNumberedHeightsWithoutLooseScans() throws {
        let history = QuickMeasureHistory.ephemeral()
        let plot = history.createPlot(name: "Synthetic stand")
        let olderRing = reading(.samplingPlot, 10, plot: plot.id, time: 1,
                                area: QuickPlotAggregation.squareMetresPerAcre * 0.1)
        let ring = reading(.samplingPlot, 16, plot: plot.id, time: 2,
                           area: QuickPlotAggregation.squareMetresPerAcre * 0.2)
        let dbh = reading(.dbh, 50, plot: plot.id, tree: 7, time: 3,
                          code: "GF", note: "Corrected, \"diameter\"")
        let height = reading(.height, 10, plot: plot.id, tree: 7, time: 4, code: "GF", note: "Top note")
        let heightOnly = reading(.height, 20, plot: plot.id, tree: 8, time: 5, code: "DF")
        let looseDbh = reading(.dbh, 70, plot: plot.id, time: 6, code: "WH", note: "Unlinked diameter")
        let looseHeight = reading(.height, 40, plot: plot.id, time: 7, code: "WH", note: "Unlinked height")
        let looseDistance = reading(.distance, 12, plot: plot.id, tree: 9, time: 8, code: "RA")
        let entries = [olderRing, ring, dbh, height, heightOnly, looseDbh, looseHeight, looseDistance]
        for entry in entries { history.append(entry) }

        let trees = QuickPlotAggregation.numberedTrees(history.entries)
        XCTAssertEqual(trees.map(\.number), [7, 8])
        XCTAssertEqual(QuickPlotAggregation.meanHeight(trees), 15)
        let area = QuickPlotAggregation.resolvedArea(plot: plot, entries: entries)
        XCTAssertEqual(area.acres, 0.2, accuracy: 1e-10)
        XCTAssertFalse(area.assumed)
        var explicit = plot; explicit.acres = 0.3
        XCTAssertEqual(QuickPlotAggregation.resolvedArea(plot: explicit, entries: entries).acres, 0.3)

        let files = try bundle(history)
        let calculations = try XCTUnwrap(files["Calculations.csv"]?.first { $0["plot_id"] == plot.id.uuidString })
        XCTAssertEqual(calculations["trees"], "1")
        XCTAssertEqual(calculations["tpa"], "5.0")
        XCTAssertEqual(calculations["ba_per_acre_ft2"], "10.6")
        XCTAssertEqual(calculations["qmd_cm"], "50.00")
        XCTAssertEqual(calculations["mean_h_m"], "15.00")
        let bf = try XCTUnwrap(VolumeConversion.boardFeet(dbhCm: 50, totalHeightM: 10, rule: .scribner))
        XCTAssertEqual(calculations["total_bf"], String(format: "%.0f", bf))

        let treeRows = try XCTUnwrap(files["Trees.csv"])
        XCTAssertEqual(treeRows.map { $0["tree_number"] }, ["7", "8"])
        XCTAssertEqual(treeRows.first?["note"], "Top note\nCorrected, \"diameter\"")
        let stemRows = try XCTUnwrap(files["Stems.csv"])
        XCTAssertEqual(stemRows.first { $0["id"] == dbh.id.uuidString }?["note"], dbh.note)
        XCTAssertEqual(stemRows.first { $0["id"] == looseDbh.id.uuidString }?["note"], looseDbh.note)
        let heightRows = try XCTUnwrap(files["Heights.csv"])
        XCTAssertEqual(heightRows.first { $0["id"] == looseHeight.id.uuidString }?["note"], looseHeight.note)
    }

    @MainActor
    func testHeightOnlyPlotExportsMeanWithoutInventingADiameter() throws {
        let history = QuickMeasureHistory.ephemeral()
        let plot = history.createPlot(name: "Synthetic heights")
        history.append(reading(.height, 18, plot: plot.id, tree: 2, time: 1))
        let files = try bundle(history)
        let row = try XCTUnwrap(files["Calculations.csv"]?.first)
        XCTAssertEqual(row["mean_h_m"], "18.00")
        XCTAssertEqual(row["qmd_cm"], "")
        XCTAssertEqual(row["trees"], "0")
        XCTAssertEqual(row["total_bf"], "")
    }

    private func reading(_ kind: QuickMeasureEntry.Kind, _ value: Double, plot: UUID, tree: Int? = nil,
                         time: TimeInterval, area: Double? = nil, code: String? = nil, note: String? = nil) -> QuickMeasureEntry {
        .init(kind: kind, value: value, secondaryValue: area, sigma: nil, confidenceRaw: "", method: "typed",
              createdAt: Date(timeIntervalSince1970: time), treeNumber: tree, plotID: plot, speciesCode: code, note: note)
    }

    @MainActor
    private func bundle(_ history: QuickMeasureHistory) throws -> [String: [[String: String]]] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("quick-csv-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try XCTUnwrap(history.exportBundle(directory: root))
        let files = try ZipReader.readAll(Data(contentsOf: url))
        return Dictionary(uniqueKeysWithValues: files.map { member in
            let csv = String(decoding: member.data, as: UTF8.self).replacingOccurrences(of: "\u{FEFF}", with: "")
            let rows = ResearchLog.parseRecords(csv)
            let columns = rows.first ?? []
            return (member.name, rows.dropFirst().map { Dictionary(uniqueKeysWithValues: zip(columns, $0)) })
        })
    }
}
