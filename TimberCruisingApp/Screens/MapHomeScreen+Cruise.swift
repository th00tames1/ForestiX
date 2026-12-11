// CRUISE MODE — the map IS the cruise. Built to
// design/forestix-redesign-v3-cruise.html (screens ①–⑧), Phases A + B,
// hosted as a MODE of the map home (one map, two modes — the former
// standalone CruiseMapScreen folded into MapHomeScreen; the mode
// toggle circle flips `tc.mapMode`, and camera/zoom are shared).
//
// This file is the cruise half of MapHomeScreen: everything the mode
// renders over the shared map plus its data and actions. The stored
// state lives in MapHomeScreen.swift (SwiftUI state can't live in
// extensions); the chrome differences are owned there too — no back
// button (cruise is a mode, not a push), a tappable project strip
// rides above the (+), and the (+) turns cruiseAccent-blue.
//
// The pins here are CRUISE data only: plots as ring markers (hollow
// dashed = planned, accent = active, green = closed) and cruise trees
// as teardrop pins. Quick-measure pins never appear in this mode, and
// cruise pins never appear in measure mode — the two worlds stay
// separate.
//
// Phase B pieces, all inline over the one map:
//   • Cruise setup (project sheet row) → CruiseSetupSheet, three
//     defaulted fields + optional boundary; "Generate plots" drops
//     hollow dashed ring pins.
//   • Tapping a planned pin peeks "Plot N (planned)" with a live
//     distance · bearing row; Navigate toggles the dashed map guide
//     line + floating distance chip (arrival <5 m pulses a haptic and
//     clears it) — there is no separate navigation screen.
//   • "Start plot now" (field report 17) converts the planned pin into
//     a real active plot on the fix that is live at that instant — one
//     tap, no window to sit out, measuring available immediately. It
//     and Navigate are the card's PAIR of primary actions.
//   • The 60 s GPS-averaging sheet is gone from that card: field
//     feedback found the window worse than not having it, since a
//     cruiser standing under canopy is not going to be handed a better
//     fix for waiting. RecordCentreSheet still exists but nothing on
//     this map opens it (see the note in that file).
//   • The project sheet exports with one primary "Export all" (full
//     bundle + share sheet, progress inline); "Choose files…" keeps
//     the per-file ExportScreen reachable.
//
// The single primary action is the state-morphing (+):
//   • plans waiting   → "Go to Plot N" — glides the camera onto the
//     lowest-numbered unvisited plan, draws the navigation guide to it
//     and raises its card, which is the whole of "where is it?";
//   • no active plot  → "Start plot" — the existing sampling-ring AR
//     component places centre + radius; Save creates a cruise `Plot`
//     in the current project (auto-numbered "Plot N", centre from the
//     GPS fix) and leaves `ActiveSamplingPlot` placed so the scan
//     screens overlay the ring;
//   • active plot     → "Add tree · Plot N" — the DIAMETER LOOP: each
//     DBH Accept saves a cruise Tree through the Accept path with the
//     project's REAL calibration (value + σ + species/damage metadata +
//     GPS + auto-photo), auto-increments the tree number, and resets
//     the scan for the next trunk (Undo toast, 3 s). The floating back
//     exits the loop. Heights are on demand: tree peek "Measure height"
//     or the plot peek's SAMPLE HEIGHTS SHEET (pooled H–D curve
//     estimates the rest once ≥3 pairs exist). Zero typing per record.
//
// Tapping a plot ring peeks the tally card (live TREES/BA/TPA/QMD via
// the InventoryEngine, Add tree, sample heights, Add details — the
// site description sheet — Close plot, Details); tapping a tree
// pin peeks the v2-anatomy card (photo, metric rows, chips, Edit
// details — post-hoc, never a gate). The project chip opens the
// project sheet: switcher, one-time naming, Stand summary, advanced
// Cruise setup, Export all + Choose files…, and the relocated hub
// tools (Field log · Reference · Settings).

import SwiftUI
import Common
import Models
import Persistence
import InventoryEngine
import Sensors
import Positioning
import Geo
import Basemap
import Export

// MARK: - Cruise pushed destinations

/// Screens cruise mode pushes onto the home's NavigationStack.
/// Internal (not nested-private) because MapHomeScreen.swift declares
/// the `pushed` / `pendingDestination` state with this type.
enum CruiseDestination: Hashable, Identifiable {
    case plotDetails(UUID)
    case treeDetails(UUID)
    case projectBrowser
    case standSummary
    case export
    case fieldLog
    /// The field log opened already narrowed to ONE cruise plot — the one
    /// the cruiser has open. The project footer uses `.fieldLog` to show
    /// the current project, or all cruise projects if none is selected.
    case fieldLogPlot(UUID)
    case reference
    case settings
    var id: Self { self }
}

/// The CruiseDesign a project's roll-ups are computed against.
///
/// Cruise setup is optional, so a project can be tallied to completion with
/// no CruiseDesign row at all; the informal path must still summarise and
/// still export, which is why the miss synthesises a fixed-area / manual
/// design rather than refusing. One rule, called from the map's
/// `effectiveDesign()` and from the project browser's Stand summary, so the
/// two can never disagree about what a design-less project is worth.
enum CruiseDesignFallback {
    static func effective(forProjectID projectID: UUID?,
                          repository: any CruiseDesignRepository) -> CruiseDesign {
        if let projectID,
           let design = (try? repository.forProject(projectID))?.first {
            return design
        }
        return CruiseDesign(
            id: UUID(),
            projectId: projectID ?? UUID(),
            plotType: .fixedArea,
            plotAreaAcres: nil,
            baf: nil,
            samplingScheme: .manual,
            gridSpacingMeters: nil)
    }
}

/// Identifiable URL wrapper for the export share sheet's `.sheet(item:)`.
/// Internal for the same reason as CruiseDestination.
struct ExportShareURL: Identifiable {
    let url: URL
    var id: URL { url }
}

/// Plot whose SAMPLE HEIGHTS SHEET is presented (plot peek →
/// "Sample heights · N of M"). Internal because MapHomeScreen.swift owns
/// the state.
struct HeightsSheetTarget: Identifiable {
    let plotID: UUID
    var id: UUID { plotID }
}

/// Plot whose SITE DESCRIPTION sheet is presented (plot peek → "Add
/// details"). Internal for the same reason as `HeightsSheetTarget`.
struct SitePlotTarget: Identifiable {
    let plotID: UUID
    var id: UUID { plotID }
}

/// Height screen scoped to one existing tree (tree peek / sample heights sheet
/// "Measure height") — staged across the sheet dismissal, same two-step
/// pattern as `pendingDestination`.
struct ScopedHeightRequest {
    let plotID: UUID
    let treeID: UUID
}

// MARK: - Cruise mode

extension MapHomeScreen {

    // MARK: Derived state

    /// The project the chip is scoped to: the persisted pick when it
    /// still exists, else the most recently updated project.
    var currentProject: Project? {
        if let id = settings.currentCruiseProjectID,
           let hit = projects.first(where: { $0.id == id }) {
            return hit
        }
        return projects.max(by: { $0.updatedAt < $1.updatedAt })
    }

    /// The ACTIVE plot — the open (not-closed) plot started last.
    var activePlot: Plot? {
        plots.filter { $0.closedAt == nil }
            .max(by: { $0.startedAt < $1.startedAt })
    }

    func liveTrees(in plotID: UUID) -> [Tree] {
        (treesByPlot[plotID] ?? []).filter { $0.deletedAt == nil }
    }

    func nextTreeNumber(in plotID: UUID) -> Int {
        let maximum = max(reservedTreeMaximum[plotID] ?? 0,liveTrees(in: plotID).map(\.treeNumber).max() ?? 0)
        return maximum < 2_147_483_647 ? maximum+1 : 2_147_483_647
    }

    /// The name to offer for the next tree in this plot — the HIGHEST name in
    /// the series the cruiser is using here, stepped on by `TreeNameSequence`.
    /// nil on a plot whose trees have never been named, and the tally then
    /// stays zero-typing and labels by number, exactly as cruise always has.
    ///
    /// The SAME rule the quick-measure chooser offers
    /// (`QuickMeasureHistory.suggestedNextTreeName`), through the same helper
    /// rather than a second copy of it: the two worlds have to agree on what
    /// follows "Plot3-T07", because a split cruise joins on the name.
    /// `nextInSeries` wants the names newest-first, so the plot's trees are
    /// ordered by creation before their names are read — repository order is
    /// not a promise.
    func nextTreeName(in plotID: UUID) -> String? {
        let trees = liveTrees(in: plotID).sorted { $0.createdAt > $1.createdAt }
        guard let proposed =
                TreeNameSequence.nextInSeries(trees.compactMap(\.treeName))
        else { return nil }
        // NEVER propose a name a stem in this plot already wears.
        //
        // `TreeNameSequence.next` deliberately hands a name with no trailing
        // number back UNCHANGED rather than inventing "Big oak2" — the app
        // cannot tell whether "Big oak" starts a series, so the quick-measure
        // chooser shows it again and the cruiser retypes it. The tally loop
        // never stops to ask: it would accept "Big oak", "Big oak", "Big oak"
        // down the whole plot, and tree_name is the column a cruise split
        // across two phones joins on. Dropping back to nil labels the next
        // stem "Tree #<n>" instead, and the pill is one tap away.
        guard !trees.contains(where: { $0.treeName == proposed }) else { return nil }
        return proposed
    }

    /// What the tally loop calls the tree it is ABOUT to write — the pending
    /// name when there is one, else "Tree #<target>". One rule, shared with
    /// every saved tree's `displayTitle`.
    var chainTreeTitle: String {
        TreeLabel.title(name: chainTreeName, number: chainTreeNumber)
    }

    /// Tree number of the tree the SCOPED HEIGHT session is measuring — the
    /// raw-capture join key for a height bundle. Read from the tree row
    /// (`chainTreeID`), not from `chainTreeNumber`, which is the diameter
    /// loop's NEXT target and would mislabel the bundle.
    var chainHeightTreeNumber: Int? {
        guard let plotID = chainPlotID, let treeID = chainTreeID else { return nil }
        return liveTrees(in: plotID).first(where: { $0.id == treeID })?.treeNumber
    }

    /// The scoped height session's tree NAME, read from the same row as
    /// `chainHeightTreeNumber` and for the same reason: `chainTreeName` is the
    /// diameter loop's NEXT name and would label the height screen with a tree
    /// that has not been measured yet. nil when the tree was never named.
    var chainHeightTreeName: String? {
        guard let plotID = chainPlotID, let treeID = chainTreeID else { return nil }
        return liveTrees(in: plotID).first(where: { $0.id == treeID })?.treeName
    }

    /// The unvisited planned plot the (+) takes the cruiser to when nothing
    /// is being navigated to: the LOWEST-NUMBERED one. nil when none exist.
    /// (`plannedPlots` is already filtered to unvisited in `reloadCruise`.)
    ///
    /// It used to be the nearest plan to the current fix, and that is the
    /// wrong rule for a button that now MOVES THE MAP. A cruise is walked in
    /// plot order and reported in plot order; picking by GPS meant standing
    /// between two plans and being flung to Plot 9 because it happened to be
    /// twenty metres closer, which is exactly the "where am I being sent?"
    /// this button exists to answer. Numbering is the order the cruiser
    /// already has in their head.
    func nextUnvisitedPlannedPlot() -> PlannedPlot? {
        // Skipped plots (documented as inaccessible) are excluded — they stay
        // visible on the map but navigation passes over them.
        plannedPlots.filter { !$0.skipped }
            .min(by: { $0.plotNumber < $1.plotNumber })
    }

    /// The plan the (+) acts on: THE ONE BEING NAVIGATED TO if a guide is up,
    /// otherwise the lowest-numbered unvisited plan.
    ///
    /// The plot order is the right answer only until the cruiser starts
    /// walking. Once the dashed guide is drawn to a plot, that plot is the
    /// one they are on their way to, and a button pressed mid-walk that
    /// re-aimed the map at some other plan — flinging the camera off the walk
    /// in progress — is the opposite of what pressing it means. The guide's
    /// target IS the answer to "which plot?" for as long as it exists.
    func cruiseTargetPlannedPlot() -> PlannedPlot? {
        if let id = navTargetPlannedID,
           let navigating = plannedPlots.first(where: { $0.id == id }) {
            return navigating
        }
        return nextUnvisitedPlannedPlot()
    }

    // MARK: Data

    func reloadCruise() {
        projects = (try? environment.projectRepository.list()) ?? []
        if speciesByCode.isEmpty {
            let species = (try? environment.speciesRepository.list()) ?? []
            speciesByCode = Dictionary(
                uniqueKeysWithValues: species.map { ($0.code, $0) })
        }
        guard let project = currentProject else {
            plots = []
            plannedPlots = []
            navTargetPlannedID = nil
            treesByPlot = [:]
            reservedTreeMaximum = [:]
            reloadAreas()
            // No project ⇒ no plot the ring could still belong to.
            reconcileSamplingRing()
            return
        }
        plots = (try? environment.plotRepository.listByProject(project.id)) ?? []
        // Unvisited planned plots render as hollow dashed pins; visited
        // ones already have a real Plot ring standing on them.
        plannedPlots = ((try? environment.plannedPlotRepository
            .listByProject(project.id)) ?? []).filter { !$0.visited }
        if let target = navTargetPlannedID,
           !plannedPlots.contains(where: { $0.id == target }) {
            navTargetPlannedID = nil
        }
        var byPlot: [UUID: [Tree]] = [:]
        var maximum: [UUID:Int] = [:]
        for plot in plots {
            let all = (try? environment.treeRepository.listCurrentByPlot(plot.id,includeDeleted: true)) ?? []
            byPlot[plot.id] = all.filter { $0.deletedAt == nil }
            maximum[plot.id] = all.map(\.treeNumber).max() ?? 0
        }
        treesByPlot = byPlot
        reservedTreeMaximum = maximum
        reloadAreas()
        reconcileSamplingRing()
    }

    // MARK: The AR ring's lifetime (field report 7)

    /// FIELD REPORT 7 — "the plot edge is still visible long after leaving
    /// it". The AR ring was dropped only by Reset, by a new placement, by
    /// tracking loss, or by the app dying: NOTHING dropped it when the
    /// cruiser closed a plot and walked to the next one. Plot 1 → Close plot
    /// → walk → Start plot opened the setup screen already "placed", on plot
    /// 1's ring, tens of metres away — no crosshair, no shutter, and a
    /// boundary drawn around the wrong ground.
    ///
    /// The rule: once the ring is linked to a cruise plot it IS that plot's
    /// boundary, and it lives exactly as long as the plot is one the cruiser
    /// can still be measuring — i.e. OPEN, and in the current project.
    /// Closed, deleted, or left behind by a project switch ⇒ dropped, anchor
    /// and all.
    ///
    /// It runs from `reloadCruise`, which is the funnel EVERY plot mutation
    /// already goes through — the map peek's Close and Delete, the plot
    /// summary screen's Close / Reopen / Delete (via the `pushed` change),
    /// the setup cover's dismiss, a project switch — so a new way to close a
    /// plot cannot be added without this seeing it. Patching the two paths
    /// the report named would have left the summary screen's Close still
    /// leaking the ring.
    ///
    /// A ring linked to NOTHING is untouched: it is a quick-measure sampling
    /// ring, or one just placed and not yet saved, and no cruise plot's
    /// lifetime governs it. `armPlotSetup` handles that half.
    ///
    /// An unreadable plot list lands here as an empty one and drops the ring.
    /// That is the right way to be wrong: a boundary we can no longer prove
    /// belongs to an open plot is exactly the boundary the cruiser must not
    /// be shown.
    ///
    /// Android runs the same test in `CruiseModeEffects`' cruise-data effect,
    /// alongside the stale active-plot guard it already had.
    func reconcileSamplingRing() {
        guard let linked = samplingPlot.linkedCruisePlotID else { return }
        // `plots` is this project's, so a ring from another project fails
        // this test too — which is right: it is not a boundary here.
        if plots.contains(where: { $0.id == linked && $0.closedAt == nil }) {
            return
        }
        samplingPlot.drop()
    }

    /// Open the plot-setup cover, dropping a ring that belongs to a DIFFERENT
    /// cruise plot first. `editing` names the plot the session will rewrite,
    /// or nil for a fresh "Start plot".
    ///
    /// Two things go wrong when a foreign ring survives into this screen.
    /// The visible one is the report: the screen opens already "placed", so
    /// there is no crosshair and no shutter, and the cruiser is shown the
    /// previous plot's boundary while standing in the new one. The invisible
    /// one is worse — `editCruisePlot` reads "ring placed but not linked to
    /// THIS plot" as "the cruiser re-placed the centre", so a radius-only
    /// edit made with plot 1's ring still up would re-stamp plot 2's centre
    /// at wherever the cruiser happened to be standing.
    ///
    /// On a CREATE there is no plot yet, so ANY ring is foreign — including
    /// an unlinked one, which on this path is the ring left over from a plot
    /// whose Save was refused for want of a GPS fix. The cruiser asked to
    /// place a new centre; the screen owes them a crosshair.
    func armPlotSetup(editing plotID: UUID?) {
        if let plotID {
            samplingPlot.dropIfLinkedElsewhere(than: plotID)
        } else if samplingPlot.plot != nil {
            samplingPlot.drop()
        }
    }

    // MARK: Crash recovery (resume an in-progress plot)

    /// Once-per-launch scan for OPEN plots (closedAt == nil) across every
    /// project whose last activity falls inside the last 24 h. Populates the
    /// resume-prompt candidate list and emits `crashRecoveryPrompted` for the
    /// most-recent one when the prompt is about to appear. Guarded so a
    /// dismiss/Discard never re-prompts within the same launch.
    func scanForCrashRecovery() {
        guard !didScanForCrashRecovery else { return }
        didScanForCrashRecovery = true
        let candidates = (try? CrashRecoveryService.openPlotsWithinLast(
            86400,
            projectRepo: environment.projectRepository,
            plotRepo: environment.plotRepository,
            treeRepo: environment.treeRepository)) ?? []
        guard let first = candidates.first else { return }
        crashRecoveryCandidates = candidates
        ForestixLogger.log(.crashRecoveryPrompted(
            projectId: first.plot.projectId, plotId: first.plot.id))
    }

    /// Confirmation-dialog title — names the plot when there is a single
    /// candidate, else a generic prompt covering the surfaced set.
    var crashRecoveryTitle: String {
        guard let first = crashRecoveryCandidates.first else { return "" }
        return crashRecoveryCandidates.count == 1
            ? "Resume plot \(first.plot.plotNumber)?"
            : "Resume an in-progress plot?"
    }

