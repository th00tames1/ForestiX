import SwiftUI
import AR
import Common
import Sensors

#if os(iOS)
struct DBHDistanceValidationScreen: View {
    @EnvironmentObject private var settings: AppSettings
    @Environment(\.scenePhase) private var phase
    @Environment(\.dismiss) private var dismiss
    @AppStorage(DBHDistanceSeries.activePreference) private var savedSeries = Data()
    @AppStorage(DBHDistanceSeries.modePreference) private var enabled = false
    @State private var heightDone = false
    @State private var notice = ""
    @State private var station: Int?
    @State private var checkedSeries: UUID?
    @State private var distance: Double?
    @State private var busy = false
    @State private var confirmEnd = false
    private let session = ARKitSessionManager.shared
    private var series: DBHDistanceSeries? { try? JSONDecoder().decode(DBHDistanceSeries.self, from: savedSeries) }

    var body: some View {
        Group {
            if !DBHDistanceSeries.fromMeasure(developer: settings.developerMode, enabled: enabled) || series == nil {
                Button("Back to map") { dismiss() }
            } else if let series {
                if checkedSeries != series.id {
                    ProgressView("Checking saved stations…")
                } else if series.includeHeight == true, !heightDone {
                    HeightScanScreen(viewModel:HeightScanViewModel(calibration:.identity),onAccept:{ result,meta in
                        guard let id=meta.measurementId else { return false }
                        let photo = meta.photoPath
                        do { try await Task.detached(priority:.utility) { try series.saveHeight(result,measurementID:id,photo:photo) }.value; heightDone=true; return true }
                        catch { return false }
                    },fieldTargetLocked:true,allowsFieldTargetSelection:false,treeName:series.treeID,distanceValidation:true,
                    stationPanel:station.map { n in { raycaster in AnyView(panel(series,n,sharedRaycaster:raycaster)) } })
                    .id(series.id)
                    .overlay(alignment: .topTrailing) { sessionOptions }
                } else if let station {
                    panel(series,station,sharedRaycaster:nil)
                        .overlay(alignment: .topTrailing) { sessionOptions }
                } else {
                    Form {
                        Text("\(series.treeID) · 5 of 5 stations saved")
                        if series.includeHeight == true { Text("Height saved") }
                        Text("Review or add reference measurements in Field Log → Quick Measure.")
                        Text("Export: Raw captures → Complete field-study ZIP.")
                        Button("Done") { finish() }
                    }
                }
            }
        }
        .interactiveDismissDisabled(busy)
        .confirmationDialog("End this tree early?",isPresented:$confirmEnd,titleVisibility:.visible) {
            Button("End this tree") { finish() }
            Button("Continue",role:.cancel) {}
        } message: { Text("Saved stations are kept. Uncaptured stations will have no record.") }
        .task(id:savedSeries) {
            guard let series else { return }
            let state = await Task.detached(priority:.utility) { (series.next(),series.heightSaved()) }.value
            guard !Task.isCancelled else { return }
            station = state.0; heightDone = state.1; checkedSeries = series.id
            if let n = station, series.hasStationFolder(n) { notice = "\(n) m record incomplete. Retake this station." }
        }
    }

    private var sessionOptions: some View {
        Menu { Button("End this tree") { confirmEnd = true } }
            label: { Image(systemName:"ellipsis.circle.fill").font(.title2).padding(10)
                .foregroundStyle(.white).background(.black.opacity(0.65), in: Circle()).accessibilityLabel("Session options") }
            .disabled(busy).padding(.trailing,12)
    }

    private func finish() { savedSeries = Data(); dismiss() }

    private func panel(_ series: DBHDistanceSeries, _ n:Int, sharedRaycaster:ARCenterRaycaster?) -> some View {
        DBHScanScreen(viewModel: DBHScanViewModel(calibration:.identity), fieldTargetLocked:true,
            allowsFieldTargetSelection:false, ownsCamera:sharedRaycaster == nil, sharedRaycaster:sharedRaycaster,
            stationBusy:busy, stationControls:{ AnyView(VStack(spacing:8) {
                MeasureValuePill(series.treeID+" · "+DBHDistanceSeries.mark(n),size:.medium)
                MeasureValuePill(distance.map { String(format:"Phone: %.2f m",$0) } ?? "Phone: —",dimmed:true)
                if busy || !notice.isEmpty { MeasureValuePill(busy ? "Saving…" : notice) }
                MeasureShutterRow(capture: {
                    guard !busy, phase == .active, station == n else { return }
                    busy = true; notice = ""
                    Task { await capture(series, station:n, size:session.captureViewportSize) }
                }).disabled(busy || phase != .active)
            }) })
            .task(id: phase) {
                guard phase == .active else { return }
                defer { distance = nil }
                while !Task.isCancelled {
                    let now = ProcessInfo.processInfo.systemUptime
                    distance = session.latestDepthFrame.flatMap {
                        (0...0.5).contains(now-$0.timestamp) ? DBHDistanceSeries.centreDistance($0,size:session.captureViewportSize) : nil
                    }
                    try? await Task.sleep(for:.milliseconds(200))
                }
            }
    }

    @MainActor private func capture(_ series: DBHDistanceSeries, station n: Int, size: CGSize) async {
        defer { busy = false }
        guard settings.developerMode, phase == .active else { return }
        if let reason = PortraitSceneState.shared.captureStatus().message { notice = reason; return }
        let service = DBHSnapshotCaptureService.live(session:session,requireSceneDepth:true)
        let start = ProcessInfo.processInfo.systemUptime
        var paired = service.acquire()
        while paired == nil && ProcessInfo.processInfo.systemUptime-start < AutoSafetyPolicy.pairedInputWaitSeconds && phase == .active {
            try? await Task.sleep(for: .seconds(AutoSafetyPolicy.pairedInputPollSeconds))
            paired = service.acquire()
        }
        guard let input = paired, phase == .active, settings.developerMode,
              input.frame.viewportRevision == session.currentViewportRevision else {
            notice = "No paired photo and depth frame yet. Stay at this mark and retry."; return
        }
        do {
            // Prepare the immutable photo before inference; even a hung or missing
            // model must not discard an available pair or switch into Adjust.
            guard let photo = await Task.detached(priority:.userInitiated,operation:{ input.referenceJPEG() }).value else {
                notice = "Photo not saved. Retry this station."; return
            }
            let tracked = try? await service.worker.run(timeout:service.processingTimeout) { work in
                try work.retryBusy { try service.infer(input,size,UUID().uuidString,false,start) }
            }
            let cm = try await Task.detached(priority:.utility) {
                try series.save(station:n,frame:input.frame,photo:photo,size:size,
                    observation:tracked?.observation,inferenceRan:tracked != nil)
            }.value
            notice = cm.map { String(format:"%d m saved · %.1f cm",n,$0) } ?? "\(n) m saved · no Auto DBH"
            station = await Task.detached(priority:.utility) { series.next(startingAt:n+1) }.value
        } catch {
            notice = "Not saved. Retry this station. " + error.localizedDescription
            station = await Task.detached(priority:.utility) { series.next() }.value
        }
    }
}
#endif
