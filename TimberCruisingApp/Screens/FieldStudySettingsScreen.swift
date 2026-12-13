import SwiftUI
import Models
import Common

public struct FieldStudySettingsScreen: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var environment: AppEnvironment
    @ObservedObject private var store: FieldStudyStore
    @State private var draft: FieldStudyConfiguration
    @State private var saving = false
    @State private var message: String?
    #if os(iOS)
    @StateObject private var zipExport = ZIPFilesExport()
    private var exporting: Bool { zipExport.isPreparing }
    #else
    @State private var exporting = false
    @State private var exportURL: URL?
    #endif
    public init(store: FieldStudyStore) {
        self.store = store; _draft = State(initialValue: store.configuration)
    }
    public var body: some View {
        Form {
            Section {
                Toggle("Record field-study measurements", isOn: $draft.enabled)
                TextField("Study ID", text: $draft.studyId)
                TextField("Operator ID", text: $draft.operatorId)
                TextField("Protocol version", text: $draft.protocolVersion)
                Toggle("Lock protocol", isOn: $draft.protocolLocked)
                Stepper(value: $draft.plannedRepetitions, in: 1...999) {
                    settingValue("Planned repetitions", value: String(draft.plannedRepetitions))
                }
                Stepper(value: $draft.plannedRepeat, in: 1...max(1, draft.plannedRepetitions)) {
                    settingValue("Current repetition", value: String(draft.plannedRepeat))
                }
            } header: { ForestixSectionHeading(title: "Study protocol") }
            footer: { help("Once recording starts, update the protocol version before changing measurement settings.") }
            .listRowBackground(ForestixPalette.surface)
            Section {
                Toggle("Record elapsed time", isOn: $draft.recordTiming)
                Toggle("Record failed attempts", isOn: $draft.recordFailedAttempts)
                Toggle("Keep AI input and mask", isOn: $draft.preserveAiInputs)
            } header: { ForestixSectionHeading(title: "Recording") }
            .listRowBackground(ForestixPalette.surface)
            Section {
                NavigationLink("Target catalog / Reference observations") { FieldStudyTargetsScreen(store: store) }
                    .disabled(store.configuration.studyId.isEmpty)
                Toggle("Show target layer", isOn: $draft.mapOverlayEnabled)
                Toggle("Hide completed targets", isOn: $draft.hideCompletedTargets)
            } header: { ForestixSectionHeading(title: "Target map layer") }
            .listRowBackground(ForestixPalette.surface)
            Section {
                Toggle("Show nearby targets in AR", isOn: $draft.ar.enabled)
                Stepper(value: $draft.ar.maximumDistanceM, in: 1...100, step: 1) {
                    settingValue("Maximum distance", value: distanceLabel(draft.ar.maximumDistanceM))
                }
                Stepper(value: $draft.ar.maximumPoints, in: 1...20) {
                    settingValue("Maximum targets", value: String(draft.ar.maximumPoints))
                }
                Stepper(value: $draft.ar.maximumHorizontalAccuracyM, in: 0.1...100, step: 0.5) {
                    settingValue("Maximum horizontal uncertainty", value: distanceLabel(draft.ar.maximumHorizontalAccuracyM))
                }
                Stepper(value: $draft.ar.maximumFixAgeSeconds, in: 0.1...10, step: 0.5) {
                    settingValue("Maximum position age", value: String(format: "%.1f s", draft.ar.maximumFixAgeSeconds))
                }
                Stepper(value: $draft.ar.maximumHeadingAgeSeconds, in: 0.1...10, step: 0.5) {
                    settingValue("Maximum heading age", value: String(format: "%.1f s", draft.ar.maximumHeadingAgeSeconds))
                }
                Stepper(value: $draft.ar.maximumHeadingErrorDegrees, in: 0.1...45, step: 1) {
                    settingValue("Maximum heading uncertainty", value: String(format: "%.1f°", draft.ar.maximumHeadingErrorDegrees))
                }
                Stepper(value: $draft.ar.distanceHysteresisM, in: 0...10, step: 0.5) {
                    settingValue("Range buffer", value: distanceLabel(draft.ar.distanceHysteresisM))
                }
                Toggle("Show target distances", isOn: $draft.ar.showDistances)
            } header: { ForestixSectionHeading(title: "AR target overlay") }
            footer: { help("Target positions are approximate. Poor GPS hides markers, not measurement.") }
            .listRowBackground(ForestixPalette.surface)
            if settings.developerMode {
                methodsSection(.dbh, title: "DBH reference methods")
                methodsSection(.height, title: "Height reference methods")
                Section {
                    Toggle("Show references during measurement", isOn: $draft.showReferencesDuringMeasurement)
                } header: { ForestixSectionHeading(title: "Reference visibility") }
                .listRowBackground(ForestixPalette.surface)
            }
            if store.error != nil || !store.issues.isEmpty {
                Section {
                    if let error = store.error {
                        Label(error, systemImage: "exclamationmark.circle")
                            .foregroundStyle(ForestixPalette.confidenceBad)
                    }
                    if !store.issues.isEmpty {
                        Label("Archive issues: \(store.issues.count). Original files are retained.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(ForestixPalette.confidenceWarn)
                    }
                } header: { ForestixSectionHeading(title: "Archive status") }
                .listRowBackground(ForestixPalette.surface)
            }
            Section {
                Button(action: export) {
                    Label("Save complete field-study ZIP", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(ForestixPanelActionStyle())
                .disabled(exporting || saving || !store.loaded)
                .accessibilityIdentifier("fieldStudy.exportAll")
                #if !os(iOS)
                if exporting { ProgressView("Preparing ZIP…") }
                if let exportURL {
                    ShareLink("Share field-study ZIP",item: exportURL).accessibilityIdentifier("fieldStudy.shareExport")
                }
                #endif
            } header: { ForestixSectionHeading(title: "Archive export") }
            footer: { help("Includes records and raw files. Missing files are listed in audit.json.") }
            .listRowBackground(ForestixPalette.surface)
            Section {
                Button(saving ? "Saving…" : "Save configuration") { save() }
                    .buttonStyle(ForestixPanelActionStyle(primary: true))
                    .disabled(saving || !store.loaded || store.error != nil)
                    .accessibilityIdentifier("fieldStudy.saveConfiguration")
                if let message {
                    Text(message).font(ForestixType.caption)
                        .accessibilityIdentifier("fieldStudySettingsMessage")
                }
            }
            .listRowBackground(ForestixPalette.surface)
        }
        .forestixGroupedSurface()
        .navigationTitle("Field study")
        .disabled(!store.loaded || saving || exporting)
        #if os(iOS)
        .modifier(ZIPFilesExportPresentation(export: zipExport))
        #endif
        .onChange(of: store.configuration) { _, value in draft = value }
        .onChange(of: store.loaded) { _, loaded in if loaded { draft = store.configuration } }
        .onChange(of: draft.plannedRepetitions) { _, count in draft.plannedRepeat = min(draft.plannedRepeat,count) }
    }
    private func distanceLabel(_ meters: Double) -> String {
        settings.unitSystem == .imperial
            ? String(format: "%.1f ft", Units.metersToFeet(meters))
            : String(format: "%.1f m", meters)
    }
    private func help(_ message: String) -> some View {
        Text(message).font(ForestixType.caption).foregroundStyle(ForestixPalette.textSecondary)
    }
    private func settingValue(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(value).font(ForestixType.caption).monospacedDigit()
                .foregroundStyle(ForestixPalette.textSecondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value)
    }
    @ViewBuilder private func methodsSection(_ kind: FieldStudyKind, title: String) -> some View {
        Section {
            ForEach($draft.referenceMethods) { $method in
                if method.kind == kind {
                    VStack(alignment: .leading, spacing: ForestixSpace.xs) {
                        TextField("Method name", text: $method.name)
                            .accessibilityIdentifier("fieldStudy.referenceMethodName."+method.id)
                        Toggle("Enabled", isOn: $method.enabled)
                        Picker("Unit", selection: $method.unit) {
                            ForEach(FieldReferenceUnit.allCases.filter { $0.supports(kind) }, id: \.self) { u in Text(u.rawValue).tag(u) }
                        }
                        Picker("Role", selection: $method.role) {
                            Text("Ground truth").tag(FieldReferenceRole.groundTruth)
                            Text("Comparison").tag(FieldReferenceRole.comparison)
                        }
                    }
                }
            }
            Button {
                draft.referenceMethods.append(.init(name: "Comparison \(draft.referenceMethods.filter { $0.kind == kind }.count+1)",
                                                    kind: kind, unit: kind == .dbh ? .cm : .m))
            } label: { Label("Add reference method", systemImage: "plus") }
            .buttonStyle(ForestixPanelActionStyle())
            .disabled(draft.referenceMethods.count >= 50)
            .accessibilityIdentifier("fieldStudy.addReferenceMethod."+kind.rawValue)
        } header: { ForestixSectionHeading(title: title) }
        .listRowBackground(ForestixPalette.surface)
    }
    private func save() {
        saving = true; message = nil
        let next = FieldProtocolBinding.preparing(draft,from: store.configuration); let developer = settings.developerMode
        Task {
            do { try await store.saveConfiguration(next, developerMode: developer); message = "Configuration saved." }
            catch { message = error.localizedDescription }
            saving = false
        }
    }
    private func export() {
        #if os(iOS)
        message = nil
        zipExport.prepareCompleteStudy(environment: environment)
        #else
        guard !exporting else { return }; exporting = true; exportURL = nil; message = nil
        Task {
            do {
                let output = try await FieldStudyExportApplication.build(environment: environment)
                exportURL = output.url
                message = output.report.distanceWarning ?? "Exported \(output.report.measurementCount) attempts, \(output.report.referenceCount) reference observations and \(output.report.rawBundleCount) raw bundles. Integrity issues: \(output.report.issues.count). See audit.json."
            } catch { message = "Export failed: "+error.localizedDescription }
            exporting = false
        }
        #endif
    }
}
