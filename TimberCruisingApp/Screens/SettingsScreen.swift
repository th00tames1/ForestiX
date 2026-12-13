// Settings surface — reorganized into eight ordered groups (iOS/Android parity):
//   1. Region & units       — Country, Region (US), Units, Log rule (US)
//   2. Display              — Light/Dark appearance
//   3. Calibration          — wall + cylinder fit wizard
//   4. Data & backup        — .tcproj backup/restore (per-project exports live on the project screen)
//   5. Advanced             — Basemap tiles overlay, behind a navigation row (ordinary
//                             field setup, so it sits ABOVE the developer group)
//   6. Developer & research — gated by developer mode: raw recording, measurement
//                             validation, exports and reference recovery
//   7. Clear developer data — gated; the destructive Clears, kept in their own section
//                             away from the Export rows, each confirmed
//   8. Danger zone          — erase all data (always last)
// The developer grouping changes presentation, not bindings or actions.

import SwiftUI
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif
import Common
import Models
import Sensors

public struct SettingsScreen: View {
    @AppStorage(DBHDistanceSeries.heightPreference) private var distanceWalkHeight = false
    @AppStorage(DBHDistanceSeries.modePreference) private var distanceFromMeasure = false

    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var environment: AppEnvironment
    /// The quick-measure log — the readings ground-truth recovery writes into.
    @EnvironmentObject private var history: QuickMeasureHistory
    @StateObject private var backup = BackupViewModel()

    @State private var tileTemplate: String = ""
    @State private var providerLabel: String = ""
    @State private var unitSystem: UnitSystem = .imperial
    @State private var providerAck: Bool = false

    // Destructive flows
    @State private var isPresentingResetStep1 = false
    @State private var isPresentingResetStep2 = false
    @State private var resetError: String?

    // Developer-data clears — confirmed, and deliberately housed in their own
    // section away from the Export rows (a mis-tap used to wipe the corpus).
    @State private var isPresentingClearResearch = false
    @State private var isPresentingClearEvents = false
    /// Bumped after a clear so the row count / disabled state re-reads.
    @State private var storeRefresh = 0
    /// Ground-truth recovery: the run is in flight, and what the last one did.
    @State private var truthBackfillRunning = false
    @State private var truthBackfillResult: String?
    /// Research-CSV export: the run is in flight, and what the last one held
    /// back. The sentence stays on screen after the share sheet closes — the
    /// counts are the point, and a toast the cruiser dismissed is not a record.
    @State private var researchExportRunning = false
    @State private var researchExportResult: String?

    #if os(iOS)
    @State private var isPresentingImport = false
    #endif

    public init() {}

