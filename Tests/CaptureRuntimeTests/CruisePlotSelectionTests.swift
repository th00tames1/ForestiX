import Foundation
import Models
import XCTest
#if canImport(UI)
@testable import UI
#else
@testable import CaptureRuntime
#endif

final class CruisePlotSelectionTests: XCTestCase {
    func testOnlyTheExplicitlySelectedOpenPlotIsActive() {
        let projectID = UUID()
        var older = plot(in: projectID, number: 1)
        let newer = plot(in: projectID, number: 2)

        XCTAssertNil(Plot.openCruiseSelection(id: nil, projectID: projectID, from: [older, newer]))
        XCTAssertEqual(Plot.openCruiseSelection(id: older.id, projectID: projectID,
                                               from: [newer, older])?.id, older.id)

        older.closedAt = Date()
        XCTAssertNil(Plot.openCruiseSelection(id: older.id, projectID: projectID, from: [older, newer]))
        XCTAssertNil(Plot.openCruiseSelection(id: older.id, projectID: projectID, from: [newer]))
        XCTAssertNil(Plot.openCruiseSelection(id: newer.id, projectID: UUID(), from: [newer]))
        XCTAssertNil(Plot.openCruiseSelection(id: newer.id, projectID: nil, from: [newer]))
    }

    @MainActor
    func testPlotSelectionPersistsButDoesNotFollowProjectChanges() throws {
        let suite = "CruisePlotSelectionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let projectID = UUID()
        let plotID = UUID()
        let settings = AppSettings(defaults: defaults)

        XCTAssertNil(settings.currentCruisePlotID)
        settings.currentCruiseProjectID = projectID
        settings.currentCruisePlotID = plotID
        XCTAssertEqual(AppSettings(defaults: defaults).currentCruisePlotID, plotID)

        settings.currentCruiseProjectID = projectID
        XCTAssertEqual(settings.currentCruisePlotID, plotID)

        settings.currentCruiseProjectID = UUID()
        XCTAssertNil(settings.currentCruisePlotID)
        settings.currentCruiseProjectID = projectID
        XCTAssertNil(settings.currentCruisePlotID)
    }

    private func plot(in projectID: UUID, number: Int) -> Plot {
        Plot(id: UUID(), projectId: projectID, plannedPlotId: nil, plotNumber: number,
             centerLat: 0, centerLon: 0, positionSource: .gpsSingle, positionTier: .A,
             gpsNSamples: 1, gpsMedianHAccuracyM: 1, gpsSampleStdXyM: 0,
             offsetWalkM: nil, slopeDeg: 0, aspectDeg: 0, plotAreaAcres: 0.1,
             startedAt: Date(timeIntervalSince1970: Double(number)), closedAt: nil,
             closedBy: nil, notes: "", coverPhotoPath: nil, panoramaPath: nil)
    }
}
