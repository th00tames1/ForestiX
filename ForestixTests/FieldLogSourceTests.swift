import Foundation
import Models
import XCTest
@testable import UI

final class FieldLogSourceTests: XCTestCase {
    func testPlotIDsCannotCrossBetweenSources() {
        let id = UUID()
        XCTAssertEqual(FieldLogScope.quickPlot(id).allInSource, .allQuick)
        XCTAssertEqual(FieldLogScope.cruisePlot(id).allInSource, .allCruise)
        XCTAssertEqual(FieldLogScope.cruiseProject(id).allInSource, .allCruise)
        XCTAssertNotEqual(FieldLogScope.quickPlot(id), .cruisePlot(id))
    }

    func testOnlyCruiseHeadingsIncludeAProject() {
        func heading(_ project: String?) -> String {
            FieldLogSection(id: "fixture", projectLabel: project, plotLabel: "Plot 2",
                            quickRows: [], cruiseRows: [], measuredAt: .distantPast).heading
        }
        XCTAssertEqual(heading(nil), "Plot 2")
        XCTAssertEqual(heading("Stand A"), "Stand A · Plot 2")
    }

    @MainActor func testCruiseSummaryDoesNotCountQuickReadings() throws {
        let env = AppEnvironment.preview()
        let history = env.quickMeasureHistory
        history.append(QuickMeasureEntry(kind: .dbh, value: 25, sigma: nil,
                                         confidenceRaw: "green", method: "manual"))
        for name in ["Fixture A", "Fixture B"] {
            _ = try env.projectRepository.create(Project(
                id: UUID(), name: name, description: "", owner: "",
                createdAt: .distantPast, updatedAt: .distantPast, units: .metric,
                breastHeightConvention: .uphill, slopeCorrection: false, lidarBiasMm: 0,
                depthNoiseMm: 0, dbhCorrectionAlpha: 0, dbhCorrectionBeta: 1, vioDriftFraction: 0))
        }
        let feed = FieldLogCruiseFeed()
        feed.load(environment: env)
        XCTAssertNil(feed.failure)
        func summary(_ scope: FieldLogScope) -> FieldLogSummary? {
            FieldLogSummaryBuilder.make(scope: scope, history: history, settings: env.settings,
                                        environment: env, cruiseFeed: feed)
        }
        let cruise = try XCTUnwrap(summary(.allCruise))
        XCTAssertEqual(cruise.cells.first { $0.label == "PROJECTS" }?.value, "2")
        XCTAssertEqual(cruise.cells.first { $0.label == "TREES" }?.value, "0")
        XCTAssertEqual(history.entries.count, 1)
        XCTAssertNil(summary(.allQuick), "Quick Measure uses its own readings summary.")
    }
}