    /// Resume a crash-recovery candidate: scope the cruise to the plot's
    /// project, flip to cruise mode, and enter the plot's active tally loop
    /// via the SAME route the (+) and plot-peek "Add tree" use
    /// (`startAddTree`). Emits `plotOpened` on entry. Discards NOTHING.
    func resumeCrashRecovery(_ candidate: ResumeCandidate) {
        let plot = candidate.plot
        crashRecoveryCandidates = []            // dismiss the prompt
        settings.currentCruiseProjectID = plot.projectId
        if settings.mapMode != "cruise" { settings.mapMode = "cruise" }
        reloadCruise()
        ForestixLogger.log(.plotOpened(plotId: plot.id,
                                       projectId: plot.projectId))
        startAddTree(in: plot)
    }

    // MARK: Markers

    /// Plot ring markers + cruise tree teardrops. Quick-measure entries
    /// are deliberately NOT read here. Status colours are UNCHANGED by
    /// the mode merge: accent-amber active, ok-green closed, dashed
    /// grey planned.
    var cruiseMarkers: [BasemapMarker] {
        // A plot whose centre was cleared by the map overlay's "Remove
        // plot" reads as (0, 0) — it has no place on the map, and a ring
        // pin at null island would be worse than no pin at all. The plot
        // and its trees are untouched; only the drawing goes.
        var out: [BasemapMarker] = plots
            .filter(\.hasCentre)
            .map { plot in
                BasemapMarker(
                    id: "plot-\(plot.id.uuidString)",
                    latitude: plot.centerLat,
                    longitude: plot.centerLon,
                    title: "P\(plot.plotNumber)",
                    tint: plot.closedAt == nil ? ForestixPalette.accent
                                               : ForestixPalette.confidenceOk,
                    shape: .ring(dashed: false))
            }
        // Planned plots — the mock's hollow dashed "planned" ring style.
        // Skipped (inaccessible) plots keep the dashed ring but switch to the
        // warn tint and carry a "SKIP" badge so they read distinctly from
        // both plain-planned (grey) and visited (real accent/green rings).
        for planned in plannedPlots {
            out.append(BasemapMarker(
                id: "pplot-\(planned.id.uuidString)",
                latitude: planned.plannedLat,
                longitude: planned.plannedLon,
                title: "P\(planned.plotNumber)",
                tint: planned.skipped ? ForestixPalette.confidenceWarn
                                      : ForestixPalette.textTertiary,
                badge: planned.skipped ? "SKIP" : nil,
                shape: .ring(dashed: true)))
        }
        for plot in plots {
            for tree in liveTrees(in: plot.id) {
                guard let lat = tree.latitude, let lon = tree.longitude
                else { continue }
                out.append(BasemapMarker(
                    id: "ctree-\(tree.id.uuidString)",
                    latitude: lat,
                    longitude: lon,
                    // Named trees read by their name here too (shortened to
                    // what the drop holds) — the peek prints it in full.
                    title: TreeLabel.pinTitle(name: tree.treeName,
                                              number: tree.treeNumber),
                    tint: ForestixPalette.primary))
            }
        }
        return out
    }

    var selectedPlot: Plot? {
        guard let id = selectedPinID, id.hasPrefix("plot-") else { return nil }
        let raw = String(id.dropFirst("plot-".count))
        return plots.first { $0.id.uuidString == raw }
    }

    var selectedPlannedPlot: PlannedPlot? {
        guard let id = selectedPinID, id.hasPrefix("pplot-") else { return nil }
        let raw = String(id.dropFirst("pplot-".count))
        return plannedPlots.first { $0.id.uuidString == raw }
    }

    var selectedTree: Tree? {
        guard let id = selectedPinID, id.hasPrefix("ctree-") else { return nil }
        let raw = String(id.dropFirst("ctree-".count))
        for trees in treesByPlot.values {
            if let hit = trees.first(where: { $0.id.uuidString == raw }) {
                return hit
            }
        }
        return nil
    }

    // MARK: The state-morphing (+) (label + action; the button itself
    // is the home's shared 74 pt circle)

    /// LOCKED strings: "Add tree · Plot N" (active plot), "Go to Plot N"
    /// (unvisited planned plots waiting, none active), else "Start plot"
    /// (ad-hoc). The (+) caption slot already absorbs the variable width, so
    /// the cluster stays pixel-invariant.
    ///
    /// It read "Set plot centre", which described a sheet that is no longer
    /// what the button opens. It NAMES THE PLOT because the whole complaint
    /// was that the cruiser could not tell which plan they were being sent
    /// to; "Add tree · Plot N" beside it already establishes that this
    /// button says what it is about to act on. ("Start cruising" was the
    /// other candidate and reads wrong by the third plot of the morning —
    /// the button is pressed once per plot all day, not once per cruise.)
    var cruisePrimaryLabel: String {
        if let plot = activePlot {
            return "Add tree · Plot \(plot.plotNumber)"
        }
        // Built from the SAME target the action uses, so the label can never
        // promise a plot the (+) will not go to.
        if let planned = cruiseTargetPlannedPlot() {
            return "Go to Plot \(planned.plotNumber)"
        }
        return "Start plot"
    }

    func cruisePrimaryAction() {
        if let plot = activePlot {
            startAddTree(in: plot)
        } else if let planned = cruiseTargetPlannedPlot() {
            goToPlannedPlot(planned)
        } else {
            // TWO DOORS, because the cruiser sometimes plans and sometimes
            // just arrives. Neither is a new path: "Start here" is the AR
            // sampling-ring screen this button has always opened, and "Pick
            // on the map" arms the press-and-hold that planning already
            // uses. Adding a third way to plan is what this avoids.
            presentingStartPlotChoice = true
        }
    }

    /// How far a glide is still worth watching, measured in screenfuls of
    /// the ground the map is showing. Two and a half screens is a move the
    /// eye can follow; twenty is a featureless slide over country nobody
    /// asked to see, and it ends with the same question it started with.
    private static let flightScreenWidths: Double = 2.5

    /// THE (+) WITH PLANS WAITING — take the cruiser to the next plot.
    ///
    /// The button used to open the averaging sheet on a plan the cruiser
    /// could not see, so it answered "record a centre" for a question that
    /// was really "which plot, and where is it?". It now does the three
    /// things they were doing by hand: glides the map onto the plot, draws
    /// the navigation guide to it, and raises that plot's own card. Nothing
    /// here is a new flow — the guide is `navTargetPlannedID` exactly as
    /// Navigate sets it, and the card is the pin's own selection.
    func goToPlannedPlot(_ planned: PlannedPlot) {
        let target = CoordinateConversions.LatLon(latitude: planned.plannedLat,
                                                  longitude: planned.plannedLon)
        // Guide and card FIRST: they are what the cruiser reads, and waiting
        // for the camera to land would leave the button looking dead for the
        // length of the flight.
        withAnimation(.easeOut(duration: 0.2)) {
            navTargetPlannedID = planned.id
            selectedPinID = "pplot-\(planned.id.uuidString)"
        }

        let travelM = GeoMath.distanceM(
            fromLat: camera.latitude, fromLon: camera.longitude,
            toLat: target.latitude, toLon: target.longitude)
        let screenM = visibleSpanM(region: visibleRegion)
        let tooFar = screenM.map { travelM > $0 * Self.flightScreenWidths } ?? false
        let fix = location.latestSnapshot ?? LocationService.lastGlobalFix

        guard tooFar else {
            // Same zoom rule as My location, the app's other "take me
            // there" control: close in if the map was pulled back, and
            // never pull a cruiser out of a closer look they chose.
            flyCamera(to: target, zoom: max(camera.zoom, Self.defaultZoom))
            return
        }
        guard let fix else {
            // Too far to watch and no position to fit against. Cut straight
            // there rather than glide: a long slide over ground the cruiser
            // is not standing on tells them nothing they can use.
            camera = BasemapCamera(latitude: target.latitude,
                                   longitude: target.longitude,
                                   zoom: max(camera.zoom, Self.defaultZoom))
            return
        }
        // BOTH ENDS ON SCREEN. The separation is used as the span across the
        // SHORT side, so the pair fits whatever bearing the plot lies on.
        let separationM = GeoMath.distanceM(
            fromLat: fix.latitude, fromLon: fix.longitude,
            toLat: target.latitude, toLon: target.longitude)
        let zoom = spanFramingZoom(spanM: separationM,
                                   currentZoom: camera.zoom,
                                   region: visibleRegion) ?? camera.zoom
        flyCamera(to: CoordinateConversions.LatLon(
            latitude: (fix.latitude + target.latitude) / 2,
            longitude: (fix.longitude + target.longitude) / 2),
                  zoom: zoom)
    }

    /// CRUISE PROJECT STRIP text — "<project> · Plot N · M trees" while a
    /// plot is active, else "<project> · No active plot". Folds in the
    /// live tree count the standalone tally pill used to show ("M trees"
    /// unpluralised, matching the retired pill).
    var projectStripText: String {
        let name = currentProject?.name ?? "New project"
        if let plot = activePlot {
            return "\(name) · Plot \(plot.plotNumber) · \(liveTrees(in: plot.id).count) trees"
        }
        return "\(name) · No active plot"
    }

