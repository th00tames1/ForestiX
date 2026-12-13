#if os(iOS)
import SwiftUI
import UIKit
import Sensors

/// The primary save is local. A document picker can export an additional copy.
/// The Files picker gets only a URL, never an in-memory copy of the archive.
@MainActor
final class ZIPFilesExport: ObservableObject {
    struct Prepared {
        let url: URL
        var auditSummary: String? = nil
    }

    struct SaveRequest: Identifiable {
        let id = UUID()
        let source: URL
    }

    enum SaveOutcome {
        case saved(String)
        case cancelled
        case failed
    }

    @Published private(set) var isPreparing = false
    @Published private(set) var lastPrepared: Prepared?
    @Published private(set) var notice: String?
    @Published var error: String?
    @Published var pickerItem: SaveRequest?
    @Published private(set) var localFolder: String?
    private var activeSaveID: UUID?
    private var pendingOutcome: SaveOutcome?

    var isBusy: Bool { isPreparing || activeSaveID != nil }

    func prepare(_ build: @escaping @MainActor () async throws -> Prepared) {
        guard !isBusy else { return }
        isPreparing = true
        notice = nil
        error = nil
        Task {
            do {
                let artifact = try await build()
                lastPrepared = artifact
                localFolder = nil
                do {
                    let source = artifact.url
                    let saved = try await Task.detached(priority: .utility) {
                        let documents = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                                    appropriateFor: nil, create: true)
                        return try RawCaptureStore.savePreparedZIP(source, documents: documents)
                    }.value
                    lastPrepared = Prepared(url: saved, auditSummary: artifact.auditSummary)
                    let device = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
                    let folder = "Files → On My \(device) → Forestix → Exports"
                    localFolder = folder
                    notice = "Saved: \(folder)"
                } catch {
                    notice = "Local save failed. Choose another location."
                    self.error = "\(error.localizedDescription) Use Save ZIP to save the prepared file elsewhere."
                }
                isPreparing = false
            } catch {
                isPreparing = false
                self.error = error.localizedDescription
                notice = lastPrepared == nil ? "ZIP could not be prepared." : "Export failed. Previous ZIP still available."
            }
        }
    }

    func prepareCompleteStudy(environment: AppEnvironment) {
        guard !isBusy else { return }
        guard environment.fieldStudy.loaded else {
            error = "Field-study archive is still loading. Retry shortly."
            return
        }
        prepare {
            let artifact = try await FieldStudyExportApplication.build(environment: environment)
            let report = artifact.report
            return Prepared(url: artifact.url, auditSummary: report.distanceWarning
                ?? "ZIP contains \(report.measurementCount) attempts, \(report.referenceCount) reference observations and \(report.rawBundleCount) raw bundles. Integrity issues: \(report.issues.count). See audit.json.")
        }
    }

    func saveLastZIP() {
        guard !isBusy, let source = lastPrepared?.url else { return }
        guard source.isFileURL,
              let metadata = try? source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              metadata.isRegularFile == true, (metadata.fileSize ?? 0) > 0,
              FileManager.default.isReadableFile(atPath: source.path) else {
            lastPrepared = nil
            notice = "ZIP is no longer available."
            error = "Prepare a new ZIP, then choose where to save it."
            return
        }
        let request = SaveRequest(source: source)
        activeSaveID = request.id
        pendingOutcome = nil
        error = nil
        notice = "Choose where to save the ZIP."
        pickerItem = request
    }

    func pickerFinished(_ result: SaveOutcome, id: UUID) {
        guard activeSaveID == id, pendingOutcome == nil else { return }
        pendingOutcome = result
        pickerItem = nil
    }

    func pickerDismissed() {
        guard activeSaveID != nil else { return }
        let result = pendingOutcome ?? .cancelled
        activeSaveID = nil
        pendingOutcome = nil
        switch result {
        case .saved(let filename):
            notice = "Saved to Files: \(filename)"
        case .cancelled:
            notice = localFolder.map { "Local ZIP: \($0)" } ?? "Save not confirmed. ZIP ready to retry."
        case .failed:
            notice = localFolder.map { "Local ZIP: \($0)" } ?? "ZIP ready to retry."
            error = "Files did not confirm the additional copy. Choose another destination."
        }
    }
}

struct ZIPFilesExportPresentation: ViewModifier {
    @ObservedObject var export: ZIPFilesExport

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom, spacing: 0) { statusBar }
            .sheet(item: $export.pickerItem, onDismiss: export.pickerDismissed) { request in
                ZIPFilesPicker(source: request.source) { outcome in
                    export.pickerFinished(outcome, id: request.id)
                }
            }
            .alert("ZIP export failed", isPresented: Binding(
                get: { export.error != nil },
                set: { if !$0 { export.error = nil } })
            ) {
                Button("OK", role: .cancel) { export.error = nil }
            } message: {
                Text(export.error ?? "")
            }
    }

    @ViewBuilder private var statusBar: some View {
        if export.isPreparing || export.notice != nil || export.lastPrepared != nil {
            VStack(alignment: .leading, spacing: 4) {
                if export.isPreparing {
                    ProgressView("Preparing ZIP…")
                } else {
                    HStack(alignment: .center, spacing: 12) {
                        Text(export.notice ?? "ZIP ready to save.")
                            .font(.footnote)
                            .accessibilityIdentifier("rawCaptures.exportNotice")
                        Spacer(minLength: 0)
                        if export.lastPrepared != nil {
                            Button(export.localFolder == nil ? "Save ZIP" : "Save a copy") { export.saveLastZIP() }
                                .buttonStyle(.bordered)
                                .disabled(export.isBusy)
                                .accessibilityIdentifier("rawCaptures.saveLastZIP")
                        }
                    }
                    if let saved = export.lastPrepared, export.localFolder != nil {
                        Text(saved.url.lastPathComponent).font(.caption2).lineLimit(1).truncationMode(.middle)
                    }
                    if let audit = export.lastPrepared?.auditSummary {
                        Text(audit).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(.regularMaterial)
        }
    }
}

private struct ZIPFilesPicker: UIViewControllerRepresentable {
    let source: URL
    let onFinish: @MainActor (ZIPFilesExport.SaveOutcome) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(source: source, onFinish: onFinish) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let controller = UIDocumentPickerViewController(forExporting: [source], asCopy: true)
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_: UIDocumentPickerViewController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let source: URL
        let onFinish: @MainActor (ZIPFilesExport.SaveOutcome) -> Void

        init(source: URL, onFinish: @escaping @MainActor (ZIPFilesExport.SaveOutcome) -> Void) {
            self.source = source
            self.onFinish = onFinish
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let destination = urls.first, destination.isFileURL,
                  destination.standardizedFileURL != source.standardizedFileURL,
                  !destination.lastPathComponent.isEmpty else {
                onFinish(.failed)
                return
            }
            // Only the returned destination's name; do not read a security-scoped file.
            onFinish(.saved(destination.lastPathComponent))
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onFinish(.cancelled)
        }
    }
}
#endif
