// Spec §4.3 DBH state machine + §5.2 screen contract. Observes
// ARKitSessionManager for depth frames, buffers a burst on user tap,
// runs DBHEstimator, and surfaces the state transitions for the view.
//
// The view model is cross-platform. On iOS it starts a real ARKit
// session via ARKitSessionManager; on macOS the same session type
// compiles to a no-op stub so previews/snapshots compile unchanged.
// Tests drive the state machine directly through the `preview` factory.

import Foundation
import simd
#if canImport(UIKit)
import UIKit
#endif
import Combine
import Models
import Common
import Sensors

@MainActor
public final class DBHScanViewModel: ObservableObject {

    // MARK: - §4.3 DBHScanState

    public enum State: Equatable, Sendable {
        case idle
        case aligning
        case armed
        case capturing
        case fitted
        case accepted
        case rejected
        case manualEntry
        // The AR-caliper (arAwaitingLeft/arAwaitingRight) and AR-motion
        // (vioAiming/vioCapturing) stages were removed with their capture
        // arms — the DBH scan is the depth path plus manual entry.
    }

    // MARK: - Published surface

    @Published public private(set) var state: State = .idle
    @Published public private(set) var result: DBHResult?
    /// Bumped once per completed burst (incl. rejected) so the screen can
    /// fire research logging exactly when a new measurement is committed.
    @Published public private(set) var resultGeneration: Int = 0
    @Published public private(set) var measurementId: String?
    @Published public private(set) var rawAIRecordingWarning: String?
    public var onFieldCaptureEvent: (@MainActor @Sendable (FieldCaptureEvent) -> Void)?
    public var fieldCapturePermission: (@MainActor @Sendable (_ typed: Bool,_ continuing: Bool) -> String?)?
    private var burstFieldAI = FieldAIProvenance()
    private var liveMaskInferenceId: String?
    private var lastSuccessfulInferenceId: String?
    private var userAdjustedBoundary = false
    private var lastInferenceHadMask = false
    private var boundaryInferenceId: String?
    private var latestAIRecordSource: (any RawAIRecordSource)?
    private var liveAIRecordSource: (any RawAIRecordSource)?
    private var boundaryAIRecordSource: (any RawAIRecordSource)?
    private var burstAIRecordSource: (any RawAIRecordSource)?
    /// The final Auto photo is this captured input, never a later live screen.
    public private(set) var snapshotReference: RawCameraJPEG?
    public private(set) var snapshotMask: LiveStemMask?
    public private(set) var snapshotGuide: StemExtent?
    public private(set) var snapshotViewSize: CGSize = .zero
    private var snapshotInferencePending = false
    private var snapshotCaptureTask: Task<Void, Never>?
    private var snapshotContext: RawCaptureContext?
    private let snapshotCaptureService: DBHSnapshotCaptureService
    public func noteUserBoundaryAdjustment() {
        userAdjustedBoundary = true; boundaryInferenceId = nil; boundaryAIRecordSource = nil
    }
    private func fieldAI(applied: Bool = false) -> FieldAIProvenance {
        AIBoundaryProvenance.snapshot(enabled: segmentationEnabled,usingBracket: applied,lastInferenceId: lastSuccessfulInferenceId,
            lastHadMask: lastInferenceHadMask,boundaryInferenceId: boundaryInferenceId,userEdited: userAdjustedBoundary)
    }
    private func aiSource(for ai: FieldAIProvenance) -> (any RawAIRecordSource)? {
        let candidates = [burstAIRecordSource,boundaryAIRecordSource,liveAIRecordSource,latestAIRecordSource]
        return candidates.compactMap { $0 }.first { $0.inferenceId == ai.inferenceId }
    }
    @discardableResult private func beginFieldCapture(typed: Bool = false) -> String? {
        if let reason = fieldCapturePermission?(typed,false) { captureRefusalReason = reason; return nil }
        let id = UUID().uuidString; measurementId = id
        burstAIRecordSource = nil
        rawAIRecordingWarning = nil
        onFieldCaptureEvent?(.started(id: id,rawRequested: rawCaptureEnabled,aiEnabled: segmentationEnabled,typed: typed))
        return id
    }
    @Published public private(set) var crosshairIsStable: Bool = false
    /// Disabled only by the canned preview factory; live iPad measurements
    /// require the actual scene lock and a frame from the current viewport.
    private var usesLiveOrientationSafety = true
    @Published public var manualDbhCm: String = ""
    @Published public private(set) var unsupportedBanner: String?
    /// Cheap single-frame DBH estimate updated in real time while the
    /// cruiser is aiming. Lets the HUD show "~ 34 cm" near the crosshair
    /// before a formal capture. nil when the strip can't be trusted.
    /// The authoritative measurement still runs the full §7.1 burst.
    @Published public private(set) var previewDbhCm: Double?
    /// Full single-frame preview fit — exposes centre + radius so the
    /// scan screen can overlay a 3D cylinder at the trunk's world
    /// position and show distance from the camera to the stem axis.
    @Published public private(set) var previewFit: DBHEstimator.PreviewFit?
    /// Horizontal distance from the camera to the preview's stem axis.
    /// Updated on every depth frame; nil when no preview is available.
    @Published public private(set) var distanceToStemCenterM: Float?
    /// World-space Y (metres) of the guide row, used by the 3D cylinder
    /// so it's rendered at DBH height instead of floating in mid-air.
    @Published public private(set) var guideRowWorldY: Float?
    /// Confidence tier of the published preview value. nil whenever
    /// `previewDbhCm` is nil (red fits suppress the value too).
    @Published public private(set) var previewTier: ConfidenceTier?
    /// HUD status string when `previewDbhCm` can't be trusted —
    /// either "Stabilizing…" while the value is still settling or the
    /// fit's rejection reason on red. nil while a green/yellow value
    /// is being shown.
    @Published public private(set) var previewStatusText: String?
    /// True when `previewStatusText` is the developer-mode BENCH DIAGNOSTIC
    /// (axis / handle fractions / depth grid) rather than advice to the
    /// cruiser. The screen suppresses the acquisition hint whenever a
    /// specific advice line is already up — two sentences telling the
    /// cruiser different things about one failure is worse than one — but a
    /// diagnostic is not advice, so it must not suppress anything.
    ///
    /// Developer mode is NOT bench-only in this repo: the tape-truth field,
    /// the research CSV row and the typed-truth capture are all gated on it,
    /// so the accuracy-study cruiser works with it ON in the stand. Letting
    /// the diagnostic suppress the hint hid field report 15's one sentence
    /// of guidance from the only operator the study depends on, and made iOS
    /// print something different from Android for the identical state.
    @Published public private(set) var previewStatusIsDiagnostic: Bool = false

    // MARK: - ADJUST live-readout settling (field round 10)

    /// True while the ADJUST bracket is spanning more than one surface, so the
    /// number on screen is the last one taken off bark rather than this tick's.
    ///
    /// THE DEFECT THIS ANSWERS is the diameter that jumps by inches with the
    /// phone held still — see `DBHEstimator.bracketCoreDepthSpreadM` for the
    /// measurement and the cause. The correction is HERE and not in the
    /// estimator because the estimator is frozen and does not need correcting:
    /// capture computes a fresh fit from one latched frame. This hold only
    /// steadies the live readout while the cruiser places the handles; its
    /// historical value is never substituted for the captured measurement.
    ///
    /// WHY HOLD RATHER THAN BLANK. A bad tick lands roughly one time in ten at
    /// 10 Hz, so blanking on each one would strobe the number in and out —
    /// harder to read than the jump it replaces. Holding shows the most recent
    /// diameter actually measured across bark, which is a real reading and not
    /// an invented one, and a good tick publishes immediately, so a handle drag
    /// still tracks the handles exactly as the ADJUST design requires. Only a
    /// SUSTAINED bad run (`bracketUnsettledGraceSec`) blanks the value, and
    /// then it says why in a sentence.
    @Published public private(set) var bracketDepthUnsettled: Bool = false

    /// How long the bracket may keep reading two surfaces before the held
    /// value stops being current enough to show.
    ///
    /// 1.0 s is long enough that the intermittent excursion never reaches it
    /// (it is one or two ticks) and short enough that a cruiser who has walked
    /// the bracket off the stem is told so while they are still holding it
    /// there, rather than reading a stale number.
    private static let bracketUnsettledGraceSec: TimeInterval = 1.0

    /// Advice for a bracket that is spanning the stem AND what is behind it.
    /// Byte identical to the Android `BRACKET_TWO_SURFACES` constant.
    ///
    /// NOT "widen it", for the same reason as the sibling line below: a wider
    /// bracket takes in more background and more diameter at once.
    public static let bracketTwoSurfacesText =
        "The bracket is reading past the trunk — narrow it onto the bark, or step closer."

    /// Monotonic time the ADJUST bracket last measured a single surface, or nil
    /// before the first such tick of this aiming session.
    private var lastSettledBracketAt: TimeInterval?
    /// The most recent diameter measured across one surface — what the readout
    /// holds while an excursion passes.
    private var lastSettledBracketCm: Double?
    /// True once `acquisitionStallSec` of aiming has gone by without a
    /// single usable fit. Field report 15: when depth won't resolve, the
    /// screen said nothing and the cruiser had no way to know that a small
    /// movement — or standing at a different distance — is what unblocks
    /// it. The screen turns this into one sentence of guidance; it never
    /// affects what gets measured.
    @Published public private(set) var acquisitionStalled: Bool = false
    /// Uptime of the last preview tick that produced a fit. Seeded when
    /// aiming begins so the hint waits out the full interval rather than
    /// flashing up on the first frame.
    private var lastFitTime: TimeInterval = 0
    private let acquisitionStallSec: TimeInterval = 2.0
    /// How long without a preview tick before the line on the value strip is
    /// treated as describing a frame that no longer exists. Five missed
    /// preview intervals (the throttle is 0.1 s), so an ordinary hiccup can't
    /// trip it and a real stop is caught inside one stall interval.
    private let depthSilentSec: TimeInterval = 0.5
    /// Drives the stall clock independently of depth delivery.
    ///
    /// `updateAcquisitionStall` runs only inside `handleDepthFrame`, so on
    /// its own it measures "frames that produced no fit" — not "no fit".
    /// The states the cruiser is actually stuck in include the ones where
    /// NO frame arrives at all: a session interruption, thermal throttle,
    /// or a frame whose `sceneDepth` is nil so the manager publishes
    /// nothing. Those froze `acquisitionStalled` at whatever it last was
    /// and the hint never came up. Android ticks its stall outside the
    /// frame block for exactly this reason (DBHScanScreen.kt).
    private var stallTicker: Timer?

    // MARK: - Auto arm gate

    /// Depth window the Auto crosshair may arm in.
    ///
    /// Read the estimator's admission window instead of maintaining a
    /// second range that can disagree with preview and capture.
    public static let armDepthRangeM = DBHEstimator.usableTapDepthM

    /// Why the last "+" did nothing. A capture button that refuses in silence
    /// is indistinguishable from a broken one — the same defect that was
    /// fixed on the height anchor tap (`HeightScanViewModel.cameraNotReadyText`).
    /// Cleared as soon as the condition it describes lifts, so it can never
    /// outlive its own truth.
    @Published public private(set) var captureRefusalReason: String?

    /// Tap refusals. Byte identical to the Android `DBHScanScreen.kt`
    /// constants of the same names.
    ///
    /// These do not hard-code a range. The direction to walk is the action.
    public static let tooFarText =
        "Too far from the trunk to read depth — step closer, then tap + again."
    public static let tooCloseText =
        "Too close to the trunk to read depth — step back, then tap + again."
    public static let noTrunkLockText =
        "No trunk lock yet — hold the crosshair on the bark until a diameter shows, then tap + again."

    // MARK: - Manual edge-bracket (ADJUST) mode

    /// True while the DBH ADJUST mode is active: the live estimate and
    /// the capture burst measure the span between the two user-placed
    /// edge handles instead of the automatic edge-finder. Depth method
    /// only — the screen never enables it for the AR caliper/motion
    /// developer modes.
    @Published public var edgeAdjustActive: Bool = false {
        // The held ADJUST value goes with the latch: it was measured through
        // the bracket, and there is no bracket outside this mode.
        didSet {
            if edgeAdjustActive && segmentationEnabled {
                if let guide = liveStemGuideExtent {
                    edgeBracketLeftFraction = guide.leftFraction
                    edgeBracketRightFraction = guide.rightFraction
                }
                stopSegmentationFeed()
            }
            if !edgeAdjustActive {
                resetBracketSettling()
            }
        }
    }
    /// Handle positions as fractions (0…1) of the on-screen walk axis —
    /// the same normalisation `PreviewFit.stripLeftFraction` uses, so
    /// screen x-fraction ↔ depth walk-axis fraction is the existing
    /// view↔depth mapping the fit-chord overlay already relies on.
    ///
    /// These initial values are a PLACEHOLDER, not the first-run bracket:
    /// `DBHScanScreen.onAppear` seeds both handles from the remembered
    /// width (`AppSettings.dbhBracketHalfWidth`) before depth is
    /// subscribed, and that is the number the cruiser sees. They are
    /// written from the same constant so a unit test or a preview that
    /// drives the view model directly starts somewhere sane rather than at
    /// a bracket across half the screen.
    @Published public var edgeBracketLeftFraction: Double
        = 0.5 - AppSettings.defaultBracketHalfWidth
    @Published public var edgeBracketRightFraction: Double
        = 0.5 + AppSettings.defaultBracketHalfWidth
    /// True when the most recently committed result was captured in
    /// ADJUST mode — recorded as the entry's "capture_mode" tag
    /// ("manual" vs "auto").
    @Published public private(set) var resultCapturedManually: Bool = false