    /// Readable project name above the capture controls. Keep plot context
    /// secondary instead of squeezing everything into a tiny one-line pill.
    var projectStrip: some View {
        Button {
            presentingProjectSheet = true
        } label: {
            VStack(spacing: 3) {
                Text(currentProject?.name ?? "New project")
                    .font(.system(size: 16, weight: .bold))
                    .lineLimit(1)
                Text(activePlot.map { "Plot \($0.plotNumber) · \(liveTrees(in: $0.id).count) trees" } ?? "No active plot")
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
            }
                .frame(maxWidth: 270)
                .foregroundStyle(Color(red: 0.949, green: 0.961, blue: 0.953)) // #F2F5F3
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 16).fill(Color(red: 6 / 255, green: 9 / 255, blue: 10 / 255)
                        .opacity(0.72)))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.14), lineWidth: 1))
                .shadow(color: Color.black.opacity(0.18), radius: 5, y: 2)
                .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(CruisePressableStyle())
        .accessibilityLabel("Project: \(currentProject?.name ?? "New project")")
        .accessibilityIdentifier("cruiseMap.projectStrip")
    }

    // MARK: Presentation host

    /// All cruise-mode sheets / covers / pushes / dialogs, attached to
    /// the home's map stack in one place. Presentation FLAGS are only
    /// ever set from cruise-mode UI, so these are inert in measure mode.
    func cruisePresentations<Content: View>(over content: Content) -> some View {
        // The area alerts hang off a SEPARATE function rather than the end
        // of this chain: this one is already long enough that adding two
        // more modifiers put the type-checker over its budget and failed
        // the build outright.
        areaPresentations(over: cruiseOwnPresentations(over: content))
    }

    private func cruiseOwnPresentations<Content: View>(over content: Content) -> some View {
        content
        #if os(iOS)
            .portraitFullScreenCover(isPresented: $presentingPlotSetup,
                             onDismiss: {
                                 // The map-overlay edit target is scoped to
                                 // ONE setup session; leaving it set would
                                 // turn the next "Start plot" into an edit.
                                 editingMapPlotID = nil
                                 reloadCruise()
                             }) { plotSetupCover }
            // Cruise tally loop — the DBH cover saves tree after tree and
            // only closes via the floating back; dismissal refreshes the
            // map's pins + tally.
            .portraitFullScreenCover(isPresented: $presentingCruiseDBH,
                             onDismiss: { reloadCruise() }) { cruiseDBHCover }
            .portraitFullScreenCover(isPresented: $presentingCruiseHeight,
                             onDismiss: { standaloneHeightFieldTarget = nil; reloadCruise() }) { cruiseHeightCover }
            // Tree-peek thumbnail → the app's one full-screen photo viewer.
            .portraitFullScreenCover(item: $cruisePhotoContext) { context in
                MeasurePhotoDetailView(context: context)
            }
        #endif
            // SAMPLE HEIGHTS SHEET (plot peek → "Sample heights · N of
            // M") — the scoped Height cover launches from onDismiss so the
            // two presentations never fight.
            .sheet(item: $heightsSheetTarget, onDismiss: {
                if let request = pendingScopedHeight {
                    pendingScopedHeight = nil
                    startScopedHeight(plotID: request.plotID,treeID: request.treeID)
                }
            }) { target in
                if let plot = plots.first(where: { $0.id == target.plotID }) {
                    PlotHeightsSheet(
                        plot: plot,
                        trees: liveTrees(in: plot.id),
                        onMeasure: { tree in
                            pendingScopedHeight = ScopedHeightRequest(
                                plotID: plot.id, treeID: tree.id)
                            heightsSheetTarget = nil
                        })
                    .environmentObject(settings)
                }
            }
            .sheet(isPresented: $presentingProjectSheet, onDismiss: {
                namingNewProject = false
                newProjectName = ""
                if let destination = pendingDestination {
                    pendingDestination = nil
                    pushed = destination
                } else if pendingCruiseSetup {
                    pendingCruiseSetup = false
                    presentingCruiseSetup = true
                }
            }) { projectSheet }
            // Simplified cruise setup (mock ⑥) — a defaulted bottom
            // sheet, not a pushed screen.
            .sheet(isPresented: $presentingCruiseSetup,
                   onDismiss: {
                       cruiseSetupAreaID = nil
                       reloadCruise()
                   }) {
                if let project = currentProject {
                    CruiseSetupSheet(
                        project: project,
                        mapCentre: CoordinateConversions.LatLon(
                            latitude: camera.latitude,
                            longitude: camera.longitude),
                        // Opened from a selected area: the sheet lays plots
                        // into THAT area and leaves the others alone. From
                        // the project strip it is nil, and the sheet keeps
                        // its whole-project behaviour.
                        area: cruiseSetupAreaID.flatMap { id in
                            areas.first { $0.id == id }
                        },
                        onGenerated: { reloadCruise() })
                    .environmentObject(environment)
                    // The sheet's radius / spacing / BAF boxes are labelled,
                    // parsed and prefilled in the cruiser's units.
                    .environmentObject(settings)
                }
            }
            // SITE DESCRIPTION (plot peek → "Add details") — slope, aspect,
            // ground elevation, canopy cover. It takes a plot ID and loads
            // its own copy: this screen already holds `plots`, and two
            // holders of one plot is how one of them saves over the other's
            // edit.
            .sheet(item: $sitePlotTarget) { target in
                PlotDetailSheet(plotId: target.plotID,
                                onSaved: { _ in reloadCruise() })
                    .environmentObject(environment)
                    .environmentObject(settings)
            }
            // Returning from a pushed editor (Tree detail, Plot summary…)
            // re-reads the repositories so pins/peeks reflect the edits.
            .onChange(of: pushed) { _, value in
                if value == nil { reloadCruise() }
            }
            .navigationDestination(item: $pushed) { destination in
                destinationView(destination)
            }
            // ALERT, not a confirmationDialog — the same shape as the "Delete
            // plot?" immediately below it, which is raised from the same peek.
            // A destructive confirmation is centred and reads the same
            // wherever the pin or row that raised it sits; an action sheet
            // becomes a popover pinned to its source in a regular size class,
            // so these two questions about the SAME plot would have appeared
            // in two different places on the screen. See the field log's
            // delete for the full argument.
            .alert(
                "Close this plot?",
                isPresented: Binding(
                    get: { closePlotCandidateID != nil },
                    set: { if !$0 { closePlotCandidateID = nil } })
            ) {
                Button("Close plot", role: .destructive) {
                    if let id = closePlotCandidateID { closePlot(id: id) }
                    closePlotCandidateID = nil
                }
                Button("Keep tallying", role: .cancel) {
                    closePlotCandidateID = nil
                }
            } message: {
                if let id = closePlotCandidateID,
                   let plot = plots.first(where: { $0.id == id }) {
                    let n = liveTrees(in: plot.id).count
                    Text("Plot \(plot.plotNumber) has \(n) tree\(n == 1 ? "" : "s"). Closing stamps it done — you can reopen from Details.")
                }
            }
            // Delete plot (peek) — cascades trees + photos, then the plot.
            .alert("Delete plot?",
                   isPresented: Binding(
                       get: { deletePlotCandidateID != nil },
                       set: { if !$0 { deletePlotCandidateID = nil } }),
                   presenting: deletePlotCandidateID) { id in
                Button("Delete plot", role: .destructive) {
                    deletePlot(id: id)
                    deletePlotCandidateID = nil
                }
                Button("Cancel", role: .cancel) { deletePlotCandidateID = nil }
            } message: { id in
                if let plot = plots.first(where: { $0.id == id }) {
                    let n = liveTrees(in: plot.id).count
                    Text("Delete Plot \(plot.plotNumber) and its \(n) tree\(n == 1 ? "" : "s")? This can't be undone.")
                }
            }
            // The press-and-hold planning menu is no longer a dialog at all
            // — it is a PIN dropped where the cruiser pressed, with the
            // choices in a callout over it (`planPin`, in
            // MapHomeScreen+Area.swift). A bottom action sheet asked "plan
            // a plot here" while pointing at nothing; anchored to the
            // press, the question and the ground it is about are one
            // object. The state (`mapPlanCoordinate`) and the flow through
            // "Pick on the map" are unchanged.
            //
            // The (+)'s two doors. Not a third path: "Pick on the map" arms
            // the press-and-hold above and nothing else.
            .confirmationDialog(
                "Start plot",
                isPresented: $presentingStartPlotChoice,
                titleVisibility: .visible
            ) {
                Button("Start here") {
                    // Unchanged behaviour: the AR sampling-ring screen,
                    // which records the centre from the fix available now.
                    armPlotSetup(editing: nil)
                    presentingPlotSetup = true
                }
                Button("Pick on the map") {
                    withAnimation(.easeOut(duration: 0.18)) {
                        selectedPinID = nil
                        awaitingMapPlanPress = true
                    }
                }
                Button("Cancel", role: .cancel) { }
            }
            // Delete a planned plot — the plan, never a measurement. Worded
            // so the cruiser can tell: no tally can be lost here, because a
            // planned plot has never held one.
            .alert("Delete planned plot?",
                   isPresented: Binding(
                       get: { deletePlannedCandidate != nil },
                       set: { if !$0 { deletePlannedCandidate = nil } }),
                   presenting: deletePlannedCandidate) { planned in
                Button("Delete planned plot", role: .destructive) {
                    deletePlanned(planned)
                    deletePlannedCandidate = nil
                }
                Button("Cancel", role: .cancel) { deletePlannedCandidate = nil }
            } message: { planned in
                Text("Delete the plan for Plot \(planned.plotNumber)? Nothing measured is affected — this plot has no readings yet.")
            }
            // A plan has no centre, so it gets its own refusal rather than
            // borrowing the one titled "Can't save the plot centre".
            .alert("Can't save the planned plot",
                   isPresented: Binding(
                       get: { planSaveRefusal != nil },
                       set: { if !$0 { planSaveRefusal = nil } })
            ) {
                Button("OK", role: .cancel) { planSaveRefusal = nil }
            } message: {
                Text(planSaveRefusal ?? "")
            }
            // Delete tree (peek) — the tree row + its photo.
            .alert("Delete tree?",
                   isPresented: Binding(
                       get: { deleteTreeCandidateID != nil },
                       set: { if !$0 { deleteTreeCandidateID = nil } }),
                   presenting: deleteTreeCandidateID) { id in
                Button("Delete tree", role: .destructive) {
                    deleteTree(id: id)
                    deleteTreeCandidateID = nil
                }
                Button("Cancel", role: .cancel) { deleteTreeCandidateID = nil }
            } message: { id in
                if let tree = treesByPlot.values.joined()
                    .first(where: { $0.id == id }) {
                    Text("Delete \(tree.displayTitle)? This removes it and its photo from the map. This can't be undone.")
                }
            }
    }

    // MARK: Plot creation (Start plot → sampling-ring AR component)

    #if os(iOS)
    var plotSetupCover: some View {
        NavigationStack {
            SamplingPlotScreen(onSaveCruisePlot: { radiusM in
                // FIELD REPORT F11 — the same screen now serves BOTH "place
                // the first plot" and "come back and change it". Which one
                // it is depends on whether the tally already has a plot, so
                // re-opening from the mini-map can never mint a duplicate
                // Plot N+1 out from under the cruiser.
                //
                // The map's plot overlay (MapHomeScreen+Plot.swift) is a
                // THIRD way in, and it means the same thing: `editingMapPlotID`
                // names the plot being edited, so Save must not mint a
                // duplicate here either.
                // Every RE-OPENED path has to be listed here. A path missing
                // from this test falls through to createCruisePlot and mints
                // a duplicate Plot N+1 out from under the cruiser —
                // `heightPlotSetup` (FIELD REPORT 12) is the newest one.
                //
                // The result is the REFUSAL the plot screen must show, or nil
                // when the save landed and it may close. See `editCruisePlot`
                // for why the refusal travels back here instead of raising the
                // map's `plotSaveRefusal` alert.
                if chainingPlotSetup || heightPlotSetup || editingMapPlotID != nil,
                   editableCruisePlot != nil {
                    return editCruisePlot(radiusM: radiusM)
                } else {
                    return createCruisePlot(radiusM: radiusM)
                }
            })
            .environmentObject(history)
            .environmentObject(settings)
        }
    }
    #endif

    /// The plot a re-opened setup session edits: the one the MAP's plot
    /// overlay named, else the one the tally is measuring into, else the
    /// active plot. nil ⇒ there is nothing to edit and Save creates
    /// instead.
    var editableCruisePlot: Plot? {
        if let id = editingMapPlotID, let hit = plots.first(where: { $0.id == id }) {
            return hit
        }
        if let id = chainPlotID, let hit = plots.first(where: { $0.id == id }) {
            return hit
        }
        return activePlot
    }

    /// FIELD REPORT F11 — apply a re-opened setup session to the EXISTING
    /// plot instead of creating a new one.
    ///
    /// Radius always applies. The CENTRE deliberately does not, unless the
    /// cruiser actually re-placed the ring: a radius-only edit that also
    /// re-stamped the centre would silently teleport the plot to wherever
    /// the cruiser happened to be standing, which is the worst kind of data
    /// loss — invisible. `ActiveSamplingPlot.place(...)` clears
    /// `linkedCruisePlotID`, so "still linked to this plot" is exactly the
    /// test for "the centre was not re-placed".
    ///
    /// RETURNS the refusal to show ON THE PLOT SCREEN, or nil when the save
    /// landed and that screen may close. It deliberately does NOT raise
    /// `plotSaveRefusal`: that alert is attached to the MAP body, and the plot
    /// setup screen is a cover over the map — reached from the cruise scan
    /// screens it is a cover over ANOTHER cover. A host that is still
    /// presenting a modal cannot show an alert, so from the two scan doors
    /// (`chainingPlotSetup`, `heightPlotSetup`) the refusal was raised and
    /// never seen: the radius was written, the centre was correctly refused,
    /// and the cruiser was told nothing. Android's `CruiseStartPlotScreen`
    /// has always kept this message on the plot screen itself and stayed up
    /// so it can be read and retried; this is the same shape, same words.
    /// `plotSaveRefusal` remains for `startPlannedPlotNow`, which is raised
    /// from the map with no cover in the way.
    func editCruisePlot(radiusM: Double) -> String? {
        guard var plot = editableCruisePlot else {
            return createCruisePlot(radiusM: radiusM)
        }
        plot.plotAreaAcres = Float(.pi * radiusM * radiusM / Units.squareMetersPerAcre)

        let store = ActiveSamplingPlot.shared
        let recentred = store.plot != nil && store.linkedCruisePlotID != plot.id
        // FRESHNESS-GATED, exactly as `createCruisePlot` below. A re-centre
        // writes a plot centre, so it is the same act and it answers to the
        // same rule: `latestSnapshot` is never cleared and
        // `LocationService.lastGlobalFix` is a static that outlives the
        // screen, so ungated they hand back the last fix that ever got
        // through — an hour old, a valley away — and this path would stamp
        // it as a real single fix. Moving a plot centre to yesterday's
        // position is the same invisible data loss the `recentred` test
        // exists to prevent, just arrived at from the other side.
        let fix = recentred
            ? FixFreshness.usable(
                location.latestSnapshot ?? LocationService.lastGlobalFix)
            : nil
        if let fix {
            plot.centerLat = fix.latitude
            plot.centerLon = fix.longitude
            // ONE fix, named as one. This path never opened an averaging
            // window, so it may not wear `gpsAveraged`, and the tier comes
            // from the single-fix rule rather than from `classify` with a
            // spread of zero it never measured.
            plot.positionSource = .gpsSingle
            plot.gpsNSamples = 1
            plot.gpsMedianHAccuracyM = Float(fix.horizontalAccuracyM)
            plot.gpsSampleStdXyM = 0
            // Still stored, still exported — just never shown (F9).
            plot.positionTier = GPSAveraging.classifySingleFix(
                horizontalAccuracyM: Float(fix.horizontalAccuracyM))
        }
        let refusedRecentre = recentred && fix == nil

        // The write is the whole point of the button, so a failed one is
        // reported in the cruiser's own words rather than swallowed by a
        // `try?` — same sentence as Android's `save()` catch.
        var storeError: String?
        do {
            _ = try environment.plotRepository.update(plot)
        } catch {
            storeError = "Couldn't save the plot: \(error.localizedDescription)"
        }
        let stored = storeError == nil
        if stored, !refusedRecentre {
            // Re-link so the mini-map trusts the AR-anchor path for YOU
            // against the ring the cruiser is actually looking at — but ONLY
            // when that ring is genuinely this plot's centre. On a refused
            // re-centre the stored centre stayed where it was, so linking
            // would draw YOU against a ring the plot was never moved to.
            // Left unlinked, the mini-map falls through to the GPS path
            // measured from the centre the plot actually has.
            ActiveSamplingPlot.shared.link(cruisePlotID: plot.id)
        }
        reloadCruise()
        // Nothing was written at all — say that, and say nothing about a
        // radius that did not land.
        if let storeError { return storeError }
        // A button that did not do what it looked like it did has to say so.
        // The radius edit landed; the re-placed ring did not become the new
        // centre, and without this the cruiser walks away believing it did.
        // Only reached when `stored`, so the sentence about the radius is only
        // said when the radius really was written.
        if refusedRecentre {
            return "No GPS fix — the plot keeps its recorded "
                + "centre. The radius was saved. Step out for sky and "
                + "try again."
        }
        return nil
    }

    /// Persist the placed ring as a cruise `Plot` in the current
    /// project (creating "Project N" on the fly if none exists — the
    /// benchmark's measure-first rule: setup never blocks measuring).
    /// The new plot is open, so it becomes the ACTIVE plot and the (+)
    /// morphs to "Add tree · Plot N". `ActiveSamplingPlot` stays placed
    /// (the sampling screen anchored it), so DBH/Height overlay the
    /// ring while measuring inside it.
    ///
    /// RETURNS the refusal to show ON THE PLOT SCREEN, or nil when the plot
    /// was created and that screen may close — see `editCruisePlot` for why
    /// the map's alert is not the place for it.
    func createCruisePlot(radiusM: Double) -> String? {
        let project = currentProject ?? autoCreateProject()
        guard let project else {
            return "Couldn't save the plot: there is no project to put it in."
        }
        // FRESHNESS-GATED, and REFUSED when there is nothing usable.
        //
        // This used to fall through to the MAP CAMERA position, which is
        // worse than an obviously-wrong coordinate: it is a real place, near
        // enough to look right, and every tree tallied into the plot
        // inherits it. A plot centre is the anchor for everything measured
        // in the plot, so the only honest answer when the app does not know
        // where it is, is to refuse. Android now refuses for the same
        // reason (it used to save (0, 0) tagged as the best GPS tier).
        guard let fix = FixFreshness.usable(
            location.latestSnapshot ?? LocationService.lastGlobalFix)
        else {
            return "No GPS fix — the plot centre would be saved "
                + "in the wrong place. Step out for sky and try again."
        }
        let number = ((try? environment.plotRepository
            .listByProject(project.id))?.map(\.plotNumber).max() ?? 0) + 1
        let areaAcres = Float(.pi * radiusM * radiusM / Units.squareMetersPerAcre)
        // ONE fix, named as one — see `PositionSource.gpsSingle`. Nothing on
        // this path opens an averaging window, so neither the source nor the
        // tier may be borrowed from the one that does.
        let tier = GPSAveraging.classifySingleFix(
            horizontalAccuracyM: Float(fix.horizontalAccuracyM))
        let plot = Plot(
            id: UUID(),
            projectId: project.id,
            plannedPlotId: nil,
            plotNumber: number,
            centerLat: fix.latitude,
            centerLon: fix.longitude,
            positionSource: .gpsSingle,
            positionTier: tier,
            gpsNSamples: 1,
            gpsMedianHAccuracyM: Float(fix.horizontalAccuracyM),
            gpsSampleStdXyM: 0,
            offsetWalkM: nil,
            slopeDeg: 0,
            aspectDeg: 0,
            plotAreaAcres: areaAcres,
            startedAt: Date(),
            closedAt: nil,
            closedBy: nil,
            notes: "",
            coverPhotoPath: nil,
            panoramaPath: nil)
        // The write is the whole point of the button, so a failed one is
        // reported rather than swallowed by a `try?` — same sentence as
        // Android's `save()` catch. Without this a storage error looked
        // exactly like a saved plot: the screen closed and the cruiser
        // started tallying into a plot that does not exist.
        var storeError: String?
        do {
            _ = try environment.plotRepository.create(plot)
            // Stamp the placed AR ring as THIS cruise plot's centre so
            // the scan screens' mini-map may use the anchor path (the
            // accurate one) for YOU while measuring into this plot.
            ActiveSamplingPlot.shared.link(cruisePlotID: plot.id)
            // A plot that has just come into existence is the one thing on
            // the map worth looking at, and the first question about it is
            // whether the cruiser is inside its boundary. Frame the ring.
            frameCamera(onPlotAt: CoordinateConversions.LatLon(
                latitude: fix.latitude, longitude: fix.longitude),
                        radiusM: radiusM)
        } catch {
            storeError = "Couldn't save the plot: \(error.localizedDescription)"
        }
        reloadCruise()
        return storeError
    }

    /// FIELD REPORT 17 — open a PLANNED plot on the fix that is live right
    /// now, with no averaging window in the way. Same conversion the
    /// averaging sheet's "Save centre" runs (so the planned pin is marked
    /// visited and the plot opens exactly as it always did); the only
    /// difference is in the position stamp the result carries, which says
    /// `gpsSingle` / one sample rather than borrowing the averaged label.
    ///
    /// REFUSES rather than guesses. With no fix the app still believes,
    /// there is nothing to put in `centerLat`/`centerLon` — and a plot
    /// centre is the anchor for every tree tallied into the plot, so the
    /// wrong one is worse than none. Same refusal, word for word, as the
    /// AR "Start plot" path.
    func startPlannedPlotNow(_ planned: PlannedPlot) {
        guard let project = currentProject else { return }
        guard let result = singleFixCentre(location.latestSnapshot) else {
            plotSaveRefusal = "No GPS fix — the plot centre would be saved "
                + "in the wrong place. Step out for sky and try again."
            return
        }
        do {
            let created = try convertPlannedToActivePlot(
                environment: environment,
                project: project,
                planned: planned,
                result: result)
            if navTargetPlannedID == planned.id { navTargetPlannedID = nil }
            HapticFeedback.play(.success)
            withAnimation(.easeOut(duration: 0.18)) {
                selectedPinID = "plot-\(created.id.uuidString)"
            }
            // Same framing as the AR "Start plot" path — a planned plot that
            // has just become real is still a new plot to stand inside.
            frameCamera(onPlotAt: CoordinateConversions.LatLon(
                latitude: created.centerLat, longitude: created.centerLon),
                        radiusM: plotRadiusM(created))
        } catch {
            plotSaveRefusal =
                "Storage error: \(error.localizedDescription). The centre was not saved — try again."
        }
        reloadCruise()
    }

    /// One-time naming is the project sheet's job; a cruiser who taps
    /// "Start plot" before naming anything still gets a project —
    /// auto-named, renameable later.
    func autoCreateProject() -> Project? {
        createProject(named: "Project \(projects.count + 1)")
    }

    @discardableResult
    func createProject(named name: String) -> Project? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let now = Date()
        // Calibration starts at the spec's identity values until the
        // cruiser runs Calibration.
        let project = Project(
            id: UUID(),
            name: trimmed,
            description: "",
            owner: "",
            createdAt: now,
            updatedAt: now,
            units: settings.unitSystem,
            breastHeightConvention: .uphill,
            slopeCorrection: true,
            lidarBiasMm: 0,
            depthNoiseMm: 5,
            dbhCorrectionAlpha: 0,
            dbhCorrectionBeta: 1,
            vioDriftFraction: 0.02)
        guard let created = try? environment.projectRepository.create(project)
        else { return nil }
        settings.currentCruiseProjectID = created.id
        reloadCruise()
        return created
    }

    // MARK: Add-tree quick-tally loop (diameter loop through the Accept path)

    /// "Add tree" enters the DIAMETER LOOP: the DBH cover saves a tree
    /// on every Accept, auto-increments the target number, and resets
    /// itself for the next trunk — no Height chain, no return to the
    /// map until the floating back. Per-tree height on demand lives on
    /// the tree peek / sample heights sheet instead.
    func startAddTree(in plot: Plot) {
        // The tally is switching to THIS plot, so a ring belonging to any
        // other one stops being the boundary being measured — and the DBH /
        // Height screens draw whatever ring is placed as their subdued
        // overlay. An "Add tree" from a plot peek can target an OLDER open
        // plot than the last-placed ring, which is exactly the case that
        // survives `reconcileSamplingRing` (both plots are open).
        samplingPlot.dropIfLinkedElsewhere(than: plot.id)
        chainPlotID = plot.id
        chainProjectID = plot.projectId
        chainDBHCalibration = calibration(from: try? environment.projectRepository.read(id: plot.projectId))
        chainTreeNumber = nextTreeNumber(in: plot.id)
        // Picked up from the plot the loop is entering, not carried over from
        // whatever was tallied last: re-entering Plot 2 after naming trees in
        // Plot 1 must continue PLOT 2's series. nil when this plot has never
        // been named, and the loop stays nameless until the pill is tapped.
        chainTreeName = nextTreeName(in: plot.id)
        chainTreeID = nil
        chainCaptureTarget = nil; chainExpectedTree = nil; chainCaptureSpecies = nil; chainUndo = nil
        chainCaptureNameEdited = false
        chainUIFlow = FieldUIFlowClock(kind: .dbh); chainCaptureRevision = UUID()
        withAnimation(.easeOut(duration: 0.18)) { selectedPinID = nil }
        presentingCruiseDBH = true
    }

    /// Tally pill → rename. Opens the field on the name the next tree would be
    /// saved under, so the common edit is a tweak rather than a retype.
    func beginTallyRename() {
        tallyNameDraft = chainTreeName ?? ""
        renamingTallyTree = true
    }

    /// Rename committed. An emptied field CLEARS the name rather than storing
    /// "": the tree then falls back to "Tree #<n>", which is the only way back
    /// to an unnamed tally once a series has been started.
    ///
    /// Trimmed before it is stored, exactly as the quick-measure chooser does
    /// in `lockChooserTree()` — the name is a join key for a split cruise, and
    /// a gloved thumb must not create " Plot3-T07" here and "Plot3-T07" there.
    func commitTallyRename() {
        let trimmed = tallyNameDraft
            .trimmingCharacters(in: .whitespacesAndNewlines)
        chainTreeName = trimmed.isEmpty ? nil : trimmed
        chainCaptureNameEdited = true
        renamingTallyTree = false
    }

    /// Height screen scoped to one EXISTING tree (tree peek / heights
    /// sheet). Reuses the tally plumbing: `chainTreeID` is the tree the
    /// accepted height lands on.
    func startScopedHeight(plotID: UUID, treeID: UUID) {
        scopedHeightPreparation?.cancel()
        scopedHeightPreparation = Task { @MainActor in
            do {
                let study = environment.fieldStudy
                await study.awaitPendingWrites(); try Task.checkCancellation()
                guard liveTrees(in: plotID).contains(where: { $0.id == treeID }) else { throw FieldStudyError.missing("inventory tree") }
                let target: FieldStudyTarget?
                if study.configuration.enabled {
                    guard study.loaded,study.error == nil else { throw FieldStudyError.missing("field-study archive") }
                    target = try FieldResultTargetBinding.resolve(resultIds: [treeID.uuidString],resultStore: "cruise",
                        studyId: study.configuration.studyId,records: study.measurements,targets: study.activeTargets)
                } else { target = nil }
                standaloneHeightFieldTarget = target
                chainPlotID = plotID; chainTreeID = treeID
                withAnimation(.easeOut(duration: 0.18)) { selectedPinID = nil }
                presentingCruiseHeight = true
            } catch is CancellationError { }
            catch { heightTargetFailure = error.localizedDescription }
        }
    }

    /// Restore a remeasured inventory snapshot, or delete an unchanged new
    /// row. Preserve all media and the original capture/timing journal.
    func undoLastTally() async throws {
        guard let undo = chainUndo,chainTreeID == undo.saved.id else { throw FieldStudyError.missing("Undo snapshot") }
        try await environment.fieldStudy.performInventoryUndo(undo)
        chainTreeID = nil
        chainUndo = nil; chainExpectedTree = undo.original
        chainCaptureTarget = chainFieldTarget; chainCaptureSpecies = undo.original?.speciesCode
        chainCaptureNameEdited = false
        reloadCruise()
        chainTreeNumber = undo.saved.treeNumber; chainTreeName = undo.saved.treeName
        chainCaptureRevision = UUID()
    }

    func retargetCruiseMeasurement(_ id: String) async throws {
        let origin = chainCaptureRevision
        guard let plotID = chainPlotID,presentingCruiseDBH else { throw CancellationError() }
        let study = environment.fieldStudy
        await study.awaitPendingWrites(); try Task.checkCancellation()
        guard study.loaded,study.error == nil,study.issues.isEmpty,study.configuration.enabled,
              let target = study.activeTargets.first(where: { $0.id == id }) else { throw FieldStudyError.missing("Study target") }
        let rows = try environment.treeRepository.listCurrentByPlot(plotID,includeDeleted: true)
        let scope = try FieldCruiseTargetBinding.resolve(target: target,plotId: plotID.uuidString,rows: rows.map {
            .init(id: $0.id.uuidString,plotId: $0.plotId.uuidString,treeNumber: $0.treeNumber,deleted: $0.deletedAt != nil)
        },records: study.measurements)
        let existing = try scope.existingRowId.flatMap { try environment.treeRepository.readCurrent(id: UUID(uuidString: $0)!) }
        if scope.existingRowId != nil,existing?.plotId != plotID || existing?.treeNumber != scope.treeNumber { throw FieldStudyError.conflict("Inventory scope changed") }
        try Task.checkCancellation()
        guard presentingCruiseDBH,chainPlotID == plotID,chainCaptureRevision == origin else { throw CancellationError() }
        try study.selectTarget(target.id)
        chainCaptureTarget = target; chainExpectedTree = existing; chainCaptureSpecies = existing?.speciesCode
        chainCaptureNameEdited = false
        chainTreeNumber = scope.treeNumber; chainTreeName = existing?.treeName ?? target.treeId
        chainCaptureRevision = UUID()
    }

    /// The project's REAL calibration — the cruise chain must never run
    /// on `.identity` when the project has wall/cylinder fits.
    func calibration(from project: Project?) -> ProjectCalibration {
        guard let project else { return .identity }
        return ProjectCalibration(
            depthNoiseMm: project.depthNoiseMm,
            dbhCorrectionAlpha: project.dbhCorrectionAlpha,
            dbhCorrectionBeta: project.dbhCorrectionBeta,
            dbhCalibrationEpoch: project.dbhCalibrationEpoch,
            vioDriftFraction: project.vioDriftFraction)
    }

    /// Plot mini-map payload for the plot the tally loop is measuring
    /// into: plot number + radius + centre fix, and the live trees
    /// tinted by confidence (warn for any yellow/red DBH or Height
    /// tier). The loop's Accept reloads the snapshot before advancing,
    /// so the widget gains each new dot immediately.
    ///
    /// EVERY live tree is handed over, including ones with no position
    /// at all. Filtering them out here is what used to make an unplaced
    /// tree indistinguishable from a plot with fewer trees in it; the
    /// map decides what it can draw (`PlotMiniMapInfo.placedTrees`) and
    /// the enlarged view tells the cruiser how many it had to leave out.
    func cruiseMiniMapInfo(plotID: UUID?) -> PlotMiniMapInfo? {
        guard let plotID,
              let plot = plots.first(where: { $0.id == plotID })
        else { return nil }
        let trees = liveTrees(in: plotID)
        let dots: [PlotMiniMapInfo.TreeDot] = trees.map { tree in
            let heightWarn = tree.heightConfidence.map { $0 != .green } ?? false
            return PlotMiniMapInfo.TreeDot(
                number: tree.treeNumber,
                name: tree.treeName,
                latitude: tree.latitude,
                longitude: tree.longitude,
                bearingFromCenterDeg: tree.bearingFromCenterDeg.map(Double.init),
                distanceFromCenterM: tree.distanceFromCenterM.map(Double.init),
                warn: tree.dbhConfidence != .green || heightWarn)
        }
        // No centre (cleared by the map overlay's "Remove plot") means no
        // ENU origin: the card falls back to the AR-anchor path for YOU
        // and drops the GPS-positioned tree dots, rather than laying the
        // plot out around null island.
        let hasCentre = plot.hasCentre
        return PlotMiniMapInfo(
            plotID: plot.id,
            plotNumber: plot.plotNumber,
            radiusM: plotRadiusM(plot),
            centerLat: hasCentre ? plot.centerLat : nil,
            centerLon: hasCentre ? plot.centerLon : nil,
            treeCount: trees.count,
            trees: dots,
            unitSystem: settings.unitSystem)
    }

    #if os(iOS)
    /// The cruise DIAMETER LOOP cover. Accept saves the tree through the
    /// existing path (calibration / GPS / photo / metadata), reloads the
    /// snapshot so the mini-map + border chip track the new dot, and
    /// advances the target number — the screen resets itself and shows
    /// the Undo toast. The floating back exits the loop.
    ///
    /// FIELD REPORT F10 — with `measureHeightAfterDiameter` on (the default)
    /// the accept ALSO opens Height for the tree just saved, presented over
    /// this screen so the tally survives underneath. Height's Accept and its
    /// Skip both come straight back here, already targeting the next tree.
    /// With the setting off the loop behaves exactly as it did.
    ///
    /// The top-right mini-map opens the enlarged plot view, whose "Edit
    /// plot" button lands here — also nested, so radius / centre stay
    /// editable after the first placement.
    ///
    /// WHY NESTED, not the dismiss-then-present two-step the quick-measure
    /// "Full measurement" chain uses: that chain ENDS at the map, this one
    /// has to come BACK to the tally. Re-presenting the tally cover would
    /// rebuild `DBHScanViewModel` and restart AR for every single tree.
    /// Nesting is safe because there is ONE AR session and it is refcounted:
    /// `ARKitSessionManager.attach` applies the incoming screen's
    /// configuration while the tally stays attached, and `detach` re-applies
    /// the survivor's — so closing Height (or plot setup) puts `.dbhScan`
    /// straight back. Each view model holds its own client token precisely
    /// for this overlap.
    var cruiseDBHCover: some View {
        NavigationStack {
            DBHScanScreen(
                viewModel: DBHScanViewModel(
                    calibration: chainDBHCalibration),
                onAccept: { result, meta in
                    // The save decides everything downstream. A FAILED create
                    // reports false, and the scan screen keeps the reading on
                    // screen under its "NOT saved" banner instead of the loop
                    // advancing as if a tree existed.
                    let stored = saveChainDBH(result, meta: meta)
                    if stored {
                        chainFieldTarget = meta.fieldTarget; chainFieldTargetTreeID = chainTreeID
                        chainFieldScope = meta.fieldScope
                        chainCaptureTarget = nil; chainExpectedTree = nil; chainCaptureSpecies = nil
                        chainCaptureNameEdited = false
                    }
                    reloadCruise()
                    if stored,let plotID = chainPlotID {
                        chainTreeNumber = nextTreeNumber(in: plotID)
                        // ONLY on a save that landed, and for the same reason
                        // the number can be recomputed unconditionally: a
                        // failed Accept wrote no row, so re-deriving from the
                        // plot would resolve the series WITHOUT the name the
                        // cruiser typed and quietly throw it away. Leaving it
                        // alone means the next Accept reuses it, which is what
                        // the pill is still promising on screen.
                        if stored {
                            chainTreeName = nextTreeName(in: plotID)
                        }
                    }
                    // Chain into Height for the tree that was just written.
                    // Gated on THIS save succeeding, not merely on
                    // `chainTreeID` being non-nil: that id is stale after a
                    // failure, and passing it on is how a height was recorded
                    // against the previous tree.
                    if stored, settings.measureHeightAfterDiameter,
                       chainTreeID != nil {
                        chainingHeight = true
                    }
                    return stored
                },
                cruisePlotInfo: cruiseMiniMapInfo(plotID: chainPlotID),
                tallyTreeNumber: chainTreeNumber,
                tallyTreeName: chainTreeName,
                onRenameTally: { beginTallyRename() },
                onUndoTally: { try await undoLastTally() },
                projectID: chainProjectID?.uuidString,
                fieldTarget: chainCaptureTarget,
                fieldTargetLocked: chainCaptureTarget != nil,
                uiFlow: chainUIFlow,
                onSelectFieldTarget: retargetCruiseMeasurement,
                initialSpeciesCode: chainCaptureSpecies,
                onEditPlot: {
                    // The setup session about to open rewrites the plot the
                    // tally is measuring into — a ring linked to any other
                    // plot is not this plot's centre and must not be read as
                    // a re-placement (see `armPlotSetup`).
                    armPlotSetup(editing: chainPlotID)
                    chainingPlotSetup = true
                })
            .id(chainCaptureRevision)
            .environmentObject(settings)
            // Tally pill → rename. An alert rather than a sheet: it is one
            // field, it must not disturb the AR session running underneath,
            // and it keeps the cruiser on the trunk they are already aiming
            // at. LOCKED strings — Android's dialog says the same words.
            .alert("Name this tree", isPresented: $renamingTallyTree) {
                TextField("e.g. Tree1", text: $tallyNameDraft)
                    .autocorrectionDisabled()
                Button("Save") { commitTallyRename() }
                Button("Cancel", role: .cancel) { renamingTallyTree = false }
            } message: {
                Text("Leave it empty and this tree goes back to \(TreeLabel.title(name: nil, number: chainTreeNumber)).")
            }
            .portraitFullScreenCover(isPresented: $chainingHeight,
                             onDismiss: { reloadCruise() }) {
                cruiseChainedHeightCover
            }
            .portraitFullScreenCover(isPresented: $chainingPlotSetup,
                             onDismiss: { reloadCruise() }) { plotSetupCover }
        }
    }

    /// Height for the tree the tally just saved (F10). Distinct from
    /// `cruiseHeightCover` only in how it closes: this one is nested over
    /// the diameter loop, so both Accept and Skip clear `chainingHeight`
    /// and drop back onto the tally rather than onto the map.
    var cruiseChainedHeightCover: some View {
        NavigationStack {
            HeightScanScreen(
                viewModel: HeightScanViewModel(
                    calibration: chainDBHCalibration),
                onAccept: { result, meta in
                    let stored = saveChainHeight(result, meta: meta)
                    if stored { chainingHeight = false }
                    return stored
                },
                onSkip: { chainingHeight = false },
                cruisePlotInfo: cruiseMiniMapInfo(plotID: chainPlotID),
                // Raw-capture join keys: the height session measures a KNOWN
                // tree, so its bundle must carry that tree's number.
                projectID: chainProjectID?.uuidString,
                treeNumber: chainHeightTreeNumber,
                fieldTarget: chainFieldTargetTreeID == chainTreeID ? chainFieldTarget : nil,
                fieldTargetLocked: true,
                fieldScope: chainFieldTargetTreeID == chainTreeID ? chainFieldScope : nil,
                allowsFieldTargetSelection: false,
                treeName: chainHeightTreeName,
                onEditPlot: {
                    armPlotSetup(editing: chainPlotID)
                    heightPlotSetup = true
                })
            .environmentObject(history)
            .environmentObject(settings)
            .portraitFullScreenCover(isPresented: $heightPlotSetup,
                             onDismiss: { reloadCruise() }) { plotSetupCover }
        }
    }

    var cruiseHeightCover: some View {
        NavigationStack {
            HeightScanScreen(
                viewModel: HeightScanViewModel(
                    calibration: calibration(from: currentProject)),
                onAccept: { result, meta in
                    // Dismiss ONLY when the height actually landed on the
                    // tree row. This used to pop unconditionally, so a
                    // dropped reading looked identical to a saved one and
                    // the tree peek kept showing DBH alone.
                    let stored = saveChainHeight(result, meta: meta)
                    if stored { presentingCruiseHeight = false }
                    return stored
                },
                cruisePlotInfo: cruiseMiniMapInfo(plotID: chainPlotID),
                // Raw-capture join keys: the height session measures a KNOWN
                // tree, so its bundle must carry that tree's number.
                projectID: currentProject?.id.uuidString,
                treeNumber: chainHeightTreeNumber,
                fieldTarget: standaloneHeightFieldTarget,
                fieldTargetLocked: true,
                allowsFieldTargetSelection: false,
                treeName: chainHeightTreeName,
                onEditPlot: {
                    armPlotSetup(editing: chainPlotID)
                    heightPlotSetup = true
                })
            .environmentObject(history)
            .environmentObject(settings)
            .portraitFullScreenCover(isPresented: $heightPlotSetup,
                             onDismiss: { reloadCruise() }) { plotSetupCover }
        }
    }

    /// Accepted DBH → create the cruise Tree. Species defaults to the
    /// plot's most recent species when the meta sheet was skipped
    /// (zero-typing rule); GPS + auto-photo arrive on the metadata.
    ///
    /// Returns TRUE only when the row actually reached the repository, and
    /// `chainTreeID` is left pointing at the created row ONLY then. FIELD FIX:
    /// the create was a bare `try?` with no else, so a failed write left the
    /// PREVIOUS tree's id in `chainTreeID` — harmless until the DBH → Height
    /// chain started reading it. The chain would then open Height on the older
    /// tree, and both `saveChainHeight` and the raw-capture join key
    /// `chainHeightTreeNumber` resolved to it, silently recording a height
    /// against the wrong tree. A failed diameter save must never open Height.
    @discardableResult
    func saveChainDBH(_ result: DBHResult,
                      meta: DBHScanScreen.ScanMetadata) -> Bool {
        guard let plotID = chainPlotID else {
            chainTreeID = nil
            return false
        }
        let now = Date()
        let species = meta.speciesCode ?? lastSpeciesCode(in: plotID) ?? ""
        let tree = Tree(
            id: meta.measurementId.flatMap(UUID.init(uuidString:)) ?? UUID(),
            plotId: plotID,
            treeNumber: chainTreeNumber,
            // The name the pill was showing when the cruiser accepted. nil is
            // the norm and stays the norm — an unnamed cruise tree is labelled
            // by number and exports an empty tree_name, as it always has.
            treeName: chainTreeName,
            speciesCode: species,
            status: .live,
            dbhCm: result.diameterCm,
            dbhMethod: result.method,
            dbhSigmaMm: result.sigmaRmm,
            dbhRmseMm: result.rmseMm,
            dbhCoverageDeg: result.arcCoverageDeg,
            dbhNInliers: result.nInliers,
            dbhConfidence: result.confidence,
            dbhIsIrregular: false,
            // Which estimator produced this diameter. Without it a corpus
            // mixing bracket and auto fits cannot be split at analysis time,
            // and the bracket is now the default path.
            dbhCaptureMode: meta.captureMode,
            // WHICH ESTIMATOR read this stem. The row keeps only the
            // diameter, so without this a number produced by the cylinder-
            // tangent inversion and one produced by the chord identity sit
            // side by side in a plot with nothing to tell them apart. A
            // TYPED diameter is left unstamped: no estimator produced it,
            // and nil is the field's word for that.
            dbhEstimatorEpoch: meta.captureMode == "typed"
                ? nil
                : DBHEstimator.estimatorEpoch,
            heightM: nil,
            heightMethod: nil,
            heightSource: nil,
            heightSigmaM: nil,
            heightDHM: nil,
            heightAlphaTopDeg: nil,
            heightAlphaBaseDeg: nil,
            heightConfidence: nil,
            // PLOT-LOCAL POSITION, both halves. Everything that draws a
            // tree relative to its plot (the mini-map card, the enlarged
            // plot view) PREFERS this pair over the tree's own GPS fix —
            // it is already in the plot's frame. Writing the distance and
            // leaving the bearing nil made that preferred source dead
            // code: the pair is only usable together, so every tree fell
            // through to the GPS branch. Both come off the same two
            // coordinates (the capture fix and the plot centre), which
            // are both in hand right here.
            bearingFromCenterDeg: bearingFromPlotCenter(plotID: plotID, meta: meta),
            distanceFromCenterM: distanceFromPlotCenter(plotID: plotID, meta: meta),
            boundaryCall: nil,
            crownClass: nil,
            damageCodes: meta.damageCodes,
            isMultistem: false,
            parentTreeId: nil,
            notes: meta.note,
            photoPath: meta.photoPath,
            rawScanPath: result.rawPointsPath,
            createdAt: now,
            updatedAt: now,
            deletedAt: nil,
            latitude: meta.latitude,
            longitude: meta.longitude,dbhMeasurementId: meta.measurementId)
        do {
            let created: Tree
            let previous = chainExpectedTree
            if let previous {
                var patch = try FieldCruiseTreeUpdate.dbh(previous: previous,measurement: tree,speciesOverride: meta.speciesCode)
                if chainCaptureNameEdited { patch.treeName = chainTreeName }
                try meta.fieldReceipt?.prepare(recordId: patch.id,store: "cruise",value: Double(patch.dbhCm),
                    inventoryReplacement: meta.fieldReceipt?.measurementId == nil ? nil : .init(tree: previous))
                created = try environment.treeRepository.replaceIfUnchanged(patch,expected: previous)
            } else {
                try meta.fieldReceipt?.prepare(recordId: tree.id,store: "cruise",value: Double(tree.dbhCm))
                created = try environment.treeRepository.createIfNumberFree(tree)
            }
            chainTreeID = created.id
            chainUndo = .init(original: previous,saved: created,measurementIds: meta.fieldReceipt?.measurementId.map { [$0] } ?? [])
            let superseded = environment.fieldStudy.measurements.filter {
                $0.kind == .dbh && $0.resultStore == "cruise" && $0.resultRecordId?.caseInsensitiveCompare(created.id.uuidString) == .orderedSame && $0.selection == .accepted
            }.compactMap { UUID(uuidString: $0.id) }
            meta.fieldReceipt?.confirm(recordId: created.id,store: "cruise",superseded: superseded)
            return true
        } catch {
            // The scoped tree is whatever this save wrote — and it wrote
            // nothing. Leaving the previous id in place is what let a height
            // land on the wrong tree.
            chainTreeID = nil
            return false
        }
    }

    /// Accepted Height → update the scoped tree (tree peek / heights
    /// sheet target).
    ///
    /// Returns TRUE only when the reading actually reached the row. FIELD FIX:
    /// this used to return Void and had three silent exits — no scoped tree
    /// (`chainTreeID` nil, e.g. after `undoLastTally()` or `startAddTree`), a
    /// row the repository could not read, and a `try?`-swallowed update error.
    /// The caller dismissed the cover straight afterwards regardless, so every
    /// one of those looked exactly like a successful save: the map came back,
    /// the tree peek still showed DBH alone, and nothing anywhere said the
    /// height had been thrown away. Each exit is now reported, and a
    /// successful write refreshes the snapshot the peek reads before the
    /// cover's own `onDismiss` gets a chance to race it.
    @discardableResult
    func saveChainHeight(_ result: HeightResult,
                         meta: HeightScanScreen.ScanMetadata) -> Bool {
        guard let id = chainTreeID else { return false }
        guard let previous = try? environment.treeRepository.readCurrent(id: id)
        else { return false }
        var tree = previous
        tree.heightM = result.heightM
        tree.heightMeasurementId = meta.measurementId
        tree.heightMethod = result.method
        tree.heightSource = "measured"
        tree.heightSigmaM = result.sigmaHm
        tree.heightDHM = result.dHm
        tree.heightAlphaTopDeg = result.alphaTopRad * 180 / .pi
        tree.heightAlphaBaseDeg = result.alphaBaseRad * 180 / .pi
        tree.heightConfidence = result.confidence
        if tree.photoPath == nil { tree.photoPath = meta.photoPath }
        if tree.latitude == nil {
            tree.latitude = meta.latitude
            tree.longitude = meta.longitude
        }
        tree.updatedAt = Date()
        do {
            try meta.fieldReceipt?.prepare(recordId: tree.id,store: "cruise",value: Double(result.heightM),
                inventoryReplacement: meta.fieldReceipt?.measurementId == nil ? nil : .init(tree: previous))
            let saved = try environment.treeRepository.replaceIfUnchanged(tree,expected: previous)
            if var undo = chainUndo,undo.saved == previous {
                undo.saved = saved
                if let measurementId = meta.fieldReceipt?.measurementId { undo.measurementIds.append(measurementId) }
                chainUndo = undo
            }
            let superseded = environment.fieldStudy.measurements.filter {
                $0.kind == .height && $0.resultStore == "cruise" && $0.resultRecordId?.caseInsensitiveCompare(tree.id.uuidString) == .orderedSame && $0.selection == .accepted
            }.compactMap { UUID(uuidString: $0.id) }
            meta.fieldReceipt?.confirm(recordId: tree.id,store: "cruise",superseded: superseded)
        } catch {
            return false
        }
        // Re-read the plot's trees NOW so the tree peek can never render the
        // pre-write snapshot of this tree.
        reloadCruise()
        return true
    }
    #endif

    func lastSpeciesCode(in plotID: UUID) -> String? {
        liveTrees(in: plotID)
            .sorted { $0.createdAt > $1.createdAt }
            .first { !$0.speciesCode.isEmpty }?
            .speciesCode
    }

    /// Horizontal metres between the capture fix and the plot centre —
    /// the tally sheet's hand-typed field, auto-computed.
    func distanceFromPlotCenter(plotID: UUID,
                                meta: DBHScanScreen.ScanMetadata) -> Float? {
        guard let lat = meta.latitude, let lon = meta.longitude,
              let plot = plots.first(where: { $0.id == plotID }),
              plot.hasCentre
        else { return nil }
        let d = CoordinateConversions.haversineMeters(
            CoordinateConversions.LatLon(latitude: lat, longitude: lon),
            CoordinateConversions.LatLon(latitude: plot.centerLat,
                                         longitude: plot.centerLon))
        return Float(d)
    }

    /// Compass bearing FROM the plot centre TO the capture fix, degrees
    /// clockwise from true north — the other half of the plot-local
    /// position stored on a tree, and the direction the mini-map and the
    /// enlarged plot view lay the tree's dot out along.
    ///
    /// Same two coordinates as `distanceFromPlotCenter`, same nil
    /// conditions: without a capture fix — or without a plot centre to
    /// measure from — there is no bearing to record, and a guessed one
    /// would place a stem somewhere it never stood.
    func bearingFromPlotCenter(plotID: UUID,
                               meta: DBHScanScreen.ScanMetadata) -> Float? {
        guard let lat = meta.latitude, let lon = meta.longitude,
              let plot = plots.first(where: { $0.id == plotID }),
              plot.hasCentre
        else { return nil }
        let bearing = CoordinateConversions.initialBearingDegrees(
            from: CoordinateConversions.LatLon(latitude: plot.centerLat,
                                               longitude: plot.centerLon),
            to: CoordinateConversions.LatLon(latitude: lat, longitude: lon))
        guard bearing.isFinite else { return nil }
        return Float(bearing)
    }

    // MARK: Plot peek (mock ②)

    static let cruisePeekTimeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "HH:mm"
        return df
    }()

    static let cruisePeekDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "d MMM · HH:mm"
        return df
    }()

    func plotRadiusM(_ plot: Plot) -> Double {
        sqrt(Double(plot.plotAreaAcres) * Units.squareMetersPerAcre / .pi)
    }

    func plotPeekCard(for plot: Plot) -> some View {
        let trees = liveTrees(in: plot.id)
        let stats = plotStats(for: plot, trees: trees)
        let isClosed = plot.closedAt != nil
        // Density basis follows the active unit system (imperial per acre,
        // metric per hectare) so the manual Units toggle wins; the engine
        // computes per acre, so scale for display.
        let areaUnit = settings.unitSystem.areaUnit
        let densityFactor = areaUnit.perAcreDensityFactor
        // Built here rather than inline: the header line and the four stat
        // cells together put the SwiftUI type-checker past its budget, and a
        // string that is composed before the body reads the same either way.
        let radiusLine = plotLengthLabel(plotRadiusM(plot), settings.unitSystem)
            + " radius · "
            + Self.cruisePeekTimeFormatter.string(from: plot.startedAt)
        let basalAreaValue = String(
            format: "%.1f",
            MeasurementFormatter.basalAreaDensity(
                m2PerAcre: Double(stats.baPerAcreM2), in: areaUnit))
        let meanDbhValue = MeasurementFormatter.entryText(
            MeasurementFormatter.diameterValue(cm: Double(stats.qmdCm),
                                               in: settings.unitSystem),
            fractionDigits: 1)
        return VStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 2)
                .fill(ForestixPalette.divider)
                .frame(width: 36, height: 4)
                .padding(.bottom, 10)

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Plot \(plot.plotNumber)")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(ForestixPalette.textPrimary)
                statusChip(closed: isClosed)
                Spacer(minLength: 4)
                // Same ring, same label as the plot banner and the plot menu —
                // one plot cannot have one radius where you tap it and another
                // where the banner shows it.
                Text(radiusLine)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(ForestixPalette.textTertiary)
                    .lineLimit(1)
            }
            .padding(.bottom, 10)

            // Live stats strip — the old PlotTally strip folded into
            // the peek. Per-acre expansion via the InventoryEngine.
            HStack(spacing: 0) {
                // Labels say what the number is. "BA"/"TPA"/"QMD" are index
                // abbreviations a cruiser is never taught anywhere in the
                // app; basal area is kept forestry vocabulary, so it is
                // spelled, not renamed. TPA also silently became TPH with
                // the units setting — the label now names the unit outright.
                // Basal area converts its NUMERATOR with the basis, not just
                // its suffix: the engine reports m²/acre, so an imperial cruise
                // that scaled only the denominator printed "m²/ac" — a unit no
                // cruise sheet uses and 10.76× off the ft²/ac the same app
                // shows for the same stand elsewhere. Mean DBH is a diameter
                // like the ones on the trees above it and follows the same
                // formatter they do.
                statCell("TREES", "\(stats.liveTreeCount)", nil, divided: true)
                statCell("BASAL AREA", basalAreaValue,
                         MeasurementFormatter.basalAreaDensityUnit(areaUnit), divided: true)
                statCell(areaUnit == .hectare ? "TREES/HA" : "TREES/AC",
                         String(format: "%.0f", Double(stats.tpa) * densityFactor),
                         areaUnit.densitySuffix, divided: true)
                statCell("MEAN DBH", meanDbhValue,
                         MeasurementFormatter.diameterUnit(settings.unitSystem),
                         divided: false)
            }
            .background(
                RoundedRectangle(cornerRadius: ForestixRadius.card,
                                 style: .continuous)
                    .stroke(ForestixPalette.divider, lineWidth: 1))

            VStack(spacing: ForestixSpace.xs) {
                if !isClosed {
                    Button {
                        startAddTree(in: plot)
                    } label: {
                        // Names the tree the button is about to open the tally
                        // on — the auto-incremented name when this plot has a
                        // series running, else "Tree #<next>".
                        Text("Add tree · " + TreeLabel.title(
                            name: nextTreeName(in: plot.id),
                            number: nextTreeNumber(in: plot.id)))
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(ForestixPalette.primaryInk)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, minHeight: 54)
                            .background(
                                RoundedRectangle(cornerRadius: ForestixRadius.card,
                                                 style: .continuous)
                                    .fill(ForestixPalette.primary))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(CruisePressableStyle())
                    .accessibilityIdentifier("cruiseMap.plotPeek.addTree")
                }

                // PLOT SAMPLE HEIGHTS — full-width secondary into the sample
                // heights sheet: the plot's measured (tree, DBH, height)
                // pairs + on-demand height measurement + the pooled-curve
                // status. LOCKED strings, see `plotHeightsLabel(in:)`.
                //
                // NAMED AS A SUBSAMPLE. It read "Heights" and a cruiser who
                // had just tapped a PLOT asked why heights were being offered
                // here and where diameter was — a fair question of a word
                // that looks like a heading. Which trees get a measured
                // height is a plot-level decision (the rest are imputed from
                // the H–D curve), which is why the row is here and why there
                // is correctly no diameter row beside it: every tree gets a
                // diameter through the tally.
                //
                // The count carries the target now, so "0 of 5" is worth
                // saying where "· 0 measured" was the word "none" dressed up
                // as a statistic. Where there is no target the row goes quiet
                // rather than inventing one.
                Button {
                    heightsSheetTarget = HeightsSheetTarget(plotID: plot.id)
                } label: {
                    Text(plotHeightsLabel(in: plot.id))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(ForestixPalette.textPrimary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(
                            RoundedRectangle(cornerRadius: ForestixRadius.control,
                                             style: .continuous)
                                .stroke(ForestixPalette.divider, lineWidth: 1))
                        .contentShape(Rectangle())
                }
                .buttonStyle(CruisePressableStyle())
                .accessibilityIdentifier("cruiseMap.plotPeek.heights")

                // SITE DESCRIPTION — slope, aspect, ground elevation, canopy
                // cover. It sits beside Sample heights because both are the
                // same kind of act: recording something about THIS PLOT that
                // the tally itself cannot see. "Add details" rather than a
                // second "Details" verb — the pair below opens the plot's
                // report, this one is where a cruiser writes the ground down.
                Button {
                    sitePlotTarget = SitePlotTarget(plotID: plot.id)
                } label: {
                    Text("Add details")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(ForestixPalette.textPrimary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(
                            RoundedRectangle(cornerRadius: ForestixRadius.control,
                                             style: .continuous)
                                .stroke(ForestixPalette.divider, lineWidth: 1))
                        .contentShape(Rectangle())
                }
                .buttonStyle(CruisePressableStyle())
                .accessibilityIdentifier("cruiseMap.plotPeek.addDetails")

                HStack(spacing: ForestixSpace.xs) {
                    if !isClosed {
                        Button {
                            closePlotCandidateID = plot.id
                        } label: {
                            Text("Close plot")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(ForestixPalette.textPrimary)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(
                                    RoundedRectangle(cornerRadius: ForestixRadius.control,
                                                     style: .continuous)
                                        .stroke(ForestixPalette.divider, lineWidth: 1))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(CruisePressableStyle())
                        .accessibilityIdentifier("cruiseMap.plotPeek.close")
                    }

                    Button {
                        pushed = .plotDetails(plot.id)
                    } label: {
                        Text("Details")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(ForestixPalette.textPrimary)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(
                                RoundedRectangle(cornerRadius: ForestixRadius.control,
                                                 style: .continuous)
                                    .stroke(ForestixPalette.divider, lineWidth: 1))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(CruisePressableStyle())
                    .accessibilityIdentifier("cruiseMap.plotPeek.details")
                }

                // Hard removal from the map (confirmed) — cascades the
                // plot's trees + photos, then the plot. Explicit button.
                Button(role: .destructive) {
                    deletePlotCandidateID = plot.id
                } label: {
                    Text("Delete plot")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(ForestixPalette.confidenceBad)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(
                            RoundedRectangle(cornerRadius: ForestixRadius.control,
                                             style: .continuous)
                                .stroke(ForestixPalette.confidenceBad.opacity(0.5),
                                        lineWidth: 1))
                        .contentShape(Rectangle())
                }
                .buttonStyle(CruisePressableStyle())
                .accessibilityIdentifier("cruiseMap.plotPeek.delete")
            }
            .padding(.top, ForestixSpace.sm)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(ForestixPalette.surface))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(ForestixPalette.divider, lineWidth: 1))
        .shadow(color: Color.black.opacity(0.22), radius: 14, y: -4)
        .padding(.horizontal, ForestixSpace.sm)
        .padding(.bottom, 20)
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .accessibilityIdentifier("cruiseMap.plotPeek")
    }

    /// One shared status colour everywhere (mock rule 5): active =
    /// accent, done = ok green — identical on pin, chip, list.
    func statusChip(closed: Bool) -> some View {
        let color = closed ? ForestixPalette.confidenceOk : ForestixPalette.accent
        return HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(closed ? "CLOSED" : "ACTIVE")
                .font(.system(size: 10, weight: .bold))
                .tracking(0.6)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(
            RoundedRectangle(cornerRadius: ForestixRadius.chip)
                .fill(color.opacity(0.12)))
    }

    func statCell(_ label: String, _ value: String,
                  _ unit: String?, divided: Bool) -> some View {
        VStack(spacing: 2) {
            Text(label)
                .font(.system(size: 9, weight: .bold))
                .tracking(0.7)
                .foregroundStyle(ForestixPalette.textTertiary)
                // Spelled-out labels ("BASAL AREA", "TREES/HA") are wider
                // than the old initialisms; scale rather than wrap so a
                // four-cell strip stays one line on a 360 pt phone.
                .lineLimit(1)
                .allowsTightening(true)
                .minimumScaleFactor(0.7)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value)
                    .font(.system(size: 14.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(ForestixPalette.textPrimary)
                if let unit {
                    Text(unit)
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .foregroundStyle(ForestixPalette.textTertiary)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 9)
        .overlay(alignment: .trailing) {
            if divided {
                Rectangle().fill(ForestixPalette.divider).frame(width: 0.5)
            }
        }
    }

    /// Live per-acre stats via the engine. Projects that skipped the
    /// formal cruise design get a synthesized fixed-area design — the
    /// engine only consults plotType/baf, and the expansion factor
    /// comes from the plot's own recorded area. Missing heights are
    /// estimated from the pooled H–D relation (plot pairs first, stand
    /// fallback) so the volume terms track the height sampling.
    func plotStats(for plot: Plot, trees: [Tree]) -> PlotStats {
        PlotStatsCalculator.compute(
            plot: plot,
            cruiseDesign: effectiveDesign(),
            trees: trees,
            species: speciesByCode,
            volumeEquations: [:],
            hdFits: pooledHDFits(plotTrees: trees))
    }

    // MARK: Pooled H–D relation (sample heights sheet + volume imputation)

    /// The plot peek's sample-heights row. Height is a SUBSAMPLE — every tree
    /// gets a diameter through the tally, only some get a measured height,
    /// and the rest are imputed from the fitted H–D curve — so the row is
    /// named as one, and it says how much of this plot's subsample is left.
    ///
    /// LOCKED strings "Sample heights" / "Sample heights · N of M" /
    /// "Sample heights · N measured". Android's `plotHeightsLabel` returns
    /// the same three.
    ///
    /// The target comes from `HeightSubsample`, the one owner of the rule, so
    /// the row can never ask for a different number than the flow that fills
    /// it. When the rule sets no target (`.none`) or asks nothing of this
    /// plot (an empty plot asks nothing), there is no denominator to show:
    /// the row falls back to the plain count, and to the bare name at zero.
    /// A fraction is never invented to fill the gap, and a plot with no trees
    /// never reads as work due.
    func plotHeightsLabel(in plotID: UUID) -> String {
        let progress = HeightSubsample.progress(
            rule: effectiveDesign().heightSubsampleRule,
            treesOnPlot: liveTrees(in: plotID))
        if let target = progress.target, target > 0 {
            return "Sample heights · \(progress.measured) of \(target)"
        }
        return progress.measured > 0
            ? "Sample heights · \(progress.measured) measured"
            : "Sample heights"
    }

    /// Fit-eligible (DBH, height) pairs — the same cleaning the engine
    /// applies (positive DBH, height above breast height).
    static func hdPairs(_ trees: [Tree]) -> [(dbhCm: Float, heightM: Float)] {
        trees.compactMap { tree in
            guard tree.deletedAt == nil, tree.dbhCm > 0,
                  let h = tree.heightM, h > 1.3 else { return nil }
            return (dbhCm: tree.dbhCm, heightM: h)
        }
    }

    /// POOLED Näslund fit via the existing engine (`HDModel.fit`), no
    /// species dimension: this plot's pairs when ≥3, else all loaded
    /// plots' pairs (stand fallback) when ≥3, else nil. The §7.4
    /// per-species machinery (n ≥ 8, persisted on plot close) is
    /// unchanged — this pooled relation is the early-tally bridge.
    func pooledHDFit(plotTrees: [Tree]) -> HDModel.Fit? {
        let plotPairs = Self.hdPairs(plotTrees)
        if plotPairs.count >= 3,
           let fit = try? HDModel.fit(observations: plotPairs, minN: 3) {
            return fit
        }
        let standPairs = Self.hdPairs(treesByPlot.values.flatMap { $0 })
        if standPairs.count >= 3,
           let fit = try? HDModel.fit(observations: standPairs, minN: 3) {
            return fit
        }
        return nil
    }

    /// Effective fit map for `PlotStatsCalculator`: the persisted §7.4
    /// per-species fits win; the pooled fit fills every species present
    /// on the plot (including the blank code) that lacks one — the
    /// Android PooledHeights.overlay contract.
    func pooledHDFits(plotTrees: [Tree]) -> [String: HDModel.Fit] {
        var out: [String: HDModel.Fit] = [:]
        if let project = currentProject,
           let persisted = try? environment.hdFitRepository
               .listByProject(project.id) {
            for fit in persisted {
                if let f = HDModel.Fit.fromCoefficients(
                    fit.coefficients, nObs: fit.nObs, rmse: fit.rmse) {
                    out[fit.speciesCode] = f
                }
            }
        }
        if let pooled = pooledHDFit(plotTrees: plotTrees) {
            for code in Set(plotTrees.map(\.speciesCode)) where out[code] == nil {
                out[code] = pooled
            }
        }
        return out
    }

    func effectiveDesign() -> CruiseDesign {
        CruiseDesignFallback.effective(
            forProjectID: currentProject?.id,
            repository: environment.cruiseDesignRepository)
    }

    /// Toggle a planned plot's `skipped` flag (inaccessible — cliff, water,
    /// private land). Mirrors RecordCentreSheet's mutate → persist → refresh:
    /// a skipped plot stays visible (still in `plannedPlots`, since skipped is
    /// not visited) but is excluded from the (+)'s running order and renders
    /// with the warn tint + "SKIP" badge.
    // MARK: Planning on the map (press and hold)

    /// Where every hand-drawn coordinate enters the app — in BOTH modes; the
    /// menu it raises is what narrows (see the dialog above).
    ///
    /// A press with a MOVE armed relocates that plan and nothing else — the
    /// cruiser asked one question ("where should this be instead?") and gets
    /// no menu in the middle of answering it. That branch is cruise-only: a
    /// planned plot exists only in the cruise world, and an arm that outlived
    /// a mode flip must not relocate a plan from a map no longer showing it.
    func handleMapLongPress(at coordinate: CoordinateConversions.LatLon) {
        // A press while an outline is being dragged belongs to that outline:
        // raising a planning menu mid-edit would offer to start something
        // else on top of unsaved work.
        guard areaDraft == nil else { return }
        if isCruiseMode, let id = movingPlannedID {
            movePlanned(id: id, to: coordinate)
            return
        }
        withAnimation(.easeOut(duration: 0.18)) {
            selectedPinID = nil
            selectedAreaID = nil
        }
        mapPlanCoordinate = coordinate
    }

    /// The number a newly planned plot takes: one past the highest number
    /// ALREADY SPOKEN FOR, planned or real.
    ///
    /// Both sets have to be consulted because a planned plot carries its
    /// number into the Plot it becomes (`convertPlannedToActivePlot`), so a
    /// plan numbered off the planned list alone would collide with an
    /// ad-hoc plot started earlier in the day — two "Plot 4"s in one
    /// project, indistinguishable in every export.
    func nextPlotNumber() -> Int {
        let planned = plannedPlots.map(\.plotNumber).max() ?? 0
        let real = plots.map(\.plotNumber).max() ?? 0
        return max(planned, real) + 1
    }

    /// Drop a PlannedPlot where the cruiser pressed.
    ///
    /// The coordinate is stamped `.manual` and stays in `plannedLat` /
    /// `plannedLon`. It is an INTENTION: no fix is read here, nothing is
    /// measured, and the plot this becomes will take its centre from the
    /// arrival fix instead (`startPlannedPlotNow`). Keeping the drawn point
    /// and the arrival fix apart is the whole reason both are stored.
    func planPlot(at coordinate: CoordinateConversions.LatLon) {
        let project = currentProject ?? autoCreateProject()
        guard let project else {
            planSaveRefusal = "Couldn't plan the plot: there is no project to put it in."
            return
        }
        let planned = PlannedPlot(
            id: UUID(),
            projectId: project.id,
            // No stratum: a finger on a map is not inside a stratum the app
            // knows about, and guessing one from a boundary would file this
            // plot under a stratum the cruiser never chose.
            stratumId: nil,
            plotNumber: nextPlotNumber(),
            plannedLat: coordinate.latitude,
            plannedLon: coordinate.longitude,
            visited: false,
            skipped: false,
            plannedSource: .manual)
        do {
            _ = try environment.plannedPlotRepository.create(planned)
            HapticFeedback.play(.success)
            reloadCruise()
            // Open its peek straight away: the plan is only useful once the
            // cruiser can navigate to it, and that is one tap inside here.
            withAnimation(.easeOut(duration: 0.18)) {
                selectedPinID = "pplot-\(planned.id.uuidString)"
            }
        } catch {
            planSaveRefusal =
                "Storage error: \(error.localizedDescription). The planned plot was not saved — try again."
        }
    }

    /// Move an existing plan to where the cruiser just pressed.
    ///
    /// Re-stamps `.manual` whatever laid the point down first: after this the
    /// coordinate IS a drawn one, and a generator's provenance left in place
    /// would be a claim about a point the generator never produced.
    func movePlanned(id: UUID, to coordinate: CoordinateConversions.LatLon) {
        movingPlannedID = nil
        guard var planned = plannedPlots.first(where: { $0.id == id }) else { return }
        planned.plannedLat = coordinate.latitude
        planned.plannedLon = coordinate.longitude
        planned.plannedSource = .manual
        do {
            _ = try environment.plannedPlotRepository.update(planned)
            HapticFeedback.play(.success)
            reloadCruise()
            withAnimation(.easeOut(duration: 0.18)) {
                selectedPinID = "pplot-\(planned.id.uuidString)"
            }
        } catch {
            planSaveRefusal =
                "Storage error: \(error.localizedDescription). The planned plot was not moved — try again."
        }
    }

    /// Delete a plan. Nothing measured can be lost: a PlannedPlot holds no
    /// trees and no centre, and the moment it becomes a real plot it stops
    /// being reachable from here (the pin turns solid).
    func deletePlanned(_ planned: PlannedPlot) {
        do {
            try environment.plannedPlotRepository.delete(id: planned.id)
        } catch {
            planSaveRefusal =
                "Storage error: \(error.localizedDescription). The planned plot was not deleted — try again."
            return
        }
        if navTargetPlannedID == planned.id { navTargetPlannedID = nil }
        if movingPlannedID == planned.id { movingPlannedID = nil }
        if selectedPinID == "pplot-\(planned.id.uuidString)" {
            withAnimation(.easeOut(duration: 0.18)) { selectedPinID = nil }
        }
        reloadCruise()
    }

    /// The armed-gesture banner. Names the plot being moved, because a move
    /// and a fresh plan look identical once the finger is down.
    var mapPlanPromptBanner: some View {
        HStack(spacing: ForestixSpace.xs) {
            Text(mapPlanPromptText)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ForestixPalette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button {
                withAnimation(.easeOut(duration: 0.18)) {
                    awaitingMapPlanPress = false
                    movingPlannedID = nil
                }
            } label: {
                Text("Cancel")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(ForestixPalette.primary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: ForestixRadius.control,
                             style: .continuous)
                .fill(ForestixPalette.surface))
        .overlay(
            RoundedRectangle(cornerRadius: ForestixRadius.control,
                             style: .continuous)
                .stroke(ForestixPalette.divider, lineWidth: 1))
        .padding(.horizontal, ForestixSpace.sm)
        .accessibilityIdentifier("cruiseMap.planPrompt")
    }

    private var mapPlanPromptText: String {
        if let id = movingPlannedID,
           let planned = plannedPlots.first(where: { $0.id == id }) {
            return "Press and hold the map to move Plot \(planned.plotNumber)."
        }
        return "Press and hold the map to plan a plot."
    }

    /// A newly-skipped plot drops out of the (+)'s running order, so any
    /// dashed guide armed at it is cleared: the guide is what the (+) aims
    /// at while it is up, and a plot documented as unreachable is not
    /// somewhere to be sent. Android does the same in `skipPlanned`.
    func setPlannedSkipped(_ planned: PlannedPlot, _ value: Bool) {
        var p = planned
        p.skipped = value
        _ = try? environment.plannedPlotRepository.update(p)
        if value, navTargetPlannedID == planned.id { navTargetPlannedID = nil }
        reloadCruise()
    }

    /// Stamp closedAt — the ring turns done-green. Validation lives in
    /// Details (PlotSummaryScreen); the peek's close is one confirm.
    func closePlot(id: UUID) {
        guard var plot = plots.first(where: { $0.id == id }) else { return }
        plot.closedAt = Date()
        plot.closedBy = "field"
        _ = try? environment.plotRepository.update(plot)
        reloadCruise()
    }

    /// Hard-remove a plot AND its trees from the map (peek "Delete plot").
    /// Cascades every tree row (including soft-deleted, so no orphans) and
    /// its photo, then the plot row. The pin/peek dismiss after.
    func deletePlot(id: UUID) {
        let trees = (try? environment.treeRepository
            .listByPlot(id, includeDeleted: true)) ?? []
        for tree in trees {
            if let photo = tree.photoPath { MeasurePhotoStore.delete(photo) }
            try? environment.treeRepository.hardDelete(id: tree.id)
        }
        try? environment.plotRepository.delete(id: id)
        withAnimation(.easeOut(duration: 0.18)) { selectedPinID = nil }
        reloadCruise()
    }

    /// Hard-remove a single cruise tree (tree peek "Delete tree") and its
    /// photo — the user wants it gone from the map, not soft-deleted. Pin/
    /// peek dismiss after.
    func deleteTree(id: UUID) {
        if let tree = try? environment.treeRepository.read(id: id,
                                                           includeDeleted: true),
           let photo = tree.photoPath {
            MeasurePhotoStore.delete(photo)
        }
        try? environment.treeRepository.hardDelete(id: id)
        withAnimation(.easeOut(duration: 0.18)) { selectedPinID = nil }
        reloadCruise()
    }

    // MARK: Tree peek (mock ④)

    func treePeekCard(for tree: Tree) -> some View {
        let system = settings.unitSystem
        let plot = plots.first { $0.id == tree.plotId }
        return VStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 2)
                .fill(ForestixPalette.divider)
                .frame(width: 36, height: 4)
                .padding(.bottom, 10)

            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(tree.speciesCode.isEmpty
                     ? tree.displayTitle
                     : "\(tree.displayTitle) · \(RegionalSpecies.name(forCode: tree.speciesCode))")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(ForestixPalette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(peekTreeSubtitle(tree, plot: plot))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(ForestixPalette.textTertiary)
                    .lineLimit(1)
            }
            .padding(.bottom, 10)

            HStack(alignment: .top, spacing: ForestixSpace.sm) {
                // Tappable thumbnail → the app's one full-screen viewer
                // (reuses the MeasurePhotoStore path); disabled with no
                // photo. A cruise Tree row carries a SINGLE photo path, so
                // this opens one page and shows no counter.
                Button {
                    let pages = MeasurePhotoPage.pages(
                        forCruiseTree: tree.photoPath,
                        title: tree.speciesCode.isEmpty
                            ? tree.displayTitle
                            : "\(tree.displayTitle) · \(RegionalSpecies.name(forCode: tree.speciesCode))",
                        subtitle: peekTreeSubtitle(tree, plot: plot))
                    cruisePhotoContext = PhotoViewerContext(pages: pages)
                } label: {
                    cruisePhotoThumb(tree.photoPath)
                }
                .buttonStyle(CruisePressableStyle())
                .disabled(tree.photoPath == nil)
                .accessibilityLabel("View photo")
                .accessibilityIdentifier("cruiseMap.treePeek.photoThumb")
                // DBH + HEIGHT only — there is deliberately no CROWN row.
                // The quick-measure peek has one because QuickMeasureEntry
                // carries a `.crown` kind; the cruise Tree has no crown
                // width/height fields, and both platforms hide "Measure
                // crown" inside a cruise-scoped Height session for exactly
                // that reason, so a crown can never exist for a cruise tree.
                // Android's cruise peek matches (DBH + HEIGHT).
                VStack(spacing: 0) {
                    metricRow(
                        label: "DBH",
                        value: MeasurementFormatter.diameter(cm: Double(tree.dbhCm),
                                                             in: system),
                        tier: tree.dbhConfidence.rawValue,
                        explains: .diameter,
                        divided: tree.heightM != nil)
                    if let h = tree.heightM {
                        metricRow(
                            label: "HEIGHT",
                            value: MeasurementFormatter.height(m: Double(h),
                                                               in: system),
                            tier: tree.heightConfidence?.rawValue ?? "green",
                            explains: .height,
                            divided: false)
                    }
                }
                .frame(maxWidth: .infinity)
            }

            // Post-hoc detail chips — read-only here; "Edit this tree" is
            // the editor. Never a gate.
            HStack(spacing: 6) {
                detailChip("SPECIES", tree.speciesCode.isEmpty
                           ? "—" : RegionalSpecies.name(forCode: tree.speciesCode))
                detailChip("STATUS", statusLabel(tree.status))
                detailChip("DAMAGE", tree.damageCodes.isEmpty
                           ? "None" : tree.damageCodes.joined(separator: ","))
                Spacer(minLength: 0)
            }
            .padding(.top, 11)

            VStack(spacing: ForestixSpace.xs) {
                HStack(spacing: ForestixSpace.xs) {
                    // Per-tree height on demand — opens the Height screen
                    // scoped to THIS tree (the tally loop records diameters
                    // only).
                    Button {
                        startScopedHeight(plotID: tree.plotId, treeID: tree.id)
                    } label: {
                        Text("Measure height")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(ForestixPalette.textPrimary)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(
                                RoundedRectangle(cornerRadius: ForestixRadius.control,
                                                 style: .continuous)
                                    .stroke(ForestixPalette.divider, lineWidth: 1))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(CruisePressableStyle())
                    .accessibilityIdentifier("cruiseMap.treePeek.measureHeight")

                    Button {
                        pushed = .treeDetails(tree.id)
                    } label: {
                        Text("Edit this tree")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(ForestixPalette.primaryInk)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(
                                RoundedRectangle(cornerRadius: ForestixRadius.control,
                                                 style: .continuous)
                                    .fill(ForestixPalette.primary))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(CruisePressableStyle())
                    .accessibilityIdentifier("cruiseMap.treePeek.edit")
                }

                // Hard removal from the map (confirmed) — the tree row +
                // its photo. Explicit button, never long-press.
                Button(role: .destructive) {
                    deleteTreeCandidateID = tree.id
                } label: {
                    Text("Delete tree")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(ForestixPalette.confidenceBad)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(
                            RoundedRectangle(cornerRadius: ForestixRadius.control,
                                             style: .continuous)
                                .stroke(ForestixPalette.confidenceBad.opacity(0.5),
                                        lineWidth: 1))
                        .contentShape(Rectangle())
                }
                .buttonStyle(CruisePressableStyle())
                .accessibilityIdentifier("cruiseMap.treePeek.delete")
            }
            .padding(.top, ForestixSpace.sm)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(ForestixPalette.surface))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(ForestixPalette.divider, lineWidth: 1))
        .shadow(color: Color.black.opacity(0.22), radius: 14, y: -4)
        .padding(.horizontal, ForestixSpace.sm)
        .padding(.bottom, 20)
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .accessibilityIdentifier("cruiseMap.treePeek")
    }

    func peekTreeSubtitle(_ tree: Tree, plot: Plot?) -> String {
        var parts: [String] = []
        if let plot { parts.append("Plot \(plot.plotNumber)") }
        parts.append(Self.cruisePeekDateFormatter.string(from: tree.createdAt))
        return parts.joined(separator: " · ")
    }

    func statusLabel(_ status: TreeStatus) -> String {
        switch status {
        case .live:         return "Live"
        case .deadStanding: return "Dead standing"
        case .deadDown:     return "Dead down"
        case .cull:         return "Cull"
        }
    }

    // Peek display carries the value only; ±σ is deliberately NOT shown
    // here (the tree record / CSV / FieldLog keep it).
    func metricRow(label: String, value: String,
                   tier: String, explains: TierExplainer.Kind,
                   divided: Bool) -> some View {
        HStack(spacing: ForestixSpace.xs) {
            Text(label)
                .font(.system(size: 10, weight: .bold))
                .tracking(0.7)
                .foregroundStyle(ForestixPalette.textTertiary)
                .frame(width: 52, alignment: .leading)
            Text(value)
                .font(.system(size: 14.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(ForestixPalette.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Spacer(minLength: 4)
            // The grade is a criterion, not a mood: tapping it opens the
            // same explainer the per-tree report and the quick peek open,
            // scoped to the measurement this row is showing.
        }
        .padding(.vertical, 6)
        .overlay(alignment: .bottom) {
            if divided {
                Rectangle().fill(ForestixPalette.divider).frame(height: 0.5)
            }
        }
    }

    func detailChip(_ label: String, _ value: String) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.system(size: 9, weight: .bold))
                .tracking(0.5)
                .foregroundStyle(ForestixPalette.textTertiary)
            Text(value)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(ForestixPalette.textPrimary)
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(ForestixPalette.divider, lineWidth: 1))
    }

    func cruisePhotoThumb(_ name: String?) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: ForestixRadius.card, style: .continuous)
                .fill(ForestixPalette.surfaceRaised)
            if let name {
                CruisePhotoThumbnail(name: name)
            } else {
                Image(systemName: "photo")
                    .font(.system(size: 22, weight: .regular))
                    .foregroundStyle(ForestixPalette.textTertiary)
            }
        }
        .frame(width: 96, height: 96)
        .clipShape(RoundedRectangle(cornerRadius: ForestixRadius.card,
                                    style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: ForestixRadius.card, style: .continuous)
                .stroke(ForestixPalette.divider, lineWidth: 1))
    }

    // MARK: Planned-plot peek + map navigation (mock ⑦)

    /// The dashed you→plot guide — non-nil only while navigating AND
    /// holding a fix the app still believes. The map draws the line; the
    /// home floats the live distance chip over it.
    ///
    /// The line STARTS AT THE CRUISER, so its near end is a drawn
    /// position and goes through the same `FixFreshness` gate as the
    /// you-dot and the inside/outside verdict. With a stale fix the whole
    /// guide disappears rather than anchoring itself — and printing a
    /// live distance from — a place the cruiser left ten minutes ago.
    var navGuide: BasemapGuideLine? {
        guard let id = navTargetPlannedID,
              let planned = plannedPlots.first(where: { $0.id == id }),
              let fix = FixFreshness.usable(location.latestSnapshot)
        else { return nil }
        return BasemapGuideLine(
            from: CoordinateConversions.LatLon(latitude: fix.latitude,
                                               longitude: fix.longitude),
            to: CoordinateConversions.LatLon(latitude: planned.plannedLat,
                                             longitude: planned.plannedLon),
            color: ForestixPalette.accent)
    }

    /// Floating live distance chip pinned to the guide line's midpoint
    /// (clamped into the viewport so it stays readable when the plot is
    /// off-screen). Updates with every fix and camera change.
    var distanceChipOverlay: some View {
        GeometryReader { geo in
            if let guide = navGuide {
                let a = BasemapMapView.screenPoint(
                    latitude: guide.from.latitude,
                    longitude: guide.from.longitude,
                    camera: camera, viewportSize: geo.size)
                let b = BasemapMapView.screenPoint(
                    latitude: guide.to.latitude,
                    longitude: guide.to.longitude,
                    camera: camera, viewportSize: geo.size)
                let mid = CGPoint(
                    x: min(max((a.x + b.x) / 2, 60), geo.size.width - 60),
                    y: min(max((a.y + b.y) / 2, 130), geo.size.height - 130))
                let metres = CoordinateConversions.haversineMeters(guide.from,
                                                                   guide.to)
                Text(Self.distanceLabel(metres, settings.unitSystem))
                    .font(.system(size: 11, weight: .heavy, design: .monospaced))
                    .foregroundStyle(ForestixPalette.textPrimary)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(ForestixPalette.surface))
                    .overlay(Capsule().stroke(ForestixPalette.divider,
                                              lineWidth: 1))
                    .shadow(color: Color.black.opacity(0.18), radius: 4, y: 2)
                    .position(mid)
                    .accessibilityLabel("Distance to plot "
                        + Self.distanceLabel(metres, settings.unitSystem))
                    .accessibilityIdentifier("cruiseMap.navChip")
            }
        }
        // Match the map's coordinate space — it draws edge-to-edge, so
        // the projection maths must use the same full-screen viewport.
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    /// How far the cruiser still has to walk. A PACING instruction, so it goes
    /// through `navDistance` rather than `distance` — and through the unit
    /// system, because a cruiser who paces in feet cannot use "142 m" for
    /// anything without doing arithmetic on a hillside.
    static func distanceLabel(_ metres: Double, _ system: UnitSystem) -> String {
        MeasurementFormatter.navDistance(m: metres, in: system)
    }

    /// Arrival = within 5 m of the navigated plot: one haptic pulse
    /// (the same arrival pattern the retired navigation screen used),
    /// then the guide clears itself.
    func checkNavArrival(_ snap: CLLocationSnapshot?) {
        guard let snap,
              let id = navTargetPlannedID,
              let planned = plannedPlots.first(where: { $0.id == id })
        else { return }
        let d = GeoMath.distanceM(
            fromLat: snap.latitude, fromLon: snap.longitude,
            toLat: planned.plannedLat, toLon: planned.plannedLon)
        if d <= 5 {
            HapticFeedback.play(.arrival)
            withAnimation(.easeOut(duration: 0.25)) {
                navTargetPlannedID = nil
            }
        }
    }

    /// Peek for a hollow dashed pin: live distance · bearing from the
    /// current fix, then the PAIR — "Start plot now" (opens the plot on that
    /// fix, field report 17) and "Navigate" (toggles the map guide), both in
    /// primary treatment because they are the two things a cruiser standing
    /// in front of this pin actually does. Replaces NavigationScreen.
    ///
    /// "Set plot centre (GPS)" used to sit between them, in the outlined
    /// primary this card now gives Navigate. Field feedback: the 60 s
    /// averaging window was worse than not having it — a cruiser who has
    /// already walked to the plot spends a minute standing still under a
    /// canopy that will not give them a better fix.
    func plannedPeekCard(for planned: PlannedPlot) -> some View {
        let navigating = navTargetPlannedID == planned.id
        return VStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 2)
                .fill(ForestixPalette.divider)
                .frame(width: 36, height: 4)
                .padding(.bottom, 10)

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Plot \(planned.plotNumber) (planned)")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(ForestixPalette.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                if planned.skipped { skippedChip } else { plannedChip }
                Spacer(minLength: 4)
            }
            .padding(.bottom, 6)

            HStack(spacing: ForestixSpace.xs) {
                Text("FROM YOU")
                    .font(.system(size: 10, weight: .bold))
                    .tracking(0.7)
                    .foregroundStyle(ForestixPalette.textTertiary)
                    .frame(width: 72, alignment: .leading)
                Text(plannedRangeText(planned))
                    .font(.system(size: 14.5, weight: .semibold,
                                  design: .monospaced))
                    .foregroundStyle(ForestixPalette.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Spacer(minLength: 4)
            }
            .padding(.vertical, 6)

            VStack(spacing: ForestixSpace.xs) {
                // FIELD REPORT 17 — the plot opens on the fix that is live
                // right now, with no window to sit out. The FROM YOU row
                // directly above is the check that makes this safe: it is
                // the cruiser's own reading of whether they are standing at
                // the plot or looking at it from the far side of a draw.
                Button {
                    startPlannedPlotNow(planned)
                } label: {
                    Text("Start plot now")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(ForestixPalette.primaryInk)
                        .frame(maxWidth: .infinity, minHeight: 54)
                        .background(
                            RoundedRectangle(cornerRadius: ForestixRadius.card,
                                             style: .continuous)
                                .fill(ForestixPalette.primary))
                        .contentShape(Rectangle())
                }
                .buttonStyle(CruisePressableStyle())
                .accessibilityIdentifier("cruiseMap.plannedPeek.startNow")

                // THE OTHER HALF OF THE PAIR — same 54 pt outlined primary
                // the removed averaging button had, so walking to the plot
                // and opening it read as the two things this card is for.
                // While the guide is up it takes the accent instead: the
                // outline is what says "tapping this stops it".
                Button {
                    withAnimation(.easeOut(duration: 0.2)) {
                        navTargetPlannedID = navigating ? nil : planned.id
                    }
                } label: {
                    Text("Navigate")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(navigating ? ForestixPalette.accent
                                                    : ForestixPalette.primary)
                        .frame(maxWidth: .infinity, minHeight: 54)
                        .background(
                            RoundedRectangle(cornerRadius: ForestixRadius.card,
                                             style: .continuous)
                                .stroke(navigating ? ForestixPalette.accent
                                                   : ForestixPalette.primary,
                                        lineWidth: 1.5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(CruisePressableStyle())
                .accessibilityLabel(navigating ? "Stop navigating"
                                               : "Navigate to plot")
                .accessibilityIdentifier("cruiseMap.plannedPeek.navigate")

                // Skip toggle — an EXPLICIT cruiser action (unlike `visited`,
                // which flips implicitly when the plot is opened). "Skip this
                // plot" documents a cliff/water/private-land plot so
                // navigation passes over it; "Unskip this plot" undoes it.
                //
                // It read "Mark unreachable" / "Restore plot", which is
                // office language: nobody in the field says they marked a
                // plot unreachable, they say they skipped it. "Restore" was
                // the worse of the two — it is the word for bringing back
                // something deleted, and nothing here was ever deleted. Every
                // action stays up on a skipped plot, because "can't reach it"
                // is a judgement a cruiser is allowed to revise after lunch.
                Button {
                    if planned.skipped {
                        setPlannedSkipped(planned, false)
                    } else {
                        setPlannedSkipped(planned, true)
                        withAnimation(.easeOut(duration: 0.18)) {
                            selectedPinID = nil
                        }
                    }
                } label: {
                    Label(planned.skipped ? "Unskip this plot" : "Skip this plot",
                          systemImage: planned.skipped ? "lock.open" : "slash.circle")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(planned.skipped ? ForestixPalette.textPrimary
                                                         : ForestixPalette.confidenceWarn)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(
                            RoundedRectangle(cornerRadius: ForestixRadius.control,
                                             style: .continuous)
                                .stroke(planned.skipped ? ForestixPalette.divider
                                                        : ForestixPalette.confidenceWarn.opacity(0.5),
                                        lineWidth: 1))
                        .contentShape(Rectangle())
                }
                .buttonStyle(CruisePressableStyle())
                .accessibilityIdentifier("cruiseMap.plannedPeek.skip")

                // A PLAN IN THE WRONG SPOT IS THE NORMAL CASE. Move re-arms
                // the same press-and-hold that made the plan; Delete throws
                // the plan away. Both sit below the skip toggle because they
                // change the plan itself rather than what to do about it.
                //
                // "Move plan", not "Move on map" and not "Relocate": it is
                // the word-for-word pair of the "Delete plan" beside it, and
                // it names WHAT moves. A cruiser reading "Relocate" on a card
                // titled "Plot 4 (planned)" has to work out whether the plot
                // they measured is about to move — this one cannot be read
                // that way.
                HStack(spacing: ForestixSpace.xs) {
                    Button {
                        withAnimation(.easeOut(duration: 0.18)) {
                            selectedPinID = nil
                            movingPlannedID = planned.id
                        }
                    } label: {
                        Text("Move plan")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(ForestixPalette.textPrimary)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(
                                RoundedRectangle(cornerRadius: ForestixRadius.control,
                                                 style: .continuous)
                                    .stroke(ForestixPalette.divider, lineWidth: 1))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(CruisePressableStyle())
                    .accessibilityIdentifier("cruiseMap.plannedPeek.move")

                    Button {
                        deletePlannedCandidate = planned
                    } label: {
                        Text("Delete plan")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(ForestixPalette.confidenceBad)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(
                                RoundedRectangle(cornerRadius: ForestixRadius.control,
                                                 style: .continuous)
                                    .stroke(ForestixPalette.confidenceBad.opacity(0.5),
                                            lineWidth: 1))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(CruisePressableStyle())
                    .accessibilityIdentifier("cruiseMap.plannedPeek.delete")
                }
            }
            .padding(.top, ForestixSpace.sm)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(ForestixPalette.surface))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(ForestixPalette.divider, lineWidth: 1))
        .shadow(color: Color.black.opacity(0.22), radius: 14, y: -4)
        .padding(.horizontal, ForestixSpace.sm)
        .padding(.bottom, 20)
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .accessibilityIdentifier("cruiseMap.plannedPeek")
    }

    /// Shared status token, planned flavour: hollow-grey like the pin.
    var plannedChip: some View {
        HStack(spacing: 4) {
            Circle()
                .stroke(ForestixPalette.textTertiary,
                        style: StrokeStyle(lineWidth: 1.5, dash: [2, 2]))
                .frame(width: 6, height: 6)
            Text("PLANNED")
                .font(.system(size: 10, weight: .bold))
                .tracking(0.6)
        }
        .foregroundStyle(ForestixPalette.textTertiary)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(
            RoundedRectangle(cornerRadius: ForestixRadius.chip)
                .fill(ForestixPalette.surfaceRaised))
    }

    /// Shared status token, skipped flavour: warn-coloured, mirroring the
    /// map pin's warn tint + "SKIP" badge for an inaccessible planned plot.
    var skippedChip: some View {
        HStack(spacing: 4) {
            Circle()
                .stroke(ForestixPalette.confidenceWarn,
                        style: StrokeStyle(lineWidth: 1.5, dash: [2, 2]))
                .frame(width: 6, height: 6)
            Text("SKIPPED")
                .font(.system(size: 10, weight: .bold))
                .tracking(0.6)
        }
        .foregroundStyle(ForestixPalette.confidenceWarn)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(
            RoundedRectangle(cornerRadius: ForestixRadius.chip)
                .fill(ForestixPalette.confidenceWarn.opacity(0.12)))
    }

    /// LOCKED row format: "X m · bearing Y°" from the current fix.
    ///
    /// The fix must be FRESH — this row is a walking instruction, and a
    /// minutes-old position sends the cruiser off on a heading measured from
    /// somewhere they no longer are. Same rule as the plot verdict and the
    /// drawn you-dot, so nothing on the map claims a position the app has
    /// stopped trusting; when it lapses the row says so instead.
    func plannedRangeText(_ planned: PlannedPlot) -> String {
        guard let fix = FixFreshness.usable(location.latestSnapshot)
        else { return "no GPS fix" }
        let d = GeoMath.distanceM(
            fromLat: fix.latitude, fromLon: fix.longitude,
            toLat: planned.plannedLat, toLon: planned.plannedLon)
        let b = GeoMath.bearingDeg(
            fromLat: fix.latitude, fromLon: fix.longitude,
            toLat: planned.plannedLat, toLon: planned.plannedLon)
        // The bearing is degrees in both systems — a compass does not change
        // with the Units toggle. The RANGE does: this row is what the cruiser
        // paces off, so it is rendered in their unit.
        return String(format: "%@ · bearing %.0f°",
                      MeasurementFormatter.navDistance(m: d, in: settings.unitSystem),
                      (b + 360).truncatingRemainder(dividingBy: 360))
    }

    // MARK: Project sheet (mock ⑤)

    var projectSheet: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("PROJECT")
                    .font(.system(size: 13, weight: .heavy))
                    .tracking(1.0)
                    .foregroundStyle(ForestixPalette.textTertiary)
                    .padding(.top, ForestixSpace.md)
                    .padding(.bottom, ForestixSpace.xs)

                newProjectRow

                Rectangle().fill(ForestixPalette.divider).frame(height: 0.5)

                // FIELD REPORT (item 4) — the door beside "New project".
                // The switcher rows above can only SWITCH; browsing is where
                // a project can be read properly and where it can be
                // deleted. Enabled with no projects too: the empty state is
                // itself the answer to "which ones exist?".
                sheetChoiceRow(
                    "Browse projects",
                    subtitle: "Open, review or delete a saved project",
                    icon: "folder",
                    accessibilityID: "cruiseMap.project.browse",
                    disabled: false
                ) {
                    pendingDestination = .projectBrowser
                    presentingProjectSheet = false
                }
                sheetChoiceRow(
                    "Stand summary",
                    subtitle: standSummarySubtitle,
                    icon: "chart.bar",
                    accessibilityID: "cruiseMap.project.standSummary",
                    disabled: currentProject == nil
                ) {
                    pendingDestination = .standSummary
                    presentingProjectSheet = false
                }
                sheetChoiceRow(
                    "Cruise setup",
                    subtitle: "Lay out plots on a grid, set plot size, draw a boundary",
                    icon: "squareshape.split.3x3",
                    accessibilityID: "cruiseMap.project.setup",
                    disabled: currentProject == nil,
                    trailingChip: "ADVANCED"
                ) {
                    pendingCruiseSetup = true
                    presentingProjectSheet = false
                }

                // One field-log entry, scoped to the active plot if present.
                if let plot = activePlot {
                    sheetChoiceRow(
                        "Field log",
                        subtitle: FieldLogWords.plotName(number: plot.plotNumber),
                        icon: "list.bullet.rectangle",
                        accessibilityID: "cruiseMap.project.plotFieldLog",
                        disabled: false
                    ) {
                        pendingDestination = .fieldLogPlot(plot.id)
                        presentingProjectSheet = false
                    }
                } else {
                    sheetChoiceRow("Field log", subtitle: "", icon: "list.bullet.rectangle",
                                   accessibilityID: "cruiseMap.project.fieldLog", disabled: false) {
                        pendingDestination = .fieldLog
                        presentingProjectSheet = false
                    }
                }

                // Export collapse (mock ⑤): ONE primary button runs the
                // full bundle right here; the per-file picker folds into
                // a small "Choose files…" line.
                exportCluster

                // Relocated hub tools — small footer links. (The Phase A
                // "Classic view" bridge is retired.)
                HStack(spacing: ForestixSpace.xs) {
                    footerTool("Settings") {
                        pendingDestination = .settings
                        presentingProjectSheet = false
                    }
                }
                .padding(.top, ForestixSpace.sm)

                Spacer(minLength: ForestixSpace.lg)
            }
            .padding(.horizontal, ForestixSpace.md)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(ForestixPalette.surface)
        #if os(iOS)
        // Share sheet pops over the project sheet once the bundle lands.
        .sheet(item: $exportShareURL) { wrapper in
            CruiseShareSheet(url: wrapper.url)
        }
        #endif
        .alert("Export failed",
               isPresented: Binding(
                   get: { exportErrorMessage != nil },
                   set: { if !$0 { exportErrorMessage = nil } })
        ) {
            Button("OK", role: .cancel) { exportErrorMessage = nil }
        } message: {
            Text(exportErrorMessage ?? "")
        }
    }

    /// "Export all" primary + inline progress + "Choose files…" link.
    var exportCluster: some View {
        VStack(spacing: ForestixSpace.xs) {
            Button {
                exportAll()
            } label: {
                HStack(spacing: 8) {
                    if isExportingAll {
                        ProgressView()
                            .controlSize(.small)
                            .tint(ForestixPalette.primaryInk)
                    }
                    Text("Export all")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(ForestixPalette.primaryInk)
                }
                .frame(maxWidth: .infinity, minHeight: 54)
                .background(
                    RoundedRectangle(cornerRadius: ForestixRadius.card,
                                     style: .continuous)
                        .fill(ForestixPalette.primary))
                .contentShape(Rectangle())
            }
            .buttonStyle(CruisePressableStyle())
            .disabled(currentProject == nil || isExportingAll)
            .opacity(currentProject == nil ? 0.45 : 1)
            .accessibilityIdentifier("cruiseMap.project.exportAll")

            if isExportingAll {
                VStack(alignment: .leading, spacing: 3) {
                    ProgressView(value: exportProgress)
                        .tint(ForestixPalette.primary)
                    Text(exportLabel)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(ForestixPalette.textTertiary)
                }
            }

            Button {
                pendingDestination = .export
                presentingProjectSheet = false
            } label: {
                Text("Choose files…")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(ForestixPalette.textTertiary)
                    .frame(maxWidth: .infinity, minHeight: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(CruisePressableStyle())
            .disabled(currentProject == nil)
            .accessibilityIdentifier("cruiseMap.project.chooseFiles")
        }
        .padding(.top, ForestixSpace.sm)
    }

    /// The existing full-bundle path (ExportBundleBuilder →
    /// FullCruiseExporter), run inline with progress; projects that
    /// never ran Cruise setup export against the synthesized fixed-area
    /// design instead of erroring.
    func exportAll() {
        guard let project = currentProject, !isExportingAll else { return }
        isExportingAll = true
        exportProgress = 0
        exportLabel = "Preparing…"
        Task { @MainActor in
            do {
                let source = FallbackDesignExportDataSource(
                    base: RepositoryExportDataSource(project: project,
                                                     env: environment),
                    fallbackDesign: effectiveDesign())
                let bundle = try ExportBundleBuilder.build(using: source)
                let base = try FileManager.default.url(
                    for: .documentDirectory, in: .userDomainMask,
                    appropriateFor: nil, create: true)
                let result = try FullCruiseExporter.write(
                    bundle: bundle,
                    into: base,
                    // The LIVE Units setting, not the stamp taken when the
                    // project was created — the report says what the cruiser
                    // is looking at.
                    localization: PDFLocalization.forProject(
                        units: settings.unitSystem,
                        species: bundle.species,
                        trees: bundle.trees),
                    progress: { done, total, label in
                        exportProgress = total == 0
                            ? 1 : Double(done) / Double(total)
                        exportLabel = label
                    })
                isExportingAll = false
                exportProgress = 1
                exportLabel = "Done"
                exportShareURL = ExportShareURL(url: result.folder)
            } catch {
                isExportingAll = false
                exportProgress = 0
                exportErrorMessage = error.localizedDescription
            }
        }
    }

    var standSummarySubtitle: String {
        let closed = plots.filter { $0.closedAt != nil }.count
        return "Averages across \(closed) closed plot\(closed == 1 ? "" : "s")"
    }

    func projectRow(_ project: Project) -> some View {
        let isCurrent = project.id == currentProject?.id
        let projectPlots = (try? environment.plotRepository
            .listByProject(project.id)) ?? []
        let treeCount = projectPlots.reduce(0) { sum, plot in
            sum + ((try? environment.treeRepository
                .listByPlot(plot.id, includeDeleted: false))?.count ?? 0)
        }
        return Button {
            settings.currentCruiseProjectID = project.id
            reloadCruise()
        } label: {
            HStack(spacing: 12) {
                Circle()
                    .stroke(isCurrent ? ForestixPalette.primary
                                      : ForestixPalette.divider,
                            lineWidth: 2)
                    .frame(width: 20, height: 20)
                    .overlay {
                        if isCurrent {
                            Circle()
                                .fill(ForestixPalette.primary)
                                .padding(4.5)
                        }
                    }
                VStack(alignment: .leading, spacing: 2) {
                    Text(project.name)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(ForestixPalette.textPrimary)
                        .lineLimit(1)
                    Text("Plots \(projectPlots.count) · Trees \(treeCount) · \(Self.projectDateFormatter.string(from: project.createdAt))")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(ForestixPalette.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if isCurrent {
                    HStack(spacing: 4) {
                        Circle().fill(ForestixPalette.accent)
                            .frame(width: 6, height: 6)
                        Text("IN USE")
                            .font(.system(size: 10, weight: .bold))
                            .tracking(0.6)
                    }
                    .foregroundStyle(ForestixPalette.accent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: ForestixRadius.chip)
                            .fill(ForestixPalette.accent.opacity(0.12)))
                }
            }
            .padding(.vertical, 12)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(CruisePressableStyle())
        .overlay(alignment: .bottom) {
            Rectangle().fill(ForestixPalette.divider).frame(height: 0.5)
        }
    }

    static let projectDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "d MMM"
        return df
    }()

    /// One-time naming — the ONLY thing a project ever asks for. Unit
    /// system comes from Settings; plots and trees auto-number.
    var newProjectRow: some View {
        VStack(alignment: .leading, spacing: 0) {
            if namingNewProject {
                HStack(spacing: 12) {
                    TextField("Project name", text: $newProjectName)
                        .font(.system(size: 15, weight: .semibold))
                        .textFieldStyle(.plain)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .background(
                            RoundedRectangle(cornerRadius: ForestixRadius.control,
                                             style: .continuous)
                                .fill(ForestixPalette.surfaceRaised))
                        .accessibilityIdentifier("cruiseMap.project.nameField")
                    Button {
                        if createProject(named: newProjectName) != nil {
                            namingNewProject = false
                            newProjectName = ""
                        }
                    } label: {
                        Text("Create")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(ForestixPalette.primaryInk)
                            .padding(.horizontal, 18)
                            .frame(minHeight: 44)
                            .background(
                                RoundedRectangle(cornerRadius: ForestixRadius.control,
                                                 style: .continuous)
                                    .fill(ForestixPalette.primary))
                    }
                    .buttonStyle(CruisePressableStyle())
                    .disabled(newProjectName.trimmingCharacters(
                        in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("cruiseMap.project.create")
                }
                .padding(.vertical, 12)
            } else {
                Button {
                    namingNewProject = true
                } label: {
                    HStack(spacing: 12) {
                        Circle()
                            .stroke(ForestixPalette.divider,
                                    style: StrokeStyle(lineWidth: 2, dash: [3, 3]))
                            .frame(width: 20, height: 20)
                        Text("New project")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(ForestixPalette.textSecondary)
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 12)
                    .frame(minHeight: 56)
                    .contentShape(Rectangle())
                }
                .buttonStyle(CruisePressableStyle())
                .accessibilityIdentifier("cruiseMap.project.new")
            }
        }
    }

    func sheetChoiceRow(_ title: String,
                        subtitle: String,
                        icon: String,
                        accessibilityID: String,
                        disabled: Bool,
                        trailingChip: String? = nil,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(ForestixPalette.primaryMuted)
                        .frame(width: 44, height: 44)
                    Image(systemName: icon)
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(ForestixPalette.primary)
                }
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 7) {
                        Text(title)
                            .font(.system(size: 15.5, weight: .bold))
                            .foregroundStyle(ForestixPalette.textPrimary)
                        if let trailingChip {
                            Text(trailingChip)
                                .font(.system(size: 9, weight: .bold))
                                .tracking(0.6)
                                .foregroundStyle(ForestixPalette.textTertiary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    RoundedRectangle(cornerRadius: ForestixRadius.chip)
                                        .fill(ForestixPalette.surfaceRaised))
                        }
                    }
                    Text(subtitle)
                        .font(ForestixType.caption)
                        .foregroundStyle(ForestixPalette.textSecondary)
                }
                Spacer()
                Image(systemName: "chevron.forward")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(ForestixPalette.textTertiary)
            }
            .padding(.vertical, 13)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(CruisePressableStyle())
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
        .accessibilityIdentifier(accessibilityID)
        .overlay(alignment: .bottom) {
            Rectangle().fill(ForestixPalette.divider).frame(height: 0.5)
        }
    }

    func footerTool(_ title: String,
                    action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ForestixPalette.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, minHeight: 38)
                .background(
                    RoundedRectangle(cornerRadius: ForestixRadius.control,
                                     style: .continuous)
                        .stroke(ForestixPalette.divider, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(CruisePressableStyle())
        .accessibilityIdentifier("cruiseMap.project.tool.\(title)")
    }

    // MARK: Pushed destinations

    @ViewBuilder
    func destinationView(_ destination: CruiseDestination) -> some View {
        switch destination {
        case .plotDetails(let id):
            if let project = currentProject,
               let plot = plots.first(where: { $0.id == id }) {
                PlotSummaryScreen(viewModel: PlotSummaryViewModel(
                    project: project,
                    design: effectiveDesign(),
                    plot: plot,
                    plotRepo: environment.plotRepository,
                    treeRepo: environment.treeRepository,
                    speciesRepo: environment.speciesRepository,
                    volRepo: environment.volumeEquationRepository,
                    hdFitRepo: environment.hdFitRepository),
                    areaUnit: settings.unitSystem.areaUnit,
                    unitSystem: settings.unitSystem)
            }
        case .treeDetails(let id):
            if let tree = treesByPlot.values.joined()
                .first(where: { $0.id == id }) {
                TreeDetailScreen(viewModel: TreeDetailViewModel(
                    tree: tree,
                    treeRepo: environment.treeRepository))
            }
        case .projectBrowser:
            ProjectBrowserScreen()
        case .standSummary:
            if let project = currentProject {
                StandSummaryScreen(viewModel: StandSummaryViewModel(
                    project: project,
                    design: effectiveDesign(),
                    plotRepo: environment.plotRepository,
                    treeRepo: environment.treeRepository,
                    speciesRepo: environment.speciesRepository,
                    volRepo: environment.volumeEquationRepository,
                    hdFitRepo: environment.hdFitRepository,
                    stratumRepo: environment.stratumRepository,
                    plannedRepo: environment.plannedPlotRepository),
                    volumePending: settings.country.volumeStandard.isPending,
                    areaUnit: settings.unitSystem.areaUnit)
            }
        case .export:
            if let project = currentProject {
                ExportScreen(project: project)
            }
        case .fieldLog:
            FieldLogScreen(scope: currentProject.map { .cruiseProject($0.id) } ?? .allCruise)
        case .fieldLogPlot(let plotID):
            FieldLogScreen(scope: .cruisePlot(plotID))
        case .reference:
            ReferenceLibraryScreen()
        case .settings:
            SettingsScreen()
        }
    }
}

// MARK: - Export-all plumbing

/// The repository-backed export source, with one difference: a project
/// that skipped the optional Cruise setup has no CruiseDesign row, and
/// the informal path must still export — fall back to the synthesized
/// fixed-area design instead of throwing `designNotFound`.
private struct FallbackDesignExportDataSource: ExportDataSource {
    let base: RepositoryExportDataSource
    let fallbackDesign: CruiseDesign

    func project() throws -> Project { try base.project() }

    func cruiseDesign(forProjectId id: UUID) throws -> CruiseDesign {
        (try? base.cruiseDesign(forProjectId: id)) ?? fallbackDesign
    }

    func strata(forProjectId id: UUID) throws -> [Stratum] {
        try base.strata(forProjectId: id)
    }

    func plannedPlots(forProjectId id: UUID) throws -> [PlannedPlot] {
        try base.plannedPlots(forProjectId: id)
    }

    func plots(forProjectId id: UUID) throws -> [Plot] {
        try base.plots(forProjectId: id)
    }

    func trees(forPlotId id: UUID) throws -> [Tree] {
        try base.trees(forPlotId: id)
    }

    func species() throws -> [SpeciesConfig] { try base.species() }

    func volumeEquations() throws -> [Models.VolumeEquation] {
        try base.volumeEquations()
    }

    func hdFits(forProjectId id: UUID) throws -> [HeightDiameterFit] {
        try base.hdFits(forProjectId: id)
    }
}

#if os(iOS)
/// Plain UIActivityViewController wrapper for the export-all share.
private struct CruiseShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url],
                                 applicationActivities: nil)
    }
    func updateUIViewController(_: UIActivityViewController,
                                context: Context) {}
}
#endif