    public var body: some View {
        Form {
            regionAndUnitsSection.listRowBackground(ForestixPalette.surface)
            Section { NavigationLink("Species") { SpeciesSettingsScreen(catalog: environment.speciesCatalog) } }
                .listRowBackground(ForestixPalette.surface)
            displaySection.listRowBackground(ForestixPalette.surface)
            measuringSection.listRowBackground(ForestixPalette.surface)
            dataBackupSection.listRowBackground(ForestixPalette.surface)
            // Basemap tiles is ordinary field setup, not developer tooling —
            // it sits ABOVE the developer group (Android matches).
            advancedSection.listRowBackground(ForestixPalette.surface)
            Section {
                NavigationLink("Field study") {
                    FieldStudySettingsScreen(store: environment.fieldStudy)
                }
                NavigationLink("Reference & formulas") { ReferenceLibraryScreen() }
            } header: { ForestixSectionHeading(title: "Tools") }
                .listRowBackground(ForestixPalette.surface)
            if settings.developerMode {
                developerRecordingSection.listRowBackground(ForestixPalette.surface)
                developerValidationSection.listRowBackground(ForestixPalette.surface)
                developerExportSection.listRowBackground(ForestixPalette.surface)
            }
            clearDeveloperDataSection
            dangerZoneSection
        }
        .forestixGroupedSurface()
        .navigationTitle("Settings")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear {
            tileTemplate = settings.tileURLTemplate ?? ""
            providerLabel = settings.tileProviderLabel ?? ""
            unitSystem = settings.unitSystem
            providerAck = settings.providerUsageAcknowledged
            backup.configure(with: environment)
        }
        #if os(iOS)
        .sheet(item: Binding(
            get: { backup.shareURL.map(ShareURLWrapper.init) },
            set: { backup.shareURL = $0?.url })
        ) { wrapper in
            ShareSheet(url: wrapper.url)
        }
        .fileImporter(isPresented: $isPresentingImport,
                      allowedContentTypes: [.zip, .data],
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                if let first = urls.first { backup.restore(from: first) }
            case .failure(let err):
                backup.errorMessage = "Import failed: \(err.localizedDescription)."
            }
        }
        #endif
        .alert("Something went wrong",
               isPresented: Binding(
                get: { backup.errorMessage != nil || resetError != nil },
                set: { if !$0 { backup.errorMessage = nil; resetError = nil } })
        ) {
            Button("OK", role: .cancel) {
                backup.errorMessage = nil
                resetError = nil
            }
        } message: {
            Text(backup.errorMessage ?? resetError ?? "")
        }
        .alert("Restore complete",
               isPresented: Binding(
                get: { backup.restoreSummary != nil },
                set: { if !$0 { backup.restoreSummary = nil } })
        ) {
            Button("OK", role: .cancel) { backup.restoreSummary = nil }
        } message: {
            Text(backup.restoreSummary ?? "")
        }
        // Developer-data clears — each Clear is confirmed, and the Clears
        // themselves live in their own section, never under an Export row.
        //
        // ALERTS, not confirmationDialogs. A destructive confirmation is read
        // before an irreversible write, so it is centred and it looks the same
        // wherever the row that raised it happens to sit — an action sheet
        // raised from a Form row becomes a popover pinned to that row in a
        // regular size class, and a two-step reset whose first sheet appears
        // against the top edge and whose second appears somewhere else is the
        // worst possible place for a wandering dialog. Same rule as every
        // other delete in this app; see the field log's delete for the full
        // argument.
        .alert(
            "Clear research CSV?",
            isPresented: $isPresentingClearResearch
        ) {
            Button("Clear", role: .destructive) {
                ResearchLog.shared.clear()
                storeRefresh += 1
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes every research row on this device. Anything not already exported is gone for good.")
        }
        .alert(
            "Clear diagnostic log?",
            isPresented: $isPresentingClearEvents
        ) {
            Button("Clear", role: .destructive) {
                ForestixLogger.clear()
                storeRefresh += 1
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes every logged event on this device. Anything not already exported is gone for good.")
        }
        .alert(
            "Reset Forestix data?",
            isPresented: $isPresentingResetStep1
        ) {
            Button("Continue", role: .destructive) {
                isPresentingResetStep2 = true
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes every project, plot, tree, photo, and scan. Back up anything you need to keep first. This cannot be undone.")
        }
        .alert(
            "Are you absolutely sure?",
            isPresented: $isPresentingResetStep2
        ) {
            Button("Delete everything", role: .destructive) {
                performFullReset()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Last chance to back out. All local data will be erased.")
        }
    }

    // MARK: - 1. Region & units
    // Merges the former Country/Region, Units, and Log-rule sections into one
    // dependency-ordered group: the country drives units, species and the
    // volume standard; Units and the US-only Log rule are overrides below it.
    private var regionAndUnitsSection: some View {
        Section(header: ForestixSectionHeading(title: "Region & units")) {
            Picker("Country",
                   selection: Binding(
                    get: { settings.country },
                    set: { newCountry in
                        settings.country = newCountry
                        settings.regionPickerSeen = true
                        // Selecting a country drives the unit system (makes the
                        // "Country sets your units" footer true). The manual
                        // Units toggle below stays an override the cruiser can
                        // still flip afterwards; keep its control in sync here.
                        settings.unitSystem = newCountry.defaultUnitSystem
                        unitSystem = newCountry.defaultUnitSystem
                        // Metric countries use a single implicit region.
                        if !newCountry.hasRegions { settings.region = nil }
                    })
            ) {
                ForEach(Country.allCases) { c in
                    Text(c.displayName).tag(c)
                }
            }
            .accessibilityIdentifier("settings.country")

            // Region row — US only (the country owns the 11-region map).
            if settings.country.hasRegions {
                Picker("Region",
                       selection: Binding(
                        get: { settings.region ?? .all },
                        set: { r in
                            settings.region = r
                            // Derive the US default log rule (West→Scribner,
                            // East→Doyle) so the cruiser never sets it by hand.
                            settings.logRule = r.defaultLogRule
                            settings.regionPickerSeen = true
                        })
                ) {
                    ForEach(settings.country.regions) { r in
                        Text(r.displayName).tag(r)
                    }
                }
                .accessibilityIdentifier("settings.region")
            }

            // The read-only "Volume standard" row lived here. Dropped as
            // redundant: it only restated what the Log rule picker below
            // already says. Country.volumeStandard and the volume logic
            // behind it are untouched.

            // Units override — display DBH, height and distance in metric or
            // imperial regardless of the country default above.
            ForestixSettingOptions(title: "Default units", selection: $unitSystem,
                                   options: [(.imperial, "Imperial"), (.metric, "Metric")])
            .onChange(of: unitSystem) { _, new in settings.unitSystem = new }

            // Log rule — US only, and an override of the region default derived
            // above (West→Scribner, East→Doyle). Board-foot is North-America
            // only, so the metric countries never show this row.
            if settings.country.usesLogRule {
                Picker("Log rule",
                       selection: Binding(
                        get: { settings.logRule },
                        set: { settings.logRule = $0 })
                ) {
                    ForEach(LogRule.allCases, id: \.self) { r in
                        Text(r.displayName).tag(r)
                    }
                }
                .accessibilityIdentifier("settings.logRule")
            }
        }
    }

    // MARK: - 2. Display
    // LOCKED strings/placement (Android matches): "Light" | "Dark" segmented
    // control. Pulled out of the region block into its own small group.
    private var displaySection: some View {
        Section(header: ForestixSectionHeading(title: "Display")) {
            ForestixSettingOptions(title: "Appearance",
                   selection: Binding(
                    get: { settings.appearance },
                    set: { settings.appearance = $0 }),
                   options: [("light", "Light"), ("dark", "Dark")])
            .accessibilityIdentifier("settings.appearance")

            ForestixSettingOptions(title: "Guide height", selection: Binding(
                get: { settings.breastHeightGuideHeight },
                set: { settings.breastHeightGuideHeight = $0 }),
                options: BreastHeightGuideHeight.allCases.map { ($0, $0.label(imperial: settings.unitSystem == .imperial)) })
            .accessibilityIdentifier("settings.breastHeightGuideHeight")
        }
    }

    // MARK: - 2b. Measuring
    // FIELD REPORT F10 — the cruise tally chains diameter → height by
    // default. Cruisers who only want diameters turn it off here. Strings
    // and the stored key are identical on Android.
    private var measuringSection: some View {
        Section(header: ForestixSectionHeading(title: "Measuring")) {
            Toggle("Measure height after diameter",
                   isOn: Binding(
                    get: { settings.measureHeightAfterDiameter },
                    set: { settings.measureHeightAfterDiameter = $0 }))
                .accessibilityIdentifier("settings.measureHeightAfterDiameter")
        }
    }

    // MARK: - 4. Data & backup
    // The existing backup/restore surface, relocated here. Per-project exports
    // (PDF/CSV/GeoJSON) live on each project's screen.
    private var dataBackupSection: some View {
        Section {
            Button {
                backup.backupAllProjects()
            } label: {
                Label("Back up all projects", systemImage: "arrow.up.doc")
            }
            .disabled(backup.isBackingUp)
            .accessibilityIdentifier("settings.backupAll")

            #if os(iOS)
            Button {
                isPresentingImport = true
            } label: {
                Label("Restore from .tcproj…", systemImage: "arrow.down.doc")
            }
            .accessibilityIdentifier("settings.restore")
            #endif

            if !backup.recentBackups.isEmpty {
                ForEach(backup.recentBackups) { b in
                    Button {
                        backup.shareURL = b.url
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(b.url.lastPathComponent).font(ForestixType.bodyBold)
                                .foregroundStyle(ForestixPalette.textPrimary)
                            Text("\(ByteCountFormatter.string(fromByteCount: b.byteSize, countStyle: .file))")
                                .font(ForestixType.caption)
                                .foregroundStyle(ForestixPalette.textSecondary)
                        }
                    }
                }
            }
        } header: { ForestixSectionHeading(title: "Data & backup") }
    }

    // MARK: - 6. Developer & research (hidden until the map's seven-tap gesture)
    private var developerRecordingSection: some View {
        Section {
            Toggle("Developer mode", isOn: Binding(
                get: { settings.developerMode },
                set: { if !$0 { settings.developerMode = false } }))
            .accessibilityIdentifier("settings.developerMode")

            Toggle("Record raw captures", isOn: Binding(
                get: { settings.rawCaptureEnabled },
                set: { settings.rawCaptureEnabled = $0 }))
            .accessibilityIdentifier("settings.rawCaptureEnabled")

            NavigationLink {
                RawCapturesScreen()
            } label: {
                let storage = rawCaptureSummary
                DeveloperSettingsLabel(title: "Raw captures", icon: "shippingbox",
                                       detail: storage.text, caution: storage.needsAttention)
            }
            .accessibilityIdentifier("settings.rawCaptures")
        } header: {
            ForestixSectionHeading(title: "Developer & research")
        }
    }

    private var developerValidationSection: some View {
        Section {
            #if os(iOS)
            Toggle("1–5 m DBH validation", isOn: $distanceFromMeasure)
            if distanceFromMeasure { Toggle("Include height in validation", isOn: $distanceWalkHeight) }
            #endif
            Toggle("Use 5 depth frames for DBH", isOn: Binding(
                get: { settings.dbhCaptureMode == .multi5 },
                set: { settings.dbhCaptureMode = $0 ? .multi5 : .single }))
            .accessibilityIdentifier("settings.dbhMultiFrame")
            Picker("DBH algorithm", selection: Binding(
                get: { settings.dbhMeasurementMethod },
                set: { settings.dbhMeasurementMethod = $0 })) {
                ForEach(DBHMeasurementMethod.allCases, id: \.self) { method in
                    Text(method.displayName).tag(method)
                }
            }
            .accessibilityIdentifier("settings.dbhMethod")
        } header: {
            ForestixSectionHeading(title: "Measurement validation")
        } footer: {
            #if os(iOS)
            if distanceFromMeasure { Text("Distance validation opens from Measure and saves its own inputs.") }
            #endif
        }
    }

    private var developerExportSection: some View {
        Section {
            // Keep the exported counts visible after the share sheet closes.
            Button { runResearchExport() } label: {
                let rows = ResearchLog.shared.rowCount()
                DeveloperSettingsLabel(title: researchExportRunning ? "Exporting…" : "Export research CSV",
                                       icon: "square.and.arrow.up", detail: rows == 1 ? "1 row" : "\(rows) rows")
            }
            .disabled(!ResearchLog.shared.hasData || researchExportRunning)
            .accessibilityIdentifier("settings.exportResearch")
            if let result = researchExportResult {
                developerResult(result).accessibilityIdentifier("settings.exportResearchResult")
            }

            Button { backup.shareURL = ForestixLogger.currentLogURL } label: {
                DeveloperSettingsLabel(title: "Export diagnostic log", icon: "square.and.arrow.up")
            }
            .accessibilityIdentifier("settings.exportLog")

            Button { runTruthBackfill() } label: {
                DeveloperSettingsLabel(title: "Recover ground truths", icon: "arrow.uturn.down",
                                       detail: "Fills missing references from raw captures.")
            }
            .disabled(truthBackfillRunning)
            .accessibilityIdentifier("settings.recoverGroundTruths")
            if let result = truthBackfillResult {
                developerResult(result).accessibilityIdentifier("settings.recoverGroundTruthsResult")
            }
        } header: {
            ForestixSectionHeading(title: "Exports & recovery")
        }
        .id(storeRefresh)
    }

    private func developerResult(_ message: String) -> some View {
        Text(message).font(ForestixType.caption).foregroundStyle(ForestixPalette.textSecondary)
    }

    /// Classify the research log against the field log and hand the archive to
    /// the share sheet. Detached for the same reason the two repair passes
    /// beside it are: it parses the whole research CSV, which is a field
    /// season's worth of rows, and that does not belong on the main actor.
    ///
    /// The share sheet is only raised when a file was actually written — an
    /// empty log and a failed write both leave the sentence on screen and no
    /// sheet, rather than sharing a file that is not there.
    private func runResearchExport() {
        guard !researchExportRunning else { return }
        researchExportRunning = true
        researchExportResult = nil
        Task.detached(priority: .userInitiated) {
            let outcome = await ResearchExport.run(history: history)
            await MainActor.run {
                researchExportResult = outcome.message
                if let url = outcome.url { backup.shareURL = url }
                researchExportRunning = false
            }
        }
    }

    /// Off the main actor for the manifest sweep; the history write inside
    /// `TruthBackfill.run` hops back on its own, once.
    private func runTruthBackfill() {
        guard !truthBackfillRunning else { return }
        truthBackfillRunning = true
        truthBackfillResult = nil
        // Detached, like every other sweep over the raw-capture tree on this
        // screen's sibling console: the pass reads a few hundred manifests and
        // must not be on the main actor to do it.
        Task.detached(priority: .userInitiated) {
            let text = await TruthBackfill.run(history: history)
            await MainActor.run {
                truthBackfillResult = text
                truthBackfillRunning = false
            }
        }
    }

    /// Keep unreadable bundles and the available disk space visible before recording.
    private var rawCaptureSummary: (text: String, needsAttention: Bool) {
        let inv = RawCaptureStore.inventory()
        let bytes = RawCaptureStore.totalSizeBytes()
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        let free = RawCaptureStore.freeSpaceBytes()
        let isLow = free.map { $0 < RawCaptureStore.minimumFreeBytes } == true
        var bits = [inv.parsed == 1 ? "1 capture" : "\(inv.parsed) captures"]
        if inv.unparseable > 0 { bits.append("\(inv.unparseable) unreadable") }
        bits.append(size)
        bits.append(free.map { (isLow ? "Low storage: " : "") + ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) + " free" }
                    ?? "Free space unknown")
        return (bits.joined(separator: " · "), inv.unparseable > 0 || isLow)
    }

    // MARK: - 7. Clear developer data (gated)
    // The two destructive Clears used to sit immediately under their own Export
    // rows, one mis-tap from wiping the research corpus. They live here now — a
    // separate section, away from every Export, each behind a confirmation.
    @ViewBuilder
    private var clearDeveloperDataSection: some View {
        if settings.developerMode {
            Section(
                header: ForestixSectionHeading(title: "Clear developer data"),
                footer: Text("Deletion is permanent. Export a copy first.")
            ) {
                Button(role: .destructive) {
                    isPresentingClearResearch = true
                } label: {
                    Label("Clear research CSV", systemImage: "trash")
                }
                .disabled(!ResearchLog.shared.hasData)
                .accessibilityIdentifier("settings.clearResearch")

                Button(role: .destructive) {
                    isPresentingClearEvents = true
                } label: {
                    Label("Clear diagnostic log", systemImage: "trash")
                }
                .accessibilityIdentifier("settings.clearLog")
            }
            .listRowBackground(ForestixPalette.surface)
            .id(storeRefresh)
        }
    }

    // MARK: - 5. Advanced
    // The default satellite basemap works with nothing set, so the custom XYZ
    // overlay controls sit behind a navigation row here rather than on the
    // main list. Ordinary field setup, so it sits ABOVE the developer group.
    private var advancedSection: some View {
        Section(header: ForestixSectionHeading(title: "Advanced")) {
            NavigationLink {
                Form { basemapSection }
                    .forestixGroupedSurface()
                    .navigationTitle("Basemap tiles")
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
            } label: {
                Text("Basemap tiles")
            }
            .accessibilityIdentifier("settings.basemapLink")
        }
    }

    private var basemapSection: some View {
        Section(
            header: Text("Basemap tiles"),
            footer: Text("Paste an XYZ template ({z}/{x}/{y}) to draw contour or forest-service tiles over the map base. It shows only after you confirm the provider's usage policy below.")
        ) {
            TextField("https://tile.example.com/{z}/{x}/{y}.png", text: $tileTemplate)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                #endif
                .accessibilityIdentifier("settings.tileTemplate")
                .onChange(of: tileTemplate) { _, new in
                    settings.tileURLTemplate = new.isEmpty ? nil : new
                }
            TextField("Provider name (optional)", text: $providerLabel)
                .accessibilityIdentifier("settings.providerLabel")
                .onChange(of: providerLabel) { _, new in
                    settings.tileProviderLabel = new.isEmpty ? nil : new
                }
            Toggle("I have reviewed this provider's usage policy",
                   isOn: $providerAck)
                .accessibilityIdentifier("settings.providerAck")
                .onChange(of: providerAck) { _, new in
                    settings.providerUsageAcknowledged = new
                }
            // Draw/hide the configured overlay. It lives here beside the
            // template it belongs to — the map's own sheet keeps to map
            // type, boundary and offline maps.
            Toggle("Show overlay on the map",
                   isOn: Binding(get: { settings.overlayEnabled },
                                 set: { settings.overlayEnabled = $0 }))
                .disabled(settings.tileURLTemplate == nil)
                .accessibilityIdentifier("settings.overlayEnabled")
        }
    }

    // MARK: - 8. Danger zone (always last)
    private var dangerZoneSection: some View {
        Section(
            header: Text("Danger zone"),
            footer: Text("Permanently erases every project on this device.")
        ) {
            Button(role: .destructive) {
                isPresentingResetStep1 = true
            } label: {
                Label("Erase all Forestix data", systemImage: "xmark.octagon")
            }
            .accessibilityIdentifier("settings.reset")
        }
    }

    // MARK: - Destructive reset

    private func performFullReset() {
        do {
            // Delete every project through the repository; cascades to
            // stratum / design / planned / plot / tree rows by FK.
            for p in try environment.projectRepository.list() {
                try environment.projectRepository.delete(id: p.id)
            }
            // Wipe attachments + exports + backups + logs.
            let fm = FileManager.default
            if let docs = try? fm.url(for: .documentDirectory,
                                      in: .userDomainMask,
                                      appropriateFor: nil, create: false) {
                for sub in ["Attachments", "Exports", "Backups", "exports"] {
                    try? fm.removeItem(at: docs.appendingPathComponent(sub))
                }
            }
            ForestixLogger.clear()
        } catch {
            resetError = "Reset failed: \(error.localizedDescription). Some data may remain; try again or reinstall the app."
        }
    }
}

private struct DeveloperSettingsLabel: View {
    let title: String
    let icon: String
    var detail: String? = nil
    var caution = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: ForestixSpace.xs) {
            Image(systemName: icon)
                .frame(width: 22)
                .foregroundStyle(isEnabled ? ForestixPalette.confidenceOk : ForestixPalette.textTertiary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: ForestixSpace.xxs) {
                Text(title)
                    .foregroundStyle(isEnabled ? ForestixPalette.textPrimary : ForestixPalette.textTertiary)
                if let detail {
                    Text(detail)
                        .font(ForestixType.caption)
                        .foregroundStyle(caution ? ForestixPalette.confidenceWarn : ForestixPalette.textSecondary)
                }
            }
        }
        .padding(.vertical, ForestixSpace.xxs)
    }
}

#if os(iOS)
private struct ShareURLWrapper: Identifiable {
    let url: URL
    var id: URL { url }
}

private struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_: UIActivityViewController, context: Context) {}
}
#endif