    /// WHICH HAND PLACED THE EDGES — "auto", "manual", or "segmented".
    ///
    /// `resultCapturedManually` cannot carry this: it is a Bool, and a
    /// model-placed bracket is a bracket, so it read "manual" and was
    /// indistinguishable in the record from a thumb. The whole argument for
    /// routing segmentation through the bracket was that a corpus could be
    /// split on it later, and that is only true if the record says which.
    @Published public private(set) var resultCaptureMode: String = "auto"

    @Published public private(set) var autoAlignmentBusy = false
    @Published public private(set) var autoAlignmentMessage: String?
    /// Independent of mask acquisition: a missing stem must not hide an
    /// out-of-range depth reading. Reads the existing frame, without copying it.
    public func liveDepthRangeMessage(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> String? {
        guard state == .idle || state == .aligning || state == .armed || state == .rejected,
              !autoAlignmentPaused, let frame = session.latestDepthFrame,
              orientationRefusal(for: frame) == nil else { return nil }
        return Self.depthRangeMessage(frame: frame, viewSize: viewSize, now: now,
                                      imperial: unitSystem == .imperial)
    }

    static func depthRangeMessage(frame: ARDepthFrame, viewSize: CGSize, now: TimeInterval,
                                  imperial: Bool) -> String? {
        guard viewSize.width.isFinite, viewSize.height.isFinite,
              viewSize.width > 1, viewSize.height > 1, let mapping = frame.viewMapping else { return nil }
        let p = mapping.viewToDepth(x: viewSize.width/2, y: viewSize.height/2)
        let distance = DBHRangeGuidance.median(centerX: p.x, centerY: p.y,
            width: frame.width, height: frame.height) { x,y in
                frame.confidence(atX: x,y: y) >= 1 ? frame.depth(atX: x,y: y) : 0
            }
        return DBHRangeGuidance.message(distanceMeters: distance, ageSeconds: now-frame.timestamp, imperial: imperial)
    }

    @Published public private(set) var liveStemMask: LiveStemMask?
    @Published public private(set) var liveStemGuideExtent: StemExtent?
    public var autoAlignmentPaused = false {
        didSet { if autoAlignmentPaused { clearLiveAutoLock() } }
    }
    @Published public private(set) var segmenterAvailability: SegmenterAvailability = .noModel
    /// Auto is explicit and user-facing; developer settings do not gate it.
    @Published public var segmentationEnabled = false {
        didSet {
            guard segmentationEnabled != oldValue else { return }
            if segmentationEnabled { startSegmentationFeed() }
            else { pauseSegmentationFeed(); clearLiveAutoLock() }
        }
    }
    private var liveMaskPreview = LiveStemMaskPreview()
    private var liveMaskFrame: ARDepthFrame?
    #if DEBUG
    private var liveAutoLastDiagnostic = -Double.infinity
    #endif
    private var liveAutoGeneration: UInt64 = 0
    #if canImport(OnnxRuntimeBindings)
    private var segmentationTask: Task<Void, Never>?
    #endif

    public func requestAutoAlignment() {
        guard state == .idle || state == .aligning || state == .armed || state == .rejected else { return }
        edgeAdjustActive = false
        userAdjustedBoundary = false
        lastSuccessfulInferenceId = nil
        lastInferenceHadMask = false; boundaryInferenceId = nil
        latestAIRecordSource = nil; boundaryAIRecordSource = nil
        clearLiveAutoLock()
        autoAlignmentMessage = "Finding stem…"
        segmentationEnabled = true
        startSegmentationFeed()
    }

    private func clearLiveAutoLock() {
        liveMaskPreview.reset(); liveMaskFrame = nil; liveStemMask = nil
        liveMaskInferenceId = nil
        liveAIRecordSource = nil
        liveStemGuideExtent = nil
    }

    private func expireLiveMask(at time: Double) {
        if liveMaskPreview.expire(at: time) == nil {
            if liveStemMask != nil { liveStemMask = nil }
            liveMaskFrame = nil
            liveMaskInferenceId = nil
            liveAIRecordSource = nil
        }
        if liveStemGuideExtent != liveMaskPreview.guideExtent {
            liveStemGuideExtent = liveMaskPreview.guideExtent
        }
        // No depth callbacks may arrive during an outage. Expiry must still
        // retire the Auto readout instead of leaving a stale number on screen.
        if segmentationDroveTheBracket, liveMaskPreview.bracketForDepth(at: time) == nil,
           state == .idle || state == .aligning || state == .armed {
            if previewFit != nil { previewFit = nil }
            if previewDbhCm != nil { previewDbhCm = nil }
            if previewTier != nil { previewTier = nil }
            if distanceToStemCenterM != nil { distanceToStemCenterM = nil }
            if guideRowWorldY != nil { guideRowWorldY = nil }
            if crosshairIsStable { crosshairIsStable = false }
            if isStable { isStable = false }
            resetBracketSettling()
            if state == .armed { state = .aligning }
        }
    }

    private func validateLiveMask(for frame: ARDepthFrame, at time: Double) {
        if let source = liveMaskFrame {
            let decision = LiveStemResultPolicy.evaluate(age: time - source.timestamp,
                travelMeters: Double(simd_distance(source.cameraPoseWorld.columns.3, frame.cameraPoseWorld.columns.3)),
                facingDot: Double(simd_dot(source.cameraPoseWorld.columns.2, frame.cameraPoseWorld.columns.2)),
                mappingCompatible: source.viewMapping == frame.viewMapping &&
                    source.viewportRevision == frame.viewportRevision &&
                    source.width == frame.width && source.height == frame.height,
                upDot: Double(simd_dot(source.cameraPoseWorld.columns.1, frame.cameraPoseWorld.columns.1)))
            if !decision.displayMask { liveMaskPreview.reset(); liveMaskFrame = nil }
        }
        expireLiveMask(at: time)
    }

    private var liveAutoHasBracket: Bool {
        liveMaskPreview.bracketForDepth(at: ProcessInfo.processInfo.systemUptime) != nil
    }

    #if canImport(OnnxRuntimeBindings)
    private struct SegmentationTick {
        let id = UUID().uuidString
        let buffer: CVPixelBuffer
        let frame: ARDepthFrame
        let viewSize: CGSize
        let generation: UInt64
        let started: Double
        let recordAI: Bool
        let imageMetadata: RawCapturedImage?
    }

    /// One worker, up to 16 Hz (8 Hz under thermal pressure). No AR buffer retained.
    private func startSegmentationFeed() {
        guard segmentationEnabled, segmentationTask == nil else { return }
        let generation = liveAutoGeneration
        segmentationTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let tick = self?.prepareSegmentationTick(generation: generation) else {
                    try? await Task.sleep(nanoseconds: UInt64(LiveAutoCadence.idleSeconds*1_000_000_000))
                    continue
                }
                self?.autoAlignmentBusy = true
                let outcome = await Task.detached(priority: .userInitiated) {
                    Result {
                        try YoloBoundaryAligner.withShared { model in
                            if tick.recordAI { return try model.trackWithCapture(buffer: tick.buffer,frame: tick.frame,
                                viewSize: tick.viewSize,id: tick.id,sourceImage: tick.imageMetadata,started: tick.started) }
                            return YoloTrackedCapture(observation: try model.track(buffer: tick.buffer,frame: tick.frame,viewSize: tick.viewSize))
                        }
                    }
                }.value
                guard !Task.isCancelled else { return }
                self?.applyLiveAuto(outcome, tick: tick)
                let elapsed = ProcessInfo.processInfo.systemUptime - tick.started
                let cadenceDelay = LiveAutoCadence.delaySeconds(elapsed: elapsed,
                    thermallyLimited: ProcessInfo.processInfo.thermalState != .nominal)
                let failed: Bool
                switch outcome { case .success: failed = false; case .failure: failed = true }
                let delay = AutoSafetyPolicy.liveInferenceDelaySeconds(cadenceDelay: cadenceDelay, failed: failed)
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }

    private func prepareSegmentationTick(generation: UInt64) -> SegmentationTick? {
        guard generation == liveAutoGeneration, segmentationEnabled, !edgeAdjustActive, !autoAlignmentPaused,
              state == .idle || state == .aligning || state == .armed else { return nil }
        if let refusal = orientationRefusal(for: session.latestDepthFrame) {
            clearLiveAutoLock(); autoAlignmentMessage = refusal; return nil
        }
        let now = ProcessInfo.processInfo.systemUptime
        // Check the cheap refusal conditions before allocating/copying RGB.
        // Keep the deep snapshot itself: the worker must not retain ARKit's
        // original camera buffer or let another inference overwrite its input.
        guard let frame = session.latestDepthFrame, frame.viewMapping != nil,
              now >= frame.timestamp, now - frame.timestamp <= 0.25,
              viewSize.width > 1, viewSize.height > 1 else {
            liveMaskPreview.update(nil, at: now)
            expireLiveMask(at: now)
            return nil
        }
        let recordAI = rawCaptureEnabled && rawCapturePreserveAIInputs
        let input = recordAI ? session.currentCameraInputSnapshot() : nil
        guard let live = input?.buffer ?? session.currentCameraPixelBuffer(),let buffer = Self.copyPixelBuffer(live) else { return nil }
        return SegmentationTick(buffer: buffer, frame: frame, viewSize: viewSize,
                                generation: generation, started: now,recordAI: recordAI,imageMetadata: input?.metadata)
    }

    private func applyLiveAuto(_ outcome: Result<YoloTrackedCapture, Error>, tick: SegmentationTick) {
        if tick.generation == liveAutoGeneration { autoAlignmentBusy = false }
        guard tick.generation == liveAutoGeneration, segmentationEnabled, !edgeAdjustActive, !autoAlignmentPaused,
              state == .idle || state == .aligning || state == .armed else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard orientationRefusal(for: tick.frame) == nil,
              let current = session.latestDepthFrame, viewSize == tick.viewSize,
              current.viewMapping == tick.frame.viewMapping,
              current.viewportRevision == tick.frame.viewportRevision else {
            clearLiveAutoLock(); autoAlignmentMessage = "Finding stem…"; return
        }
        let decision = LiveStemResultPolicy.evaluate(age: now - tick.started,
            travelMeters: Double(simd_distance(current.cameraPoseWorld.columns.3, tick.frame.cameraPoseWorld.columns.3)),
            facingDot: Double(simd_dot(current.cameraPoseWorld.columns.2, tick.frame.cameraPoseWorld.columns.2)),
            upDot: Double(simd_dot(current.cameraPoseWorld.columns.1, tick.frame.cameraPoseWorld.columns.1)))
        validateLiveMask(for: current, at: now)
        switch outcome {
        case .success(let tracked):
            let observation = tracked.observation
            lastSuccessfulInferenceId = tick.id
            lastInferenceHadMask = observation?.mask != nil
            latestAIRecordSource = rawCaptureEnabled && rawCapturePreserveAIInputs ? tracked.source : nil
            segmenterAvailability = .ready
            #if DEBUG
            if now - liveAutoLastDiagnostic >= 1 {
                liveAutoLastDiagnostic = now
                print("ForestiX Auto: \(Int((now - tick.started) * 1000))ms mask=\(observation?.mask != nil) guide=\(observation?.guideExtent != nil) display=\(decision.displayMask)")
            }
            #endif
            if decision.displayMask {
                liveMaskPreview.update(observation, at: tick.started, receivedAt: now)
                if observation?.mask != nil,
                   liveMaskPreview.guideSourceTime == tick.started || liveMaskFrame == nil {
                    liveMaskFrame = tick.frame; liveMaskInferenceId = tick.id; liveAIRecordSource = latestAIRecordSource
                }
            }
            liveStemMask = liveMaskPreview.expire(at: now)
            if liveStemGuideExtent != liveMaskPreview.guideExtent {
                liveStemGuideExtent = liveMaskPreview.guideExtent
            }
            if liveStemMask == nil { liveMaskFrame = nil; liveMaskInferenceId = nil; liveAIRecordSource = nil }
            if let candidate = liveMaskPreview.bracketForDepth(at: now) {
                edgeBracketLeftFraction = candidate.leftFraction
                edgeBracketRightFraction = candidate.rightFraction
                if liveMaskPreview.guideSourceTime == tick.started {
                    boundaryInferenceId = tick.id; boundaryAIRecordSource = latestAIRecordSource
                }
            }
            autoAlignmentMessage = liveMaskPreview.guidance(
                measurementReady: liveAutoHasBracket && previewFit != nil && previewTier != .red)
        case .failure(let error):
            // A transient inference failure does not erase a still-registered
            // bracket. Neither clock is refreshed by this miss.
            liveMaskPreview.update(nil, at: now)
            expireLiveMask(at: now)
            autoAlignmentMessage = AutoSafetyPolicy.liveRetryMessage
            #if DEBUG
            print("ForestiX Auto inference error: \(error.localizedDescription)")
            #endif
        }
    }
    #else
    private func startSegmentationFeed() {
        segmenterAvailability = .unsupportedPlatform
        autoAlignmentMessage = "AI alignment requires the mobile inference runtime."
    }
    #endif

    private func pauseSegmentationFeed() {
        liveAutoGeneration &+= 1
        #if canImport(OnnxRuntimeBindings)
        segmentationTask?.cancel(); segmentationTask = nil
        #endif
        autoAlignmentBusy = false
    }

    public func stopSegmentationFeed() {
        segmentationEnabled = false
        pauseSegmentationFeed(); clearLiveAutoLock()
        autoAlignmentMessage = nil
    }

    #if canImport(OnnxRuntimeBindings)
    /// A deep copy of one camera frame, so nothing of ARKit's outlives the
    /// call that vended it. Returns nil rather than risking a partial copy.
    private nonisolated static func copyPixelBuffer(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(src)
        let h = CVPixelBufferGetHeight(src)
        let fmt = CVPixelBufferGetPixelFormatType(src)
        var out: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, fmt,
                                  attrs as CFDictionary, &out) == kCVReturnSuccess,
              let dst = out else { return nil }
        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        defer {
            CVPixelBufferUnlockBaseAddress(dst, [])
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
        }
        let planes = max(1, CVPixelBufferGetPlaneCount(src))
        if CVPixelBufferGetPlaneCount(src) == 0 {
            guard let s = CVPixelBufferGetBaseAddress(src),
                  let d = CVPixelBufferGetBaseAddress(dst) else { return nil }
            memcpy(d, s, CVPixelBufferGetDataSize(src))
            return dst
        }
        for i in 0..<planes {
            guard let s = CVPixelBufferGetBaseAddressOfPlane(src, i),
                  let d = CVPixelBufferGetBaseAddressOfPlane(dst, i) else { return nil }
            let rows = CVPixelBufferGetHeightOfPlane(src, i)
            let sBpr = CVPixelBufferGetBytesPerRowOfPlane(src, i)
            let dBpr = CVPixelBufferGetBytesPerRowOfPlane(dst, i)
            let bpr = min(sBpr, dBpr)
            for r in 0..<rows {
                memcpy(d.advanced(by: r * dBpr), s.advanced(by: r * sBpr), bpr)
            }
        }
        return dst
    }