// MARK: - Pressed feedback (same language as the measure mode)

private struct CruisePressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.78 : 1)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

// MARK: - Sample heights sheet (plot height subsample, pooled)

/// The plot's SAMPLE HEIGHTS: the measured (tree #, DBH, height) pairs +
/// on-demand height measurement. Stage 1 lists the fit-eligible pairs
/// (the rows the pooled curve can use) with the primary
/// "Measure height"; tapping it swaps in a compact horizontal tree-
/// number picker (default = the last tallied tree) whose confirm hands
/// the chosen tree to the host, which opens the scoped Height screen.
/// The LOCKED pooled-curve caption appears once ≥3 pairs exist.
/// Structure mirrors Android's PlotHeightsSheet.
struct PlotHeightsSheet: View {
    let plot: Plot
    /// Live trees of the plot (already filtered by the host).
    let trees: [Tree]
    let onMeasure: (Tree) -> Void

    @EnvironmentObject private var settings: AppSettings
    @State private var picking = false
    @State private var selectedTreeID: UUID?

    /// Picker candidates — every live tree, tally order.
    private var live: [Tree] {
        trees.sorted { $0.treeNumber < $1.treeNumber }
    }

    /// List rows — the fit-eligible (DBH, height) pairs, tally order
    /// (same gate as the pooled fit and the "N measured" count).
    private var withHeights: [Tree] {
        live.filter { ($0.heightM ?? 0) > 1.3 && $0.dbhCm > 0 }
    }