    #endif

    // No session-wide axis vote: each preview follows the display transform.

    /// Bracket state latched at the moment the capture "+" started the
    /// burst, so dragging a handle (or leaving ADJUST) mid-burst can't
    /// change what the in-flight capture measures.
    /// Whether the two handles about to be latched were placed by the model
    /// rather than by the cruiser. Segmentation only writes them while ADJUST
    /// is off, so the two can never both be true of one capture.
    var segmentationDroveTheBracket: Bool {
        segmentationEnabled && !edgeAdjustActive
    }

    private var burstUsedBracket = false
    /// Latched with the bracket: was it the model that placed it?
    private var burstUsedSegmentation = false
    private var burstBracketLeft: Double = 0
    private var burstBracketRight: Double = 0
    /// Walk axis for the CURRENT burst only, derived from the mapped
    /// screen direction at the moment "+" was tapped. Rotated frames are
    /// excluded so a burst measures the axis it was started on.
    private var burstBracketAxis: GuideAxis?
    private var burstViewSize: CGSize = .zero
    private var burstScreenLeft: Double = 0
    private var burstScreenRight: Double = 0
    /// Newest depth frame, kept so the tap handler can map the bracket at
    /// the instant of capture.
    private var latestFrameForBracket: ARDepthFrame?

    /// The window's interface orientation. `displayTransform` needs it, and
    /// a hard-coded `.portrait` would transpose the mapping on a landscape
    /// device.
    #if canImport(UIKit) && os(iOS)
    private static func currentInterfaceOrientation() -> UIInterfaceOrientation {
        UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.interfaceOrientation }
            .first ?? .portrait
    }
    #endif

    /// True while the live bracket has a usable view→depth mapping. False
    /// puts a plain-language reason on the status line instead of silently
    /// showing nothing.
    @Published public private(set) var bracketMappingReady: Bool = true

    /// Set by the scan screen from AppSettings. Only effect: the bracket's
    /// failure line carries the mapped geometry so a field report can name
    /// the numbers instead of describing a blank screen.
    public var developerMode: Bool = false

    /// The AR view's size in points, published by the scan screen. The
    /// bracket handles are fractions of THIS, and mapping them into depth
    /// pixels needs the size they are fractions of.
    ///
    /// Setting it also tells the session, because THIS is the size that must
    /// build the view→depth affine — the same one the handles are fractions
    /// of. Pushing it from `ARCameraView.updateUIView` instead looked
    /// equivalent and was not: the ARView is created at `.zero` and laid out
    /// afterwards, so the mapping could stay unbuilt and ADJUST would show
    /// no diameter at all while Auto (which needs no mapping) carried on
    /// working. A SwiftUI GeometryReader always has a real size.
    public var viewSize: CGSize = .zero {
        didSet {
            guard viewSize != oldValue,
                  viewSize.width > 1, viewSize.height > 1 else { return }
            #if canImport(UIKit) && os(iOS)
            session.reportViewport(size: viewSize,
                                   orientation: Self.currentInterfaceOrientation())
            #endif
        }
    }

    // MARK: - Dependencies

    public let session: ARKitSessionManager
    public let calibration: ProjectCalibration
    public let isLiDARSupported: Bool
    public let rawPointsWriter: (@Sendable ([SIMD2<Double>]) -> String?)?

    /// Phase 19 — which DBH algorithm the live preview + burst should
    /// run. Mutated from the screen on every appear / settings change
    /// so a cruiser flipping methods in Settings sees the new mode
    /// without leaving the scan screen. Defaults to `.chord` (the new
    /// silhouette / pixel-width method).
    @Published public var dbhMeasurementMethod: DBHMeasurementMethod = .chord

    // MARK: - Raw-capture recording (developer-mode research)

    /// When true (screen sets it from `developerMode && rawCaptureEnabled`),
    /// every completed depth burst — accepted, rejected, or ADJUST-bracket —
    /// serializes a raw-capture bundle. Off ⇒ zero recording cost.
    public var rawCaptureEnabled: Bool = false {
        didSet { if !rawCaptureEnabled { latestAIRecordSource = nil; liveAIRecordSource = nil; boundaryAIRecordSource = nil } }
    }
    public var rawCapturePreserveAIInputs: Bool = false {
        didSet { if !rawCapturePreserveAIInputs { latestAIRecordSource = nil; liveAIRecordSource = nil; boundaryAIRecordSource = nil } }
    }
    /// Context tags (mode / project / plot / tree / units) written into the
    /// manifest. Set by the scan screen on appear.
    public var rawCaptureContext: RawCaptureContext = .quick
    /// Latest GPS fix, supplied by the screen (which owns the location read).
    public var rawCaptureGPS: RawCaptureGPS?
    /// Bundle id of the most recently recorded burst — the screen patches
    /// its truth value + operator-accepted flag at Accept.
    ///
    /// MINTED SYNCHRONOUSLY at the end of the burst, BEFORE the detached
    /// writer runs. A fast Accept used to find this nil and silently drop the
    /// tape-measured truth; now the id always exists and the truth is either
    /// patched into the manifest or parked in a sidecar the writer folds in.
    @Published public private(set) var lastRecordedBundleID: String?
    /// Outcome of the most recent capture attempt — the screen renders this
    /// verbatim so a failed write can never look like a saved one.
    @Published public private(set) var lastCaptureOutcome: RawCaptureOutcome?
    /// The single committed depth frame retained for raw serialization.
    /// Only populated while recording is armed.
    private var recordFrames: [ARDepthFrame] = []
    /// Reference camera JPEG grabbed at burst start (developer mode only).
    private var recordReferenceJPEG: Data?
    private var recordReferenceImageMetadata: RawCapturedImage?

    // MARK: - Burst state

    /// Single frame by default; only developer mode can request a five-frame window.
    public var captureMode: DBHCaptureMode = .single
    @Published public private(set) var captureSampleTotal: Int = 1
    @Published public private(set) var captureSampleIndex: Int = 0
    private var subSamples: [DBHResult] = []
    /// Monotonic id for the current capture — lets the stall watchdog
    /// no-op when its capture has already finished or a new one started.
    private var captureGeneration: Int = 0
    private var burstBuffer: [ARDepthFrame] = []
    private var burstTap: SIMD2<Double> = .zero
    private var depthCancellable: AnyCancellable?

    /// Last time `previewFit` was recomputed (ProcessInfo uptime).
    /// Used to throttle the relatively expensive strip-extract +
    /// back-projection work to ~10 Hz so the scan HUD doesn't churn
    /// SwiftUI every ARKit frame.
    private var lastPreviewUpdate: TimeInterval = 0
    /// Minimum interval between preview recomputations. 100 ms is well
    /// below human reaction time for reading the number, and it cut
    /// the scan-screen lag dramatically on device.
    private let previewMinIntervalSec: TimeInterval = 0.1
    /// EMA smoothing for the published `previewDbhCm`. The geometric
    /// circumradius preview (Phase 14.2) is already stable, but a light
    /// EMA over consecutive valid readings absorbs any residual chord
    /// jitter so the HUD digit doesn't flicker. α = 0.3 at the 10 Hz
    /// preview rate gives ≈ 0.5 s effective smoothing window. Reset
    /// whenever the fit drops out so a re-acquisition starts fresh
    /// instead of dragging in the previous trunk's value.
    private var smoothedPreviewDbhCm: Double?
    private let previewEMAAlpha: Double = 0.3
    /// Last few raw preview diameters (cm) — used by the stability
    /// gate. The published value stays hidden until consecutive frames
    /// agree to within the stability thresholds, so the cruiser never
    /// reads a number while the fit is still settling.
    private var recentRawDiameters: [Double] = []
    private let recentRawDiameterCapacity: Int = 5
    /// Phase 16.2 hysteresis, retuned in Phase 18.2. The earlier
    /// 10 %/3-frame gate left the cruiser staring at "Stabilizing…"
    /// far longer than a single-shot segmentation pipeline (e.g.
    /// Single-Shot SAM), which publishes on one fit. Loosened to 12 %/2-frames — still
    /// rejects obvious chatter but unlocks the published value almost
    /// as soon as the cruiser steadies the phone.
    ///   • Enter stable when CoV ≤ 0.12 over 2+ frames
    ///   • Stay stable until CoV exceeds 0.20 (deadband ⇒ no flicker)
    ///   • Tolerate 1–2 transient red frames without resetting; only
    ///     `redResetCount` consecutive reds wipes the history.
    private var isStable: Bool = false
    private let stabilityEnterCoV: Double = 0.12
    private let stabilityExitCoV: Double = 0.20
    private var consecutiveRedFrames: Int = 0
    private let redResetCount: Int = 3

    /// Phase 18.1 — fit-geometry smoothing. The published diameter has
    /// always been EMA-smoothed (see `smoothedPreviewDbhCm`), but the
    /// stem-axis XZ centre that drives the on-screen distance readout
    /// and the 3D cylinder overlay was being read raw from each frame's
    /// fit. Without smoothing it jittered ± a few cm per tick even when
    /// the diameter had stabilised, and the cruiser saw the distance
    /// number flicker. EMA over the centre XZ gives a stable trunk
    /// position for both the distance HUD and the cylinder transform.
    /// α matches `previewEMAAlpha` so the two values move together.
    private var smoothedCenterWorldXZ: SIMD2<Double>?
    /// Last frame's effective tap-depth (metres) — fed back into
    /// `DBHEstimator.previewFit` as the next call's `tapDepthHint`.
    /// Anchoring the depth window stops it sliding under hand tremor,
    /// which is the upstream cause of frame-to-frame DBH variance.
    /// Reset to nil whenever the preview drops out so a re-acquisition
    /// or a new tree starts with the raw 5×5 median.
    private var lastTapDepthHint: Double?

    // MARK: - Construction

    /// Shared-session client token — one per view-model instance so a
    /// mid-transition overlap (DBH cover dismissing while the Height
    /// cover attaches) can never pause the session under the new screen.
    private let arClientID = UUID()

    public init(
        calibration: ProjectCalibration,
        session: ARKitSessionManager? = nil,
        rawPointsWriter: (@Sendable ([SIMD2<Double>]) -> String?)? = nil,
        method: DBHMeasurementMethod = .chord,
        snapshotCaptureService: DBHSnapshotCaptureService? = nil
    ) {
        // Default to the APP-SHARED session (field round 8): one ARKit
        // world frame across all measure screens, so the sampling-plot
        // anchor placed elsewhere renders here too.
        let actualSession = session ?? .shared
        self.session = actualSession
        self.snapshotCaptureService = snapshotCaptureService ?? .live(session: actualSession)
        self.calibration = calibration
        self.rawPointsWriter = rawPointsWriter
        self.dbhMeasurementMethod = method
        self.isLiDARSupported = ARKitSessionManager.supportsLiDAR
        if !isLiDARSupported {
            unsupportedBanner = "LiDAR not supported on this device. " +
                                "Use Manual Entry to record the diameter."
        }
    }

    // MARK: - Lifecycle

    public func onAppear(ownsSession: Bool = true) {
        if segmentationEnabled { startSegmentationFeed() }
        // Always start the AR session — even on non-LiDAR devices we want
        // the camera feed to render so the cruiser can see what they're
        // pointing at while entering DBH manually. Attaching is internally
        // guarded against unsupported configurations, so it's safe to
        // call on any device. The DBH configuration keeps the depth
        // stream + VIO features + scene reconstruction on; applied with
        // no reset options, so world anchors survive screen entry.
        if ownsSession { session.attach(client: arClientID, configuration: .dbhScan) }
        subscribeToDepth()

        // A fresh appearance gets a fresh acquisition clock, so the hint
        // reflects THIS tree rather than however the last one ended. The
        // refusal goes with it — it described a tap on the previous screen.
        captureRefusalReason = nil
        acquisitionStalled = false
        lastFitTime = ProcessInfo.processInfo.systemUptime
        startStallTicker()

        let resettable = state == .idle || state == .accepted
            || state == .rejected || state == .manualEntry
        guard resettable else { return }

        // Depth point-cloud burst — the only capture path. Falls back to
        // manual entry on a device without a depth sensor.
        state = isLiDARSupported ? .aligning : .manualEntry
    }

    public func onDisappear(ownsSession: Bool = true) {
        snapshotCaptureTask?.cancel(); snapshotCaptureTask = nil
        pauseSegmentationFeed()
        clearLiveAutoLock()
        depthCancellable?.cancel()
        depthCancellable = nil
        stallTicker?.invalidate()
        stallTicker = nil
        // Abort any in-flight capture so a watchdog that fires while the
        // screen is backgrounded (scenePhase .inactive keeps the run loop
        // alive) can't commit a phantom partial result. Bumping the
        // generation invalidates the pending watchdog Tasks; we roll state
        // back to the aiming stage WITHOUT touching `result`.
        if state == .capturing {
            snapshotInferencePending = false
            captureGeneration &+= 1
            burstBuffer.removeAll(keepingCapacity: true)
            subSamples.removeAll(keepingCapacity: true)
            recordFrames.removeAll(keepingCapacity: true)
            recordReferenceJPEG = nil; recordReferenceImageMetadata = nil
            captureSampleIndex = 0
            state = .aligning
        }
        if ownsSession { session.detach(client: arClientID) }
    }

    private func subscribeToDepth() {
        depthCancellable = session.$latestDepthFrame
            .sink { [weak self] frame in
                guard let self else { return }
                if let frame { self.handleDepthFrame(frame) }
                else if let refusal = self.orientationRefusal(for: nil) {
                    self.invalidateOrientationPreview(refusal)
                }
            }
    }

    private func handleDepthFrame(_ frame: ARDepthFrame) {
        if let refusal = orientationRefusal(for: frame) {
            if state == .capturing {
                retake()
                captureRefusalReason = refusal
            }
            invalidateOrientationPreview(refusal)
            return
        }
        if state == .capturing {
            guard !snapshotInferencePending else { return }
            // Never count the same frame twice or mix viewport geometries.
            guard captureSampleTotal > 1, let first = burstBuffer.first,
                  let last = burstBuffer.last,
                  frame.timestamp > last.timestamp,
                  frame.width == first.width, frame.height == first.height,
                  frame.viewMapping == first.viewMapping,
                  frame.viewportRevision == first.viewportRevision,
                  DBHEstimator.screenHorizontalGuideAxis(frame: frame, tapPixel: burstTap) == burstBracketAxis
            else { return }
            burstBuffer.append(frame)
            captureSampleIndex = burstBuffer.count
            if burstBuffer.count == captureSampleTotal { finishSubSample() }
            return
        }
        // Kept so the capture tap can map the bracket against the frame the
        // cruiser was actually looking at.
        latestFrameForBracket = frame
        if segmentationEnabled, !edgeAdjustActive, state != .capturing {
            let now = ProcessInfo.processInfo.systemUptime
            validateLiveMask(for: frame, at: now)
            if let bracket = liveMaskPreview.bracketForDepth(at: now) {
                edgeBracketLeftFraction = bracket.leftFraction
                edgeBracketRightFraction = bracket.rightFraction
            } else {
                if state == .armed { state = .aligning }
                previewFit = nil; previewDbhCm = nil; previewTier = nil
                crosshairIsStable = false; isStable = false
                distanceToStemCenterM = nil; guideRowWorldY = nil
                resetBracketSettling()
                previewStatusText = liveMaskPreview.guidance(measurementReady: false)
                return
            }
        }
        // REQ-DBH-003 crosshair transitions green when the centre pixel
        // carries depth the estimator can work from. The window is
        // `armDepthRangeM` — see the note there for why the spec's literal
        // "< 3 m" is no longer the estimator's answer and stopped being it
        // three rounds ago.
        let cx = frame.width / 2
        let cy = frame.height / 2
        let d = frame.depth(atX: cx, y: cy)
        let c = frame.confidence(atX: cx, y: cy)
        let centrePixelUsable = Self.armDepthRangeM.contains(d) && c >= 1
        // ...OR the estimator's own verdict, which is the one the capture
        // actually runs on. This gate samples ONE pixel; `chordPreviewFit`
        // samples a 5×5 median, so a hole at dead centre held the crosshair
        // red and the "+" inert while a diameter was already on the badge.
        //
        // It cannot arm the app anywhere the estimator would not: `previewFit`
        // is nil outside the estimator's own window, so this only ever
        // recovers a frame the estimator has already measured. Auto only —
        // ADJUST does not arm from the crosshair (its tap accepts `.aligning`)
        // and its ring keeps meaning what it has always meant.
        //
        // Reading the estimator's median directly would be better still, but
        // `DBHEstimator.medianDepth` is internal to the Sensors module and
        // widening it is a change to the estimator file.
        let liveFitUsable = !(edgeAdjustActive || segmentationDroveTheBracket)
            && (previewFit.map { $0.tier != .red } ?? false)
        let stable = centrePixelUsable || liveFitUsable
        // ONLY ON CHANGE. `@Published` fires `objectWillChange` on every
        // assignment, equal value or not, and this one runs on every depth
        // frame — so writing it unconditionally re-evaluated the whole scan
        // screen (AR view included) at the depth frame rate whether or not
        // anything the cruiser can see had moved. Field report 9.
        if crosshairIsStable != stable { crosshairIsStable = stable }
        if state == .aligning, stable { state = .armed }
        if state == .armed, !stable    { state = .aligning }

        // Live preview — expensive work gated by a throttle so it runs
        // at ~10 Hz instead of ARKit's 60 Hz. State-change side effects
        // (e.g. clearing the cylinder marker when capture begins) still
        // happen immediately so we don't flash stale numbers.
        let previewable: Bool
        switch state {
        case .aligning, .armed, .rejected: previewable = true
        case .capturing, .fitted, .accepted, .manualEntry, .idle:
            previewable = false
        }

        if !previewable {
            // Immediate clear — don't wait for the throttle so the
            // cylinder overlay doesn't linger over a committed result.
            if previewFit != nil {
                previewFit = nil
                previewDbhCm = nil
                distanceToStemCenterM = nil
            }
            smoothedPreviewDbhCm = nil
            smoothedCenterWorldXZ = nil
            lastTapDepthHint = nil
            recentRawDiameters.removeAll()
            if previewTier != nil { previewTier = nil }
            if previewStatusText != nil { previewStatusText = nil }
            if previewStatusIsDiagnostic { previewStatusIsDiagnostic = false }
            isStable = false
            consecutiveRedFrames = 0
            // A held bracket value belongs to the aiming session that produced
            // it. Carrying it across a capture or a committed result would put
            // the previous tree's diameter under the next tree's handles.
            resetBracketSettling()
            // Not aiming ⇒ no acquisition to stall. Re-seed the clock so
            // the hint waits out a full interval when aiming resumes.
            if acquisitionStalled { acquisitionStalled = false }
            lastFitTime = ProcessInfo.processInfo.systemUptime
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastPreviewUpdate >= previewMinIntervalSec else { return }
        lastPreviewUpdate = now

        // Derive the on-screen horizontal direction from this frame's affine,
        // never from the trunk/background depth distribution.
        guard let screenAxis = DBHEstimator.screenHorizontalGuideAxis(
            frame: frame, tapPixel: SIMD2(Double(cx), Double(cy))) else {
            bracketMappingReady = false
            previewFit = nil
            previewDbhCm = nil
            resetBracketSettling()
            previewStatusIsDiagnostic = false
            previewStatusText = "Waiting for camera alignment."
            return
        }
        bracketMappingReady = true

        // ADJUST (edge-bracket) mode bypasses BOTH the automatic
        // edge-finding and the stability/EMA machinery: the live value
        // and the chord bar must track the user's handles exactly, so
        // the raw bracket fit is published on every preview tick. The walk
        // axis comes from each frame's display transform.
        // SEGMENTATION TAKES THE BRACKET BRANCH TOO. The capture routes a
        // model-placed reading through `bracketChordEstimate`, so the number
        // on screen has to come from the same fit — otherwise the cruiser
        // reads the auto depth-walk's diameter, taps "+", and a different one
        // is stored, with nothing saying so.
        if edgeAdjustActive || segmentationDroveTheBracket {
            // UI handles stay in view space. Estimation, diagnostics and
            // recording use the same transformed depth-space interval.
            guard let geometry = DBHEstimator.bracketDepthGeometry(
                frame: frame, leftFraction: edgeBracketLeftFraction,
                rightFraction: edgeBracketRightFraction, viewSize: viewSize) else {
                bracketMappingReady = false
                previewFit = nil
                previewDbhCm = nil
                resetBracketSettling()
                previewStatusIsDiagnostic = false
                previewStatusText = "Waiting for camera alignment."
                return
            }
            let bracketAxis = geometry.axis
            let fit = DBHEstimator.bracketChordFit(
                frame: frame,
                guideAxis: bracketAxis,
                leftFraction: geometry.left,
                rightFraction: geometry.right)
            // Both preview and capture use screen geometry.
            bracketMappingReady = true
            smoothedPreviewDbhCm = nil
            smoothedCenterWorldXZ = nil
            lastTapDepthHint = nil
            recentRawDiameters.removeAll()
            isStable = false
            consecutiveRedFrames = 0
            // `previewFit` IS THE FIT, always and unconditionally — the
            // settling logic below decides what NUMBER to show and nothing
            // else. The capture gate, the chord bar and the cylinder overlay
            // all read this, and gating the capture on a live display tick
            // would refuse a burst whose stored median is demonstrably
            // unaffected (rho = −0.11). See `bracketDepthUnsettled`.
            previewFit = fit
            previewTier = fit?.tier
            if segmentationDroveTheBracket {
                autoAlignmentMessage = liveMaskPreview.guidance(measurementReady: fit != nil && fit?.tier != .red)
            }
            previewDbhCm = settledBracketDiameterCm(
                frame: frame, axis: bracketAxis,
                leftFraction: geometry.left, rightFraction: geometry.right,
                fit: fit, now: now)
            // BEFORE the status line, not after: the stall flag decides
            // which of the two sentences the screen is allowed to show, so
            // it has to describe THIS tick when the line is written.
            updateAcquisitionStall(hasFit: fit != nil, now: now)
            // EVERY nil ends with a sentence on screen. Nothing on the
            // bracket path may fail silently again: three builds went out
            // with a blank strip because the only failure this line spoke
            // about was the one the code happened to be looking at.
            //
            // Two kinds of line come out of here and the screen treats them
            // differently: ADVICE (suppresses the stall hint, because two
            // remedies for one failure is worse than one) and the developer
            // DIAGNOSTIC (never suppresses anything — see
            // `previewStatusIsDiagnostic`).
            let line: String?
            let isDiagnostic: Bool
            if fit != nil {
                // A fit that measured, but not across bark: the diameter has
                // been withheld (`previewDbhCm` is nil above) because the
                // bracket has been spanning two surfaces for longer than the
                // grace, so the strip must say what happened. While the run is
                // shorter than the grace the held value is on screen and this
                // stays silent — a sentence for every one-tick excursion would
                // flicker exactly as badly as the number used to.
                line = previewDbhCm == nil ? Self.bracketTwoSurfacesText : nil
                isDiagnostic = false
            } else if developerMode {
                // The bench numbers stay on the strip even once the stall is
                // up — a long run of nil fits is exactly the failure the
                // axis/fractions/grid are being read for, so dropping them at
                // the 2 s mark would blank the diagnostic precisely when it
                // is wanted. It no longer costs the cruiser the hint: this
                // line is flagged as a diagnostic, and the banner shows the
                // stall sentence over the top of it. Developer mode is worn
                // in the stand here (tape-truth entry, research rows, typed
                // truth are all gated on it), so "bench only" was never a
                // safe assumption to hide field guidance behind.
                let ax: String
                switch bracketAxis {
                case .row(let y): ax = "row \(y)"
                case .col(let x): ax = "col \(x)"
                }
                line = String(
                    format: "no fit · %@ · %.3f–%.3f · grid %dx%d",
                    ax, geometry.left, geometry.right,
                    frame.width, frame.height)
                isDiagnostic = true
            } else if acquisitionStalled {
                // FIELD REPORT 15 — hand the line to the banner once the
                // stall is up.
                //
                // ADJUST is the default path, and this branch used to write
                // a sentence on EVERY nil fit, which the screen reads as
                // "a specific reason is already showing" and suppresses the
                // stall hint for. The hint was therefore unreachable in the
                // mode the cruiser actually works in, and iOS printed
                // different advice from Android for the identical state.
                //
                // After `acquisitionStallSec` of nothing resolving, the
                // bracket advice below has demonstrably not worked; the
                // remedy the cruiser found (a gentle sway, or a different
                // standing distance) is the one worth printing. nil here is
                // not silence — it is what lets
                // `DBHScanScreen.acquisitionStallHint` take the banner, the
                // same sentence Android shows in its adjust branch.
                line = nil
                isDiagnostic = false
            } else {
                // NOT "widen it". A wider bracket raises the computed
                // diameter, which pushes it further past the estimator's
                // plausibility ceiling — the advice guaranteed the failure it
                // was trying to clear.
                line = "Can't read depth across the bracket — narrow it onto the trunk, or step closer."
                isDiagnostic = false
            }
            // ON CHANGE ONLY, like `crosshairIsStable` above: this runs at the
            // preview rate and an equal-value assignment to a `@Published`
            // still re-evaluates the whole scan screen.
            if previewStatusText != line { previewStatusText = line }
            if previewStatusIsDiagnostic != isDiagnostic {
                previewStatusIsDiagnostic = isDiagnostic
            }
            let pose = frame.cameraPoseWorld
            guideRowWorldY = pose.columns.3.y
            if let stem = fit?.centerWorldXZ {
                let camXZ = SIMD2<Double>(Double(pose.columns.3.x),
                                          Double(pose.columns.3.z))
                let d = stem - camXZ
                distanceToStemCenterM = Float((d.x * d.x + d.y * d.y).squareRoot())
            } else {
                distanceToStemCenterM = nil
            }
            // (The stall was updated above, before the status line that
            // depends on it.)
            return
        }

        // Phase 19 — dispatch on the user's chosen DBH method. The chord
        // method is stateless frame-to-frame (no depth-window anchoring
        // needed: median over ± 10 rows already absorbs intra-frame
        // variation). The legacy partial-arc path keeps its tap-depth hint.
        let fit: DBHEstimator.PreviewFit?
        let axis = screenAxis
        switch dbhMeasurementMethod {
        case .chord:
            fit = DBHEstimator.chordPreviewFit(
                frame: frame,
                tapPixel: SIMD2(Double(cx), Double(cy)),
                guideAxis: axis,
                discontinuityThresholdM: calibration.depthDiscontinuityM)
            lastTapDepthHint = nil
        case .partialArcCircleFit:
            fit = DBHEstimator.previewFit(
                frame: frame,
                tapPixel: SIMD2(Double(cx), Double(cy)),
                guideAxis: axis,
                discontinuityThresholdM: calibration.depthDiscontinuityM,
                tapDepthHint: lastTapDepthHint)
            // Phase 18.1: feed the just-used effective tap depth back
            // as the next frame's hint.
            lastTapDepthHint = fit?.effectiveTapDepth
        }

        // Stability + tier gate (Phase 16.2). Hysteresis on the CoV
        // window so a borderline frame doesn't flip the gate, and a
        // single red frame no longer clears the history — only
        // `redResetCount` consecutive reds force a reset.
        // Phase 18.5 — separate "publish" from "stable smoothing".
        //
        // Pre-18.4 the stability gate served two jobs at once: gate
        // auto-capture, and gate the on-screen number. Auto-capture is
        // gone (cruiser taps to capture), so the only remaining job is
        // smoothing the displayed digit so it doesn't jitter. The
        // displayed value is now always the latest non-red fit — raw
        // when the gate hasn't latched, EMA-smoothed once it has —
        // instead of being hidden until stability is reached.
        let publishable: Bool   // any non-red fit available
        let smoothingActive: Bool   // EMA smoothing engaged
        if let f = fit, f.tier != .red {
            consecutiveRedFrames = 0
            recentRawDiameters.append(f.diameterCm)
            if recentRawDiameters.count > recentRawDiameterCapacity {
                recentRawDiameters.removeFirst()
            }
            if recentRawDiameters.count >= 2 {
                let mean = recentRawDiameters.reduce(0, +)
                          / Double(recentRawDiameters.count)
                let lo = recentRawDiameters.min() ?? mean
                let hi = recentRawDiameters.max() ?? mean
                let cov = mean > 0 ? (hi - lo) / mean : 1
                let threshold = isStable ? stabilityExitCoV : stabilityEnterCoV
                isStable = cov <= threshold
            } else {
                isStable = false
            }
            publishable = true
            smoothingActive = isStable
            if smoothingActive {
                if let prev = smoothedPreviewDbhCm {
                    smoothedPreviewDbhCm = previewEMAAlpha * f.diameterCm
                                         + (1 - previewEMAAlpha) * prev
                } else {
                    smoothedPreviewDbhCm = f.diameterCm
                }
                // Phase 18.1: same EMA over the fit centre's XZ so the
                // distance readout and cylinder overlay don't flicker
                // even when the diameter digit has stabilised.
                if let prev = smoothedCenterWorldXZ {
                    smoothedCenterWorldXZ = SIMD2(
                        previewEMAAlpha * f.centerWorldXZ.x + (1 - previewEMAAlpha) * prev.x,
                        previewEMAAlpha * f.centerWorldXZ.y + (1 - previewEMAAlpha) * prev.y)
                } else {
                    smoothedCenterWorldXZ = f.centerWorldXZ
                }
            } else {
                // No smoothing yet — track the raw fit so the published
                // value moves with the cruiser's aim instead of being
                // pinned to a stale smoothed value from a different
                // trunk.
                smoothedPreviewDbhCm = f.diameterCm
                smoothedCenterWorldXZ = f.centerWorldXZ
            }
        } else {
            // Tolerate transient reds — keep the history and the
            // smoothed value alive so a one-off bad frame doesn't
            // restart the whole stabilisation.
            consecutiveRedFrames += 1
            if consecutiveRedFrames >= redResetCount {
                recentRawDiameters.removeAll()
                smoothedPreviewDbhCm = nil
                smoothedCenterWorldXZ = nil
                isStable = false
            }
            publishable = false
            smoothingActive = false
        }

        // Phase 18.1: publish a fit whose centre is the smoothed XZ so
        // any consumer that reads `previewFit.centerWorldXZ` (e.g. the
        // 3D cylinder overlay in DBHScanScreen) gets the same stable
        // trunk position the distance HUD is reading. Diameter on the
        // published fit also tracks the EMA-smoothed scalar so HUD
        // pieces that haven't been re-pointed at `previewDbhCm` stay
        // consistent. When smoothing isn't yet engaged we publish the
        // raw fit so the cruiser still sees the cylinder while aiming.
        if let f = fit, smoothingActive,
           let stem = smoothedCenterWorldXZ,
           let dia = smoothedPreviewDbhCm {
            previewFit = DBHEstimator.PreviewFit(
                diameterCm: dia,
                centerWorldXZ: stem,
                radiusM: dia / 200.0,    // cm → m, ÷ 2
                stripLeftFraction: f.stripLeftFraction,
                stripRightFraction: f.stripRightFraction,
                tier: f.tier,
                inlierCount: f.inlierCount,
                arcDeg: f.arcDeg,
                rmseMm: f.rmseMm,
                rejectionReason: f.rejectionReason,
                effectiveTapDepth: f.effectiveTapDepth)
        } else {
            previewFit = fit
        }

        previewDbhCm = publishable ? smoothedPreviewDbhCm : nil
        previewTier = publishable ? fit?.tier : nil
        // The status banner is now reserved for hard rejections only.
        // Cruiser sees the live digit in the badge whenever a fit
        // exists, so "Stabilizing…" is no longer useful — the digit
        // itself shows whether things are settling.
        // A rejection reason is ADVICE, so it keeps suppressing the stall
        // hint; only the bracket path above ever writes a diagnostic.
        let autoLine = publishable ? nil : fit?.rejectionReason
        if previewStatusText != autoLine { previewStatusText = autoLine }
        if previewStatusIsDiagnostic { previewStatusIsDiagnostic = false }

        // Phase 18.4 — auto-capture removed. Field testing showed the
        // hands-free trigger fired before the cruiser was committed to
        // the trunk they were aiming at, locking in stray fits during
        // panning. We now require an explicit screen tap (handled in
        // `tap(at:)`) so the burst only starts when the cruiser is
        // actually ready to record.

        // Distance readout — camera position XZ vs stem axis XZ.
        // Uses the frame's own camera pose to stay consistent with the
        // fit's reference frame. Phase 18.1: prefer the EMA-smoothed
        // centre once the fit is publishable, so the distance number
        // and the cylinder overlay don't jitter against the stable
        // diameter digit. Before stability is reached we still surface
        // the raw centre so the cruiser can see *something* while
        // aiming — the stability gate already hides any number that
        // would mislead.
        let pose = frame.cameraPoseWorld
        guideRowWorldY = pose.columns.3.y
        let stemXZ = smoothedCenterWorldXZ ?? fit?.centerWorldXZ
        if let stem = stemXZ {
            let camXZ = SIMD2<Double>(Double(pose.columns.3.x),
                                       Double(pose.columns.3.z))
            let d = stem - camXZ
            distanceToStemCenterM = Float((d.x * d.x + d.y * d.y).squareRoot())
        } else {
            distanceToStemCenterM = nil
        }

        updateAcquisitionStall(hasFit: fit != nil, now: now)
    }

    /// The diameter the ADJUST readout should show for this tick — see
    /// `bracketDepthUnsettled` for why the raw fit is not always it.
    ///
    /// Three outcomes, in order:
    ///   • no fit at all → nil, and the existing advice lines take over;
    ///   • the bracket's middle half is ONE surface → publish this tick's raw
    ///     diameter, immediately, and remember it. This is the ordinary case
    ///     and it keeps ADJUST's contract that the number tracks the handles
    ///     with no smoothing and no lag;
    ///   • the middle half straddles two surfaces → hold the last one-surface
    ///     diameter, up to `bracketUnsettledGraceSec`, then withhold it.
    ///
    /// The spread probe is READ-ONLY and the fit is untouched on every path —
    /// what is decided here is only which number reaches the screen.
    private func settledBracketDiameterCm(
        frame: ARDepthFrame,
        axis: GuideAxis,
        leftFraction: Double,
        rightFraction: Double,
        fit: DBHEstimator.PreviewFit?,
        now: TimeInterval
    ) -> Double? {
        guard let fit else {
            // No fit is already a fully-explained state on this path, and it
            // is not evidence about the bark either way — leave the held value
            // and its clock alone so a one-frame depth outage mid-drag does
            // not restart the grace.
            if bracketDepthUnsettled { bracketDepthUnsettled = false }
            return nil
        }
        let spread = DBHEstimator.bracketCoreDepthSpreadM(
            frame: frame,
            guideAxis: axis,
            leftFraction: leftFraction,
            rightFraction: rightFraction)
        // A fit exists but the probe declined to describe it (fewer than three
        // valid depths cannot happen here — the fit needs them too — so this
        // is the bounds refusal). Treat an unmeasurable spread as settled
        // rather than inventing a verdict about it.
        let settled = spread.map { $0 <= DBHEstimator.bracketCoreDepthSpreadLimitM } ?? true
        if settled {
            lastSettledBracketAt = now
            lastSettledBracketCm = fit.diameterCm
            if bracketDepthUnsettled { bracketDepthUnsettled = false }
            return fit.diameterCm
        }
        if !bracketDepthUnsettled { bracketDepthUnsettled = true }
        // Never held anything yet — the very first ticks of a session already
        // straddling two surfaces. There is nothing honest to show.
        guard let held = lastSettledBracketCm, let since = lastSettledBracketAt
        else { return nil }
        return now - since <= Self.bracketUnsettledGraceSec ? held : nil
    }

    /// Drop the held ADJUST value and its clock. Called wherever the aiming
    /// session ends, so a held diameter can never outlive the tree it was
    /// measured on.
    private func resetBracketSettling() {
        lastSettledBracketAt = nil
        lastSettledBracketCm = nil
        if bracketDepthUnsettled { bracketDepthUnsettled = false }
    }

    /// Field report 15 — say so when nothing is resolving.
    ///
    /// The stall is measured on the FIT, not on the depth frames: frames keep
    /// arriving while the cruiser stands at a range the sensor can't read the
    /// stem at, which is exactly the case that used to leave the screen
    /// showing the ordinary "align and hold steady" line forever. Published
    /// only on a change so it can't reintroduce per-tick invalidation.
    private func updateAcquisitionStall(hasFit: Bool, now: TimeInterval) {
        if hasFit {
            lastFitTime = now
            if acquisitionStalled { acquisitionStalled = false }
            return
        }
        if lastFitTime == 0 { lastFitTime = now }
        let stalled = now - lastFitTime >= acquisitionStallSec
        if acquisitionStalled != stalled { acquisitionStalled = stalled }
    }

    /// The same clock, driven by wall time instead of by depth delivery.
    ///
    /// `updateAcquisitionStall` is only ever reached from inside
    /// `handleDepthFrame`, and then only past the 100 ms preview throttle —
    /// so without this the hint measured "frames that produced no fit" and
    /// stayed silent through the cases where no frame arrives at all
    /// (interruption, thermal throttle, `frame.sceneDepth` nil so the
    /// manager publishes nothing). Those are states the cruiser is stuck in
    /// and cannot diagnose, which is the whole point of field report 15.
    ///
    /// It can only ever RAISE the flag: `lastFitTime` moves forward solely
    /// on a real fit, and that path clears the flag itself.
    private func startStallTicker() {
        stallTicker?.invalidate()
        // 0.25 s: four chances per stall interval, negligible next to the
        // depth path, and coarse enough that it can't become the reason the
        // screen re-renders.
        stallTicker = Timer.scheduledTimer(
            withTimeInterval: 0.25, repeats: true
        ) { [weak self] _ in
            Task { @MainActor in self?.tickAcquisitionStall() }
        }
    }

    private func tickAcquisitionStall() {
        // Only while the cruiser is aiming. Every other state clears the
        // flag and re-seeds the clock on its own, and a tick during a burst
        // would raise a "no depth lock" hint over a capture that is going
        // fine. Mirrors the `previewable` set in `handleDepthFrame`.
        //
        // The tap refusal is taken down from HERE, not from `handleDepthFrame`:
        // that method has four early returns (not previewable, the 100 ms
        // throttle, the ADJUST branch, no frame at all), so a clear written
        // inside it would be skipped in exactly the states the cruiser sits in
        // while reading the banner. This ticker runs on wall time and always
        // sees the current published state.
        switch state {
        case .aligning, .armed, .rejected:
            // No longer true the moment a tap would be honoured.
            if captureRefusalReason != nil, canCaptureNow { captureRefusalReason = nil }
        case .idle, .capturing, .fitted, .accepted, .manualEntry:
            // Left the aiming phase — the refusal describes a tap that no
            // longer applies to what is on screen.
            if captureRefusalReason != nil { captureRefusalReason = nil }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        updateAcquisitionStall(hasFit: false, now: now)

        // AND TAKE DOWN THE LINE THE LAST FRAME LEFT BEHIND.
        //
        // Raising the flag is not enough to put the hint on screen:
        // `previewStatusText` is written ONLY from `handleDepthFrame`, and
        // `DBHScanScreen.showsAcquisitionHint` yields to any advice line
        // already up. So when depth stops mid-struggle — session
        // interruption, thermal throttle, nil `sceneDepth` — the bracket's
        // "narrow it onto the trunk" (or the auto path's rejection reason)
        // stayed on the strip forever, still describing a frame that no
        // longer exists, and the banner never got the hint. That stuck state
        // is the whole reason this ticker exists, and the ticker could not
        // deliver in it: the hint only came through if the LAST frame before
        // the stop happened to produce a fit.
        //
        // The diagnostic goes with it. Bench numbers frozen from a frame that
        // stopped arriving read as live and are not — same rule as everywhere
        // else here: refuse rather than show something that isn't so.
        //
        // Only once depth has actually gone quiet. While frames keep coming,
        // `handleDepthFrame` owns this line and rewrites it at 10 Hz, and
        // clearing it from a 4 Hz timer would just blink the strip.
        guard acquisitionStalled, now - lastPreviewUpdate >= depthSilentSec
        else { return }
        if previewStatusText != nil { previewStatusText = nil }
        if previewStatusIsDiagnostic { previewStatusIsDiagnostic = false }
    }

    // MARK: - User actions

    /// Called on trunk-center tap. `tapPixel` is in the depth map's
    /// coordinate space (caller converts from view coords to depth
    /// coords via the ARKit displayTransform).
    public func tap(at tapPixel: SIMD2<Double>) {
        if segmentationDroveTheBracket {
            captureFrozenAuto()
            return
        }
        let fieldId: String? = (state == .idle || state == .aligning || state == .armed) ? beginFieldCapture() : nil
        if (state == .idle || state == .aligning || state == .armed) && fieldId == nil { return }
        snapshotReference = nil; snapshotMask = nil; snapshotGuide = nil
        snapshotContext = nil
        var captureStarted = false
        defer {
            if let fieldId, !captureStarted {
                let ai = fieldAI(applied: edgeAdjustActive || segmentationEnabled)
                onFieldCaptureEvent?(.refused(id: fieldId,reason: captureRefusalReason ?? "capture_unavailable",ai: ai))
                recordRefusedAIIfNeeded(id: fieldId,reason: captureRefusalReason ?? "capture_unavailable",ai: ai)
            }
        }
        if segmentationEnabled {
            let now = ProcessInfo.processInfo.systemUptime
            if let frame = session.latestDepthFrame { validateLiveMask(for: frame, at: now) }
            guard let bracket = liveMaskPreview.bracketForDepth(at: now) else {
                captureRefusalReason = "Keep the crosshair on the trunk, or use Adjust."
                return
            }
            edgeBracketLeftFraction = bracket.leftFraction
            edgeBracketRightFraction = bracket.rightFraction
        }
        if let refusal = orientationRefusal(for: latestFrameForBracket) {
            captureRefusalReason = refusal
            return
        }
        if edgeAdjustActive || segmentationDroveTheBracket {
            // ADJUST mode: the estimate is user-constrained, so the only
            // gate is that a bracket fit exists on screen. `.aligning`
            // is allowed too — centre-pixel depth stability is an
            // auto-path concept, and the bracket's own median depth
            // already validated inside `bracketChordFit`.
            guard state == .armed || state == .aligning else {
                captureRefusalReason = Self.noTrunkLockText
                return
            }
        } else {
            // EVERY REFUSAL SPEAKS. This returned in silence, which is how
            // "cannot capture from a distance" reached the field with no
            // message about distance anywhere on the screen.
            guard state == .armed else {
                captureRefusalReason = armRefusalReason()
                return
            }
        }
        // Phase 18.4 — the tap is now the *only* way to start the
        // burst, so we keep the gate loose: any fit visible on screen
        // (red rejections excluded) is enough. Waiting for the
        // stability gate to latch before allowing a tap is what made
        // the previous auto-capture flow feel sluggish; if the cruiser
        // is committed enough to tap, the burst's own §7.1 tree will
        // catch a fit that's too noisy to record.
        guard let fit = previewFit, fit.tier != .red else {
            captureRefusalReason = Self.noTrunkLockText
            return
        }
        captureRefusalReason = nil
        // Latch the bracket so mid-burst handle drags / mode exits can't
        // change what this capture measures.
        // Latch the bracket AS DEPTH GEOMETRY. The raw-capture manifest
        // stores depth-space fractions + axis (the same schema Android
        // writes), so latching here means the recorded bundle replays
        // through exactly the code that produced the live number.
        //
        // A SEGMENTED CAPTURE IS A BRACKET CAPTURE. When the model is placing
        // the handles the reading must go down the same path a thumb's
        // placement goes down — same depth geometry, same middle-half
        // sampling, same tier — because it IS the same measurement, made
        // between two edges someone else chose. It also means the recorded
        // bundle replays through the code that produced the live number, and
        // that the entry is stamped "manual" rather than quietly filed as an
        // automatic depth-walk reading it is not.
        burstUsedSegmentation = segmentationDroveTheBracket
        burstUsedBracket = edgeAdjustActive || burstUsedSegmentation
        burstFieldAI = fieldAI(applied: burstUsedBracket)
        burstAIRecordSource = aiSource(for: burstFieldAI)
        guard let frame = latestFrameForBracket,
              let axis = DBHEstimator.screenHorizontalGuideAxis(
                frame: frame, tapPixel: tapPixel) else {
            captureRefusalReason = "Waiting for camera alignment."
            return
        }
        burstViewSize = viewSize
        burstScreenLeft = edgeBracketLeftFraction
        burstScreenRight = edgeBracketRightFraction
        burstTap = tapPixel
        if burstUsedBracket {
            guard let geometry = DBHEstimator.bracketDepthGeometry(
                frame: frame, leftFraction: burstScreenLeft,
                rightFraction: burstScreenRight, viewSize: burstViewSize) else {
                captureRefusalReason = "Waiting for camera alignment."
                return
            }
            burstBracketAxis = geometry.axis
            burstBracketLeft = geometry.left
            burstBracketRight = geometry.right
            // Replay reconstructs the fixed row/column from tap_px.
            switch geometry.axis {
            case .row(let y): burstTap.y = Double(y)
            case .col(let x): burstTap.x = Double(x)
            }
        } else {
            burstBracketAxis = axis
        }
        burstBuffer.removeAll(keepingCapacity: true)
        subSamples.removeAll(keepingCapacity: true)
        // Raw-capture arm: start a fresh representative-frame set and grab
        // the reference camera image at the burst's first moment.
        recordFrames.removeAll(keepingCapacity: true)
        let reference = rawCaptureEnabled ? session.currentCameraImageJPEGSnapshot() : nil
        recordReferenceJPEG = reference?.data; recordReferenceImageMetadata = reference?.metadata
        // A new burst supersedes the previous capture's saved / NOT-saved pill.
        lastCaptureOutcome = nil
        captureSampleTotal = captureMode.frameCount(developerMode: developerMode)
        captureSampleIndex = 1
        captureGeneration &+= 1
        captureStarted = true
        state = .capturing
        // Normal captures immediately commit the exact latched frame.
        // Developer captures add four distinct, compatible frames.
        burstBuffer = [frame]
        if captureSampleTotal == 1 {
            finishSubSample()
        } else {
            let generation = captureGeneration
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, self.state == .capturing,
                      self.captureGeneration == generation else { return }
                if let id = self.measurementId {
                    self.onFieldCaptureEvent?(.refused(id: id,reason: "fresh_depth_frame_timeout",ai: self.burstFieldAI))
                    self.recordRefusedAIIfNeeded(id: id,reason: "fresh_depth_frame_timeout",ai: self.burstFieldAI)
                }
                self.retake()
                self.captureRefusalReason = "Not enough fresh depth frames. Hold steady and retry."
            }
        }
    }

    /// The live number/lock is advisory. Shutter inference must succeed on
    /// its own RGB and depth, even if the last preview tick had no bracket.
    private func captureFrozenAuto() {
        guard state == .idle || state == .aligning || state == .armed else { return }
        guard let id = beginFieldCapture() else { return }
        snapshotReference = nil; snapshotMask = nil; snapshotGuide = nil
        lastRecordedBundleID = nil; lastCaptureOutcome = nil
        result = nil
        snapshotContext = rawCaptureContext
        #if canImport(CoreImage) && canImport(CoreVideo)
        let viewport = viewSize
        guard viewport.width > 1, viewport.height > 1 else {
            captureRefusalReason = "Waiting for camera alignment."
            onFieldCaptureEvent?(.refused(id: id,reason: "snapshot_viewport_unavailable",ai: fieldAI()))
            return
        }
        pauseSegmentationFeed()
        captureGeneration &+= 1
        let generation = captureGeneration
        let inferenceID = UUID().uuidString
        let started = ProcessInfo.processInfo.systemUptime
        let recordAI = rawCaptureEnabled && rawCapturePreserveAIInputs
        let service = snapshotCaptureService
        captureSampleTotal = captureMode.frameCount(developerMode: developerMode)
        captureSampleIndex = 1
        snapshotInferencePending = true
        burstBuffer.removeAll(keepingCapacity: true)
        recordFrames.removeAll(keepingCapacity: true); subSamples.removeAll(keepingCapacity: true)
        recordReferenceJPEG = nil; recordReferenceImageMetadata = nil
        captureRefusalReason = nil; lastCaptureOutcome = nil
        state = .capturing
        snapshotCaptureTask = Task { [weak self] in
            // A depth image need not be available on the exact tap frame.
            // Wait briefly for one paired frame, never substitute cached depth.
            var pending: DBHCameraSnapshot?
            repeat {
                guard self?.captureGeneration == generation, self?.state == .capturing else { return }
                pending = service.acquire()
                if pending != nil { break }
                try? await Task.sleep(for: .seconds(AutoSafetyPolicy.pairedInputPollSeconds))
            } while ProcessInfo.processInfo.systemUptime - started < AutoSafetyPolicy.pairedInputWaitSeconds
            guard let self,self.captureGeneration == generation,self.state == .capturing else { return }
            guard let input = pending else {
                self.snapshotInferencePending = false; self.captureSampleIndex = 0; self.state = .aligning
                self.captureRefusalReason = AutoSafetyPolicy.captureInputMessage
                var ai = FieldAIProvenance(); ai.enabled = true; ai.reason = "snapshot_input_unavailable"
                self.onFieldCaptureEvent?(.refused(id: id,reason: "snapshot_input_unavailable",ai: ai))
                if self.segmentationEnabled { self.startSegmentationFeed() }
                return
            }
            self.burstBuffer = [input.frame]
            let progress = DBHSnapshotProgress()
            let output: (RawCameraJPEG?, Result<YoloTrackedCapture, Error>)
            do {
                output = try await service.worker.run(timeout: service.processingTimeout) { work in
                    let reference = input.referenceJPEG(); progress.setReference(reference)
                    try work.checkCancellation()
                    let tracked = Result { try work.retryBusy { try service.infer(input,viewport,inferenceID,recordAI,started) } }
                    return (reference, tracked)
                }
            } catch {
                guard self.captureGeneration == generation, self.state == .capturing,
                      !(error is CancellationError) else { return }
                let message: String
                if let failure = error as? DeadlineWorkError {
                    message = failure == .timedOut ? AutoSafetyPolicy.captureTimeoutMessage : AutoSafetyPolicy.captureBusyMessage
                    // Temporary recovery, not a write to the user's default mode.
                    self.edgeAdjustActive = true
                } else { message = error.localizedDescription }
                self.refuseFrozenAuto(id: id, reason: message,input: input,
                    reference: progress.reference,tracked: nil,inferenceID: inferenceID)
                return
            }
            guard self.captureGeneration == generation, self.state == .capturing else { return }
            self.snapshotInferencePending = false
            // Device motion after capture is irrelevant. A viewport/session
            // change is not: it cancels instead of mixing coordinate spaces.
            guard self.viewSize == viewport, self.orientationRefusal(for: input.frame) == nil else {
                self.refuseFrozenAuto(id: id, reason: AutoSafetyPolicy.captureChangedMessage,
                    input: input, reference: output.0, tracked: try? output.1.get(), inferenceID: inferenceID)
                return
            }
            self.snapshotReference = output.0
            let tracked = try? output.1.get()
            let observation = tracked?.observation
            var ai = FieldAIProvenance(); ai.enabled = true; ai.inferenceId = inferenceID
            ai.reason = "shutter_rgb_depth_v1"
            ai.inferenceRan = tracked != nil; ai.maskDetected = observation?.mask != nil
            self.burstFieldAI = ai; self.burstAIRecordSource = tracked?.source
            if self.rawCaptureEnabled && output.0 == nil {
                self.refuseFrozenAuto(id: id,reason: "Capture RGB could not be preserved. Retry capture.",
                    input: input,reference: nil,tracked: tracked,inferenceID: inferenceID)
                return
            }
            guard observation?.mask != nil, let guide = LiveStemMaskPreview.validGuide(observation?.guideExtent),
                  let geometry = DBHEstimator.bracketDepthGeometry(frame: input.frame,
                    leftFraction: guide.leftFraction, rightFraction: guide.rightFraction, viewSize: viewport) else {
                let reason: String
                let displayReason: String
                if case .failure(let error) = output.1 {
                    reason = error.localizedDescription
                    displayReason = AutoSafetyPolicy.captureInferenceMessage
                } else {
                    reason = AutoSafetyPolicy.captureNoStemMessage
                    displayReason = reason
                }
                self.refuseFrozenAuto(id: id, reason: reason, input: input, reference: output.0,
                    tracked: tracked, inferenceID: inferenceID, displayReason: displayReason)
                return
            }
            self.burstFieldAI.boundaryApplied = true
            self.snapshotMask = observation?.mask; self.snapshotGuide = guide; self.snapshotViewSize = viewport
            self.burstUsedBracket = true; self.burstUsedSegmentation = true
            self.burstViewSize = viewport; self.burstScreenLeft = guide.leftFraction; self.burstScreenRight = guide.rightFraction
            self.burstBracketLeft = geometry.left; self.burstBracketRight = geometry.right; self.burstBracketAxis = geometry.axis
            switch geometry.axis {
            case .row(let y): self.burstTap = SIMD2(Double(input.frame.width)/2, Double(y))
            case .col(let x): self.burstTap = SIMD2(Double(x), Double(input.frame.height)/2)
            }
            self.edgeBracketLeftFraction = guide.leftFraction; self.edgeBracketRightFraction = guide.rightFraction
            self.recordReferenceJPEG = self.rawCaptureEnabled ? output.0?.data : nil
            self.recordReferenceImageMetadata = self.rawCaptureEnabled ? output.0?.metadata : nil
            if self.captureSampleTotal == 1 { self.finishSubSample() }
            else {
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(2))
                    guard let self, self.captureGeneration == generation, self.state == .capturing else { return }
                    self.refuseFrozenAuto(id: id, reason: "Not enough fresh depth frames. Retry capture.",
                        input: input, reference: output.0, tracked: tracked, inferenceID: inferenceID)
                }
            }
        }
        #else
        captureRefusalReason = "AI capture is unavailable. Use Adjust."
        onFieldCaptureEvent?(.refused(id: id, reason: "ai_runtime_unavailable", ai: fieldAI()))
        #endif
    }

    #if canImport(CoreImage) && canImport(CoreVideo)
    private func refuseFrozenAuto(id: String, reason: String, input: DBHCameraSnapshot,
                                  reference: RawCameraJPEG?, tracked: YoloTrackedCapture?, inferenceID: String,
                                  displayReason: String? = nil) {
        var ai = FieldAIProvenance(); ai.enabled = true; ai.inferenceRan = tracked != nil
        ai.reason = "shutter_rgb_depth_v1"
        ai.maskDetected = tracked?.observation?.mask != nil; ai.inferenceId = ai.inferenceRan ? inferenceID : nil
        burstFieldAI = ai; burstAIRecordSource = tracked?.source
        onFieldCaptureEvent?(.refused(id: id, reason: reason, ai: ai))
        recordRefusedAIIfNeeded(id: id, reason: reason, ai: ai, snapshot: input.frame, reference: reference)
        snapshotInferencePending = false; captureGeneration &+= 1
        burstBuffer.removeAll(keepingCapacity: true); captureSampleIndex = 0
        resumeAutoAimingAfterFailure(displayReason ?? reason)
    }
    #endif

    /// Failed Auto captures stay retryable, without accepting a value or changing
    /// the user's mode. Raw evidence receives the original failure beforehand.
    private func resumeAutoAimingAfterFailure(_ message: String) {
        clearLiveAutoLock()
        previewFit = nil; previewDbhCm = nil; previewTier = nil; distanceToStemCenterM = nil
        resetBracketSettling()
        captureRefusalReason = message; state = .aligning
        if segmentationEnabled { startSegmentationFeed() }
    }

    /// Why the Auto crosshair is not armed, in terms the cruiser can walk on.
    ///
    /// Reads the SAME centre pixel of the SAME frame the gate read, so the
    /// sentence and the refusal can never be describing different frames. A
    /// centre pixel with no return at all reads 0 m, which is not a distance
    /// to talk about — that case, and a low-confidence reading inside the
    /// window, both get the lock sentence instead.
    private func armRefusalReason() -> String {
        guard let frame = latestFrameForBracket else { return Self.noTrunkLockText }
        let d = frame.depth(atX: frame.width / 2, y: frame.height / 2)
        if d > Self.armDepthRangeM.upperBound { return Self.tooFarText }
        if d > 0, d < Self.armDepthRangeM.lowerBound { return Self.tooCloseText }
        return Self.noTrunkLockText
    }

    /// A usable live preview can clear a previous aiming refusal. This is
    /// NOT Auto's shutter gate: Auto validates its own frozen input instead.
    private var canCaptureNow: Bool {
        guard !segmentationEnabled || liveAutoHasBracket else { return false }
        guard orientationRefusal(for: latestFrameForBracket) == nil else { return false }
        let stageOK = (edgeAdjustActive || segmentationDroveTheBracket)
            ? (state == .armed || state == .aligning)
            : state == .armed
        guard stageOK, let fit = previewFit, fit.tier != .red else { return false }
        return true
    }

    /// Read-only presentation of the SAME scene/viewport gate used by capture.
    /// Auto can legitimately have no live diameter while looking for a stem;
    /// that must not be confused with stale or rotated camera coordinates.
    public var cameraAlignmentAccessibilityValue: String {
        orientationRefusal(for: latestFrameForBracket) ?? "Camera view aligned"
    }

    private func orientationRefusal(for frame: ARDepthFrame?) -> String? {
        #if os(iOS)
        guard usesLiveOrientationSafety else { return nil }
        let status = PortraitSceneState.shared.captureStatus()
        if let message = status.message { return message }
        guard let frame, frame.viewMapping != nil,
              PortraitCaptureSafety.acceptsFrame(currentRevision: session.currentViewportRevision,
                                                 frameRevision: frame.viewportRevision) else {
            return "Waiting for fresh camera alignment."
        }
        #endif
        return nil
    }

    private func invalidateOrientationPreview(_ refusal: String) {
        clearLiveAutoLock()
        latestFrameForBracket = nil
        if state == .armed { state = .aligning }
        if crosshairIsStable { crosshairIsStable = false }
        if previewFit != nil { previewFit = nil }
        if previewDbhCm != nil { previewDbhCm = nil }
        if previewTier != nil { previewTier = nil }
        if distanceToStemCenterM != nil { distanceToStemCenterM = nil }
        if guideRowWorldY != nil { guideRowWorldY = nil }
        smoothedPreviewDbhCm = nil; smoothedCenterWorldXZ = nil
        recentRawDiameters.removeAll(); lastTapDepthHint = nil
        isStable = false; resetBracketSettling()
        if previewStatusText != refusal { previewStatusText = refusal }
    }

    /// Dismiss the refusal by hand. The banner also clears itself the moment a
    /// tap would be honoured; this is for the cruiser who has read it and
    /// wants the screen back.
    public func clearCaptureRefusal() {
        if captureRefusalReason != nil { captureRefusalReason = nil }
    }

    public func retake() {
        snapshotCaptureTask?.cancel(); snapshotCaptureTask = nil
        snapshotInferencePending = false
        snapshotReference = nil; snapshotMask = nil; snapshotGuide = nil
        if let measurementId { onFieldCaptureEvent?(.abandoned(id: measurementId,reason: "retake")) }
        measurementId = nil; userAdjustedBoundary = false; lastSuccessfulInferenceId = nil
        boundaryInferenceId = nil; lastInferenceHadMask = false
        latestAIRecordSource = nil; boundaryAIRecordSource = nil; burstAIRecordSource = nil
        clearLiveAutoLock()
        captureRefusalReason = nil
        burstBuffer.removeAll()
        subSamples.removeAll(keepingCapacity: true)
        recordFrames.removeAll(keepingCapacity: true)
        recordReferenceJPEG = nil; recordReferenceImageMetadata = nil
        lastCaptureOutcome = nil
        // The previous bundle is no longer "the capture on screen". In the
        // cruise tally the loop retakes between trees, and a truth typed for
        // the NEXT tree must never land on the LAST tree's bundle. (Accept
        // applies its truth before the loop calls retake, so nothing typed
        // for the accepted tree is affected.)
        lastRecordedBundleID = nil
        captureSampleIndex = 0
        captureGeneration &+= 1
        result = nil
        acquisitionStalled = false
        lastFitTime = ProcessInfo.processInfo.systemUptime
        state = isLiDARSupported ? .aligning : .manualEntry
        if segmentationEnabled { startSegmentationFeed() }
    }

    public func accept() {
        guard let r = result, r.confidence != .red else { return }
        state = .accepted
    }

    /// Raw adoption is confirmed only after the application's durable save.
    public func confirmResultStored(id: String) {
        guard measurementId == id, lastRecordedBundleID == id else { return }
        markLastBundleAccepted()
    }

    /// The host could NOT store the accepted reading. Drop back to the result
    /// panel so the diameter is still on screen and Accept is tappable again —
    /// the alternative (sitting in `.accepted`, which renders no actions at
    /// all) would hide a lost measurement behind a dead end.
    ///
    /// Mirrors `HeightScanViewModel.acceptFailed()`, including the routing:
    /// back to whichever result stage the Accept came from. `accept()` refuses
    /// a red fit, so `.rejected` is only reachable defensively.
    public func acceptFailed() {
        guard state == .accepted, let r = result else { return }
        state = (r.confidence == .red) ? .rejected : .fitted
    }

    /// Stamp `operator_accepted` on the bundle this Accept confirms. Distinct
    /// from the record-time `tier_ok` gate, and safe to call while the writer
    /// is still running (the store parks it and the writer folds it in).
    private func markLastBundleAccepted() {
        guard rawCaptureEnabled, let id = lastRecordedBundleID else { return }
        PendingWorkRegistry.rawCapture.submit {
            _ = RawCaptureStore.markAccepted(id: id)
        }
    }

    public func enterManualEntry() {
        state = .manualEntry
    }

    /// The cruiser's unit system, kept in sync with AppSettings by the screen.
    /// Two uses, and they must be the same value: the manual-entry field
    /// prompts for INCHES under imperial (the typed number used to be stored
    /// straight into `diameterCm`, a 2.54x corruption), and the estimator
    /// words its recovery instructions in these units, so a cruiser who paces
    /// in feet is not told to stand "0.5-3 m" from the trunk. Mirrors
    /// `HeightScanViewModel.unitSystem`.
    public var unitSystem: UnitSystem = .metric

    public func submitManualEntry() {
        guard let typed = TruthInput.parsePositive(manualDbhCm) else { return }
        let cm = unitSystem == .imperial ? Units.inchesToCm(typed) : typed
        guard cm > 0 else { return }
        guard let id = beginFieldCapture(typed: true) else { return }
        var typedAI = FieldAIProvenance(); typedAI.reason = "typed_measurement"
        onFieldCaptureEvent?(.result(id: id,value: Double(Float(cm)),sigma: nil,valid: true,reason: nil,ai: typedAI))
        resultCapturedManually = false
        resultCaptureMode = "auto"
        result = DBHResult(
            diameterCm: Float(cm),
            centerXZ: SIMD2(0, 0),
            arcCoverageDeg: 0,
            rmseMm: 0,
            sigmaRmm: 0,
            nInliers: 0,
            confidence: .yellow,
            method: .manualVisual,
            rawPointsPath: nil,
            rejectionReason: nil)
        state = .accepted
    }

    /// Estimate the latched frame/window with the existing estimator, then finalize.
    private func finishSubSample() {
        if let reason = fieldCapturePermission?(false,true) {
            captureRefusalReason = reason
            if let measurementId { onFieldCaptureEvent?(.refused(id: measurementId,reason: reason,ai: burstFieldAI)) }
            burstBuffer.removeAll(keepingCapacity: true); subSamples.removeAll(keepingCapacity: true)
            captureGeneration &+= 1; state = .aligning
            if segmentationEnabled { startSegmentationFeed() }
            return
        }
        let frames = burstBuffer
        burstBuffer.removeAll(keepingCapacity: true)
        // Replay receives every frame used, not a representative subset.
        if rawCaptureEnabled { recordFrames.append(contentsOf: frames) }
        if !frames.isEmpty, let axis = burstBracketAxis {
            // Dispatch: manual bracket (ADJUST captures, latched at tap
            // time) → chord method → original §7.1 partial-arc pipeline.
            let outcome: DBHResult?
            if burstUsedBracket {
                outcome = DBHEstimator.bracketChordEstimate(
                    frames: frames,
                    guideAxis: axis,
                    leftFraction: burstBracketLeft,
                    rightFraction: burstBracketRight,
                    calibration: calibration)
            } else {
                let input = DBHScanInput(
                    frames: frames,
                    tapPixel: burstTap,
                    guideAxis: axis,
                    projectCalibration: calibration,
                    rawPointsWriter: rawPointsWriter,
                    unitSystem: unitSystem)
                switch dbhMeasurementMethod {
                case .chord:               outcome = DBHEstimator.chordEstimate(input: input)
                case .partialArcCircleFit: outcome = DBHEstimator.estimate(input: input)
                }
            }
            if let outcome { subSamples.append(outcome) }
        }
        finalizeCapture()
    }

    /// Publish the estimator result; rejected fits remain rejected.
    private func finalizeCapture() {
        let samples = subSamples
        subSamples.removeAll(keepingCapacity: true)
        burstBuffer.removeAll(keepingCapacity: true)
        captureSampleIndex = 0
        captureGeneration &+= 1
        let outcome = samples.first.flatMap { $0.confidence == .red ? nil : $0 }
        // On aggregate failure surface a red sub-sample if there was one —
        // it carries the human-readable rejection reason.
        result = outcome ?? samples.first(where: { $0.confidence == .red })
        resultCapturedManually = burstUsedBracket
        resultCaptureMode = burstUsedSegmentation ? "segmented"
            : (burstUsedBracket ? "manual" : "auto")
        if let r = result, r.confidence != .red, outcome != nil {
            state = .fitted
        } else {
            state = .rejected
        }
        resultGeneration &+= 1
        if let measurementId {
            onFieldCaptureEvent?(.result(id: measurementId,value: result.map { Double($0.diameterCm) },
                sigma: result.map { Double($0.sigmaRmm) },valid: state == .fitted,
                reason: result?.rejectionReason ?? (result == nil ? "no_valid_depth_result" : nil),ai: burstFieldAI))
        }
        recordRawBurstIfNeeded()
        if burstUsedSegmentation, state != .fitted {
            resumeAutoAimingAfterFailure(result?.rejectionReason ?? AutoSafetyPolicy.captureInvalidDepthMessage)
        }
    }

    /// Serialize the raw-capture bundle for the just-finished depth burst
    /// (developer mode only). The bundle id is minted HERE, synchronously, so
    /// the truth field has a target the instant the burst ends; the estimator
    /// + IO then run detached over Sendable snapshots and report an explicit
    /// saved/failed outcome back to the main actor.
    ///
    /// The context (mode / project / plot / TREE NUMBER / units) is snapshot
    /// at record time from `rawCaptureContext`, which the screen refreshes on
    /// every capture — the cruise tally reuses one screen instance, so a
    /// context captured once at `.onAppear` froze every bundle in the plot at
    /// the first tree's number.
    private func recordRawBurstIfNeeded() {
        // A NEW capture supersedes the previous bundle on every path below,
        // the failing ones included. Leaving the id set meant a capture that
        // never wrote anything still pointed at the PREVIOUS tree's bundle,
        // so a truth typed for this tree had a live target on the wrong tree.
        // Only a freshly minted id may set it again.
        lastRecordedBundleID = nil
        guard rawCaptureEnabled else { return }
        guard !recordFrames.isEmpty else {
            lastCaptureOutcome = .failed(reason: "no depth frames in the burst")
            if let measurementId { onFieldCaptureEvent?(.raw(id: measurementId,status: .failed,reason: "no depth frames in the burst",replayValue: nil)) }
            if let measurementId { recordRefusedAIIfNeeded(id: measurementId,reason: "no_depth_frames",ai: burstFieldAI) }
            return
        }
        let framesToRecord = recordFrames
        recordFrames.removeAll(keepingCapacity: true)
        let tap = burstTap
        let cal = calibration
        let algo = dbhMeasurementMethod
        // The axis the READING was computed on. The recorder used to vote its
        // own, off a different frame, and a disagreement rescaled the bundle
        // against the field log by 4:3 with nothing on screen to show for it.
        // One vote, both records.
        let axis = burstBracketAxis
        let bracket = RawCaptureManifest.DBHBundle.Bracket(
            enabled: burstUsedBracket, left: burstBracketLeft, right: burstBracketRight,
            coordinateSpace: burstUsedBracket ? "depth_axis_fraction_v1" : nil,
            screenFractions: burstUsedBracket ? [burstScreenLeft, burstScreenRight] : nil,
            viewportSize: burstUsedBracket
                ? [Double(burstViewSize.width), Double(burstViewSize.height)] : nil)
        let manual = burstUsedBracket
        let ctx = snapshotContext ?? rawCaptureContext
        let jpeg = recordReferenceJPEG
        let imageMetadata = recordReferenceImageMetadata
        let gps = rawCaptureGPS
        recordReferenceJPEG = nil; recordReferenceImageMetadata = nil
        guard let id = measurementId else { lastCaptureOutcome = .failed(reason: "measurement identity unavailable"); return }
        lastRecordedBundleID = id
        lastCaptureOutcome = nil
        let captured = RawCaptureEvidence(measurementId: id,resultSeconds: ProcessInfo.processInfo.systemUptime,
            displayedResult: .init(value: result.map { Double($0.diameterCm) },sigma: result.map { Double($0.sigmaRmm) },
                tier: result?.confidence.rawValue,method: result?.method.rawValue,valid: state == .fitted),ai: burstFieldAI)
        let aiRequest = RawAIWriteRequest(requested: rawCapturePreserveAIInputs,ai: burstFieldAI,source: burstAIRecordSource)
        burstAIRecordSource = nil
        let fieldEvent = onFieldCaptureEvent
        let publish: @MainActor @Sendable (RawCaptureOutcome,Double?,String?,String?) -> Void = { [weak self] outcome,replayed,status,warning in
            if self?.measurementId == id { self?.lastCaptureOutcome = outcome; self?.rawAIRecordingWarning = warning }
            switch outcome {
            case .saved:
                fieldEvent?(.raw(id: id,status: .saved,reason: warning ?? status.flatMap { $0 == "pass" ? nil : "original_input_replay_"+$0 },replayValue: replayed))
            case .failed(let reason): fieldEvent?(.raw(id: id,status: .failed,reason: reason,replayValue: nil))
            }
        }
        PendingWorkRegistry.rawCapture.submit {
            let outcome = RawCaptureRecorder.recordDBH(
                id: id,
                frames: framesToRecord, tapPixel: tap, calibration: cal,
                algorithm: algo, bracket: bracket, guideAxis: axis,
                captureManual: manual, context: ctx,
                referenceJPEG: jpeg, gps: gps,referenceImageMetadata: imageMetadata,captureEvidence: captured,aiRequest: aiRequest)
            let proof = RawCaptureStore.loadManifest(id: id)?.captureEvidence
            await publish(outcome,proof?.replayValue,proof?.replayStatus,proof?.aiRecordingWarning)
        }
    }

    private func recordRefusedAIIfNeeded(id: String,reason: String,ai: FieldAIProvenance,
                                       snapshot: ARDepthFrame? = nil,reference: RawCameraJPEG? = nil) {
        guard rawCaptureEnabled else { return }
        let source = aiSource(for: ai)
        guard snapshot != nil || (rawCapturePreserveAIInputs && source != nil) else { return }
        let request = RawAIWriteRequest(requested: rawCapturePreserveAIInputs,ai: ai,source: source)
        let context = snapshotContext ?? rawCaptureContext,cal = calibration,gps = rawCaptureGPS,event = onFieldCaptureEvent
        var evidence = RawCaptureEvidence(measurementId: id,resultSeconds: ProcessInfo.processInfo.systemUptime,
            displayedResult: .init(value: nil,sigma: nil,tier: nil,method: nil,valid: false),ai: ai)
        evidence.attemptFailureReason = reason
        let publish: @MainActor @Sendable (RawCaptureOutcome) -> Void = { [weak self] outcome in
            if self?.measurementId == id {
                self?.lastCaptureOutcome = outcome
                if case .failed(let why) = outcome { self?.rawAIRecordingWarning = "AI attempt input NOT saved: "+why }
            }
        }
        PendingWorkRegistry.rawCapture.submit { [evidence] in
            let outcome = RawCaptureRecorder.recordRefusedAttempt(id: id,calibration: cal,context: context,gps: gps,
                evidence: evidence,aiRequest: request,snapshot: snapshot,reference: reference)
            await publish(outcome)
            await MainActor.run {
                switch outcome {
                case .saved: event?(.raw(id: id,status: .saved,reason: "attempt_input_only: "+reason,replayValue: nil))
                case .failed(let why): event?(.raw(id: id,status: .failed,reason: why,replayValue: nil))
                }
            }
        }
    }

}

// MARK: - Preview / snapshot factories

public extension DBHScanViewModel {

    /// Builds a view model in the requested state with a canned result.
    /// Used by snapshot tests and SwiftUI previews so each §4.3 state is
    /// reachable without a live ARKit session.
    static func preview(
        state: State,
        result: DBHResult? = nil,
        unsupported: Bool = false
    ) -> DBHScanViewModel {
        let vm = DBHScanViewModel(
            calibration: ProjectCalibration.identity,
            session: nil,
            rawPointsWriter: nil)
        vm.usesLiveOrientationSafety = false
        vm.applyPreview(state: state, result: result, unsupported: unsupported)
        return vm
    }

    /// Internal test hook that forces the state and cached result. Kept
    /// separate from production transitions so nothing outside tests or
    /// previews can mutate `state` arbitrarily.
    func applyPreview(
        state: State,
        result: DBHResult?,
        unsupported: Bool
    ) {
        self.state = state
        self.result = result
        if unsupported {
            self.unsupportedBanner =
                "LiDAR not supported on this device. " +
                "Use Manual Entry to record the diameter."
        }
    }
}