    /// Default picker selection: the LAST TALLIED tree (newest row) —
    /// the cruiser usually heights the tree just measured.
    private var lastTallied: Tree? {
        trees.max { $0.createdAt < $1.createdAt }
    }

    private var selected: Tree? {
        live.first { $0.id == selectedTreeID }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                // LOCKED "SAMPLE HEIGHTS · PLOT n" — one vocabulary with the
                // plot peek row that opens this sheet.
                Text("SAMPLE HEIGHTS · PLOT \(plot.plotNumber)")
                    .font(.system(size: 13, weight: .heavy))
                    .tracking(1.0)
                    .foregroundStyle(ForestixPalette.textTertiary)
                    .padding(.top, ForestixSpace.md)
                    .padding(.bottom, ForestixSpace.xs)

                // Measured (tree #, DBH, height) pairs — pooled, no
                // species dimension.
                if withHeights.isEmpty {
                    Text("No heights measured yet")
                        .font(ForestixType.caption)
                        .foregroundStyle(ForestixPalette.textTertiary)
                        .padding(.vertical, 12)
                }
                ForEach(withHeights) { tree in
                    heightRow(tree)
                }

                // LOCKED caption — the pooled curve is live and volume
                // estimation imputes the plot's unmeasured heights.
                if withHeights.count >= 3 {
                    Text("Height curve active — other trees estimated")
                        .font(ForestixType.caption)
                        .foregroundStyle(ForestixPalette.textSecondary)
                        .padding(.top, ForestixSpace.xs)
                        .accessibilityIdentifier("cruiseMap.heightsSheet.curve")
                }

                Spacer(minLength: 0).frame(height: ForestixSpace.sm)

                if picking {
                    pickerStage
                } else {
                    // 54 pt primary — LOCKED "Measure height".
                    primaryButton("Measure height", enabled: !live.isEmpty) {
                        if !live.isEmpty {
                            selectedTreeID = lastTallied?.id
                            picking = true
                        }
                    }
                    .accessibilityIdentifier("cruiseMap.heightsSheet.measure")
                }

                Spacer(minLength: ForestixSpace.lg)
            }
            .padding(.horizontal, ForestixSpace.md)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(ForestixPalette.surface)
        .accessibilityIdentifier("cruiseMap.heightsSheet")
    }

    private func heightRow(_ tree: Tree) -> some View {
        let system = settings.unitSystem
        return HStack(spacing: ForestixSpace.xs) {
            // A cruiser's name is longer than "Tree #7" and this column was
            // sized for the number alone; it gets room to grow, and truncates
            // rather than shoving the diameter and height out of the row.
            Text(tree.displayTitle)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(ForestixPalette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(minWidth: 76, alignment: .leading)
            Text(MeasurementFormatter.diameter(cm: Double(tree.dbhCm),
                                               in: system))
                .font(.system(size: 12.5, weight: .medium,
                              design: .monospaced))
                .foregroundStyle(ForestixPalette.textSecondary)
            Spacer(minLength: 4)
            Text(tree.heightM.map {
                MeasurementFormatter.height(m: Double($0), in: system)
            } ?? "—")
                .font(.system(size: 13.5, weight: .semibold,
                              design: .monospaced))
                .foregroundStyle(ForestixPalette.textPrimary)
        }
        .padding(.vertical, 9)
        .padding(.horizontal, 2)
        .overlay(alignment: .bottom) {
            Rectangle().fill(ForestixPalette.divider).frame(height: 0.5)
        }
    }

    // MARK: Stage 2 — compact tree-number picker

    @ViewBuilder
    private var pickerStage: some View {
        Text("TREE")
            .font(.system(size: 10, weight: .bold))
            .tracking(0.7)
            .foregroundStyle(ForestixPalette.textTertiary)
            .padding(.bottom, 6)

        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(live) { tree in
                    numberChip(tree)
                }
            }
        }
        .accessibilityIdentifier("cruiseMap.heightsSheet.picker")

        primaryButton(selected.map { "Measure \($0.displayTitle)" }
                        ?? "Measure height",
                      enabled: selected != nil) {
            if let tree = selected { onMeasure(tree) }
        }
        .padding(.top, ForestixSpace.sm)
        .accessibilityIdentifier("cruiseMap.heightsSheet.confirm")
    }

    /// One pickable tree chip — "Tree #N · DBH" (or the cruiser's name for
    /// it) plus a check when it already carries a height.
    private func numberChip(_ tree: Tree) -> some View {
        let isSelected = tree.id == selectedTreeID
        let label = tree.displayTitle + " · "
            + MeasurementFormatter.diameter(cm: Double(tree.dbhCm),
                                            in: settings.unitSystem)
            + (tree.heightM != nil ? " ✓" : "")
        return Button {
            selectedTreeID = tree.id
        } label: {
            Text(label)
                .font(.system(size: 13.5,
                              weight: isSelected ? .bold : .medium,
                              design: .monospaced))
                .foregroundStyle(isSelected ? ForestixPalette.primary
                                            : ForestixPalette.textPrimary)
                .padding(.horizontal, 10)
                .frame(minWidth: 44, minHeight: 44)
                .background(
                    RoundedRectangle(cornerRadius: ForestixRadius.control,
                                     style: .continuous)
                        .fill(isSelected ? ForestixPalette.primaryMuted
                                         : ForestixPalette.surface))
                .overlay(
                    RoundedRectangle(cornerRadius: ForestixRadius.control,
                                     style: .continuous)
                        .stroke(isSelected ? ForestixPalette.primary
                                           : ForestixPalette.divider,
                                lineWidth: isSelected ? 1.5 : 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(CruisePressableStyle())
    }

    /// 54 pt primary — dimmed to a raised surface while unusable.
    private func primaryButton(_ title: String,
                               enabled: Bool,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(enabled ? ForestixPalette.primaryInk
                                         : ForestixPalette.textTertiary)
                .frame(maxWidth: .infinity, minHeight: 54)
                .background(
                    RoundedRectangle(cornerRadius: ForestixRadius.card,
                                     style: .continuous)
                        .fill(enabled ? ForestixPalette.primary
                                      : ForestixPalette.surfaceRaised))
                .contentShape(Rectangle())
        }
        .buttonStyle(CruisePressableStyle())
        .disabled(!enabled)
    }
}

// MARK: - Photo thumbnail loader

/// Loads a MeasurePhotoStore JPEG off the main thread — the cruise
/// tree's auto-photo shares the quick-measure photo store.
private struct CruisePhotoThumbnail: View {
    let name: String

    #if canImport(UIKit)
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Color.clear
            }
        }
        .task(id: name) {
            let url = MeasurePhotoStore.url(for: name)
            let data = await Task.detached { try? Data(contentsOf: url) }.value
            if let data { image = UIImage(data: data) }
        }
    }
    #else
    var body: some View { Color.clear }
    #endif
}
