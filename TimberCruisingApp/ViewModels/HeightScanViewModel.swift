// Spec §4.4 HeightScan state machine + §5.3 screen contract. Records the
// anchor pose (tree base), walks the cruiser out while streaming d_h
// live, captures α_top and α_base as the ±200 ms median elevation of the
// tracked camera pose (REQ-HGT-004), then hands the tuple to
// HeightEstimator.
//
// Cross-platform: on iOS the view model drives a real ARKit session and
// samples the sighting angle from its camera pose, the same quantity
// Android reads from the ARCore pose; on macOS (for swift test /
// previews) the session is a no-op stub and the state machine is
// exercised via `preview(state:result:)` + direct injection through
// `captureTop/captureBase(pitchRad:at:)` overloads that bypass the
// sample buffer.

import Foundation
import Combine
import simd
import Common
import Models
import Sensors
import AR

@MainActor
public final class HeightScanViewModel: ObservableObject {

    // MARK: - §4.4 HeightState

    public enum State: Equatable, Sendable {
        case idle
        case anchorSet
        case walking
        case aimTopArmed
        /// UNUSED. Nothing assigns this — the top tap goes straight to
        /// `.computed` via `compute()`. Kept because it is part of the §4.4
        /// state list the spec names and removing it would silently change
        /// what a `switch` over this enum is exhaustive against, but it must
        /// not be relied on to mean "the top has been captured": for years it
        /// made two poll guards look like they covered the post-capture
        /// window when they covered nothing at all.
        case aimTopCaptured
        case aimBaseArmed
        case computed
        case accepted
        case rejected
        case manualEntry
    }

    // MARK: - Published surface

    @Published public private(set) var state: State = .idle
    @Published public private(set) var result: HeightResult?
    /// Bumped once per height computation, at the end of `compute()`, so the
    /// screen can act exactly when a new measurement lands. The scan screen
    /// takes the measurement photo off this edge — the frame with the phone
    /// still on the crown — rather than at Accept, by which time it is
    /// pointing at the ground.
    @Published public private(set) var resultGeneration: Int = 0
    @Published public private(set) var measurementId: String?
    public var onFieldCaptureEvent: (@MainActor @Sendable (FieldCaptureEvent) -> Void)?
    public var fieldCapturePermission: (@MainActor @Sendable (_ typed: Bool,_ continuing: Bool) -> String?)?
    private func mayContinueFieldCapture() -> Bool {
        guard let reason = fieldCapturePermission?(false,true) else { return true }
        anchorFailureReason = reason
        if let measurementId { onFieldCaptureEvent?(.stageRefused(id: measurementId,stage: "protocol",reason: reason)) }
        return false
    }
    @discardableResult private func beginFieldCapture(typed: Bool = false) -> String? {
        if let reason = fieldCapturePermission?(typed,false) { anchorFailureReason = reason; return nil }
        let id = UUID().uuidString; measurementId = id
        onFieldCaptureEvent?(.started(id: id,rawRequested: rawCaptureEnabled,aiEnabled: false,typed: typed))
        return id
    }

    /// Live horizontal distance from the anchor to the current standing
    /// pose (REQ-HGT-003). Updates at the ARKit frame rate.
    @Published public private(set) var dhMeters: Float = 0

    /// Camera→anchor horizontal distance frozen at the moment the anchor
    /// was captured — the walk panel's "Initial dist" line. Distinct from
    /// `dhMeters`, which keeps updating as the cruiser walks.
    @Published public private(set) var initialDistanceM: Float = 0

    /// Horizontal displacement of the camera since the anchor was
    /// captured — the walk panel's "Walked back" line. Starts at 0.00 and
    /// grows as the cruiser walks; the old panel showed `dhMeters` here,
    /// which initialises at the full camera→anchor distance and confused
    /// users who hadn't moved yet.
    @Published public private(set) var walkedBackMeters: Float = 0

    /// "Move back/forward X m" hint (REQ-HGT-003). Positive → walk back;
    /// negative → walk forward; zero → inside the sweet-spot band.
    @Published public private(set) var walkHintMeters: Float = 0

    /// Set when the cruiser tapped Anchor Here but neither the LiDAR
    /// mesh nor the plane raycast returned a world hit — happens when
    /// the device is still building scene mesh, the cruiser is too
    /// close to the trunk for an estimated plane to fit, or AR tracking
    /// hasn't fully initialised. Replaces the silent fall-back to the
    /// camera position that previously biased d_h by the cruiser-to-
    /// tree offset. Cleared once a real anchor is captured or `retake()`
    /// runs.
    @Published public private(set) var anchorFailureReason: String?

    /// Walk-back geometry target. Default 30 m per Phase 3 Decision Q4.
    /// 0.6 · H_expected ≤ d_h ≤ 1.0 · H_expected gives the sweet spot.
    @Published public var expectedHeightM: Float = 30

    /// Anchor range gate — the trunk anchor may only be captured while
    /// the anchor raycast (camera→hit) distance is at most this. Beyond
    /// it the LiDAR mesh / estimated-plane depth is unreliable, so the
    /// capture "+" goes inert and the status line asks the cruiser to
    /// move closer. Same value on Android.
    public static let anchorMaxRangeM = MeasurementTargetRange.heightAnchorMaximumMeters

    // MARK: - Walk-off integrity (field round 9 — the vanishing anchor)

    /// Whether ARKit has a usable camera pose right now. False freezes the
    /// walk readouts and puts `trackingLostNow` on the status line.
    @Published public private(set) var trackingLive: Bool = true

    /// Latched for the whole measurement once tracking has dropped at any
    /// point after anchoring. A dropout that has since recovered still means
    /// the camera did not see part of the walk that set d_h, and d_h is the
    /// entire scale of H — so the reading carries the warning even though the
    /// numbers look ordinary again.
    @Published public private(set) var trackingDroppedDuringWalk: Bool = false

    /// ARKit dropped the trunk anchor. Fatal for the measurement: there is no
    /// reference left to compute d_h against, so the aim taps refuse.
    @Published public private(set) var anchorLost: Bool = false

    /// A fast observation is quarantined. Only a confirmed or unresolved
    /// discontinuity latches a retake; a verified one-frame return does not.
    ///
    /// FIELD ROUND 10 — THE RUNAWAY ANCHOR. The cruiser stands still and
    /// "Walked back" climbs; sometimes the sphere leaves the screen within a
    /// second of being placed. Neither the trunk anchor nor the marker path is
    /// the cause — both already refuse anything but `.normal`
    /// (`trackedWorldAnchorPosition`), and the markers are plain
    /// `AnchorEntity(world:)` at coordinates this class publishes, never
    /// RealityKit-pinned to an `ARAnchor` and never re-parented onto a plane.
    /// What runs away is the CAMERA.
    ///
    /// `trackingLive` treats `.limited(.insufficientFeatures)` and
    /// `.limited(.excessiveMotion)` as non-dropouts — deliberately, because
    /// they cover most of a real walk-off under canopy and ARKit's pose stays
    /// CONTINUOUS through them. Continuous is not the same as correct. With no
    /// visual constraint ARKit falls back on the IMU, and a double-integrated
    /// accelerometer bias is metres out within seconds: a motionless phone
    /// aimed at featureless bark or bright canopy produces a smoothly rising
    /// camera position, which is a smoothly rising "Walked back" and a sphere
    /// sweeping off the screen. Android cannot show this because
    /// `ArController.trackingFrame()` requires TRACKING, and ARCore reports
    /// PAUSED for exactly these conditions — so its readouts hold instead.
    ///
    /// This is a PHYSICAL plausibility gate, not a second tracking latch: a
    /// cruiser walking backwards through a stand does not exceed
    /// `maxCameraSpeedMPS`, so anything that does is the world frame moving,
    /// not the cruiser. It also catches the other half of the report — the
    /// relocalization re-fit, which lands as a one-frame position jump because
    /// `currentCameraWorldPosition` keeps publishing through `.limited`.
    @Published private var poseVerdict = CameraPoseSpeedGuard.Verdict.ignored
    public var poseJumped: Bool { poseVerdict == .retake }
    public var poseChecking: Bool { poseVerdict == .checking }
    public static let poseCheckingText = "Stay here and hold steady while the distance is checked."

    /// Ceiling on how fast the camera may move and still be a person on foot.
    ///
    /// 4.0 m/s is 14.4 km/h — roughly a run, and about four times a cruiser's
    /// backwards walking pace. It clears every ordinary hand movement by a
    /// wide margin (raising the phone overhead is ~1.7 m/s, a quick pivot
    /// ~1.5 m/s) while the failures it exists for are far above it: an
    /// IMU-only runaway passes several m/s within its first second, and a
    /// relocalization re-fit lands metres inside one frame interval, i.e.
    /// tens of m/s. Same value on Android.
    public static let maxCameraSpeedMPS = CameraPoseSpeedGuard.maximumSpeedMetersPerSecond
    private var poseSpeedGuard = CameraPoseSpeedGuard()

    /// Walk-off integrity copy. Byte identical to the Android
    /// HeightScanScreen.kt constants of the same names.
    public static let trackingLostNow =
        "Tracking lost — hold still until the camera picks the scene back up. The distance is frozen, not restarted."
    public static let trackingDroppedDuringWalkText =
        "Tracking was interrupted during the walk."
    public static let anchorLostText =
        "The trunk anchor is gone — the camera couldn't hold it. Tap Retake and anchor the trunk again."
    public static let poseJumpedText =
        "The camera's position jumped — the distance is frozen, not restarted, and can't be trusted from here. Tap Retake and anchor the trunk again."
    /// The refusal for "the tap was legitimate, but ARKit has no world pose to
    /// serve it from". Every "+" on this screen that needs a camera position
    /// says THIS, and says it out loud — a tap that quietly does nothing is
    /// indistinguishable from a broken button, and `currentCameraTranslation()`
    /// returns nil right through `.relocalizing`, which is a routine field
    /// state and not a rare one. Hoisted out of the three call sites that used
    /// to repeat it verbatim; byte identical to the Android sibling's
    /// `CAMERA_NOT_READY`, which is used at the matching taps there.
    public static let cameraNotReadyText =
        "The camera hasn't got its bearings yet — hold still for a second, then tap + again."

    /// Fallback for REQ-HGT-006. Non-empty only in `.manualEntry`.
    @Published public var manualHeightM: String = ""

    // MARK: - Dependencies

    public let session: ARKitSessionManager
    public let pitchBuffer: IMUPitchBuffer
    /// Retained for construction-site compatibility only: the sighting
    /// angle is read from the camera pose (`samplePoseElevation`), so this
    /// service is never started.
    public let motion: IMUMotionService
    public let calibration: ProjectCalibration

    // MARK: - Captured state

    /// The trunk anchor as the session reports it NOW — re-read on the
    /// tracked-anchor poll, so it follows a world re-fit. Readable from the
    /// screen because the crown corners are stored as OFFSETS from it and
    /// have to be re-added to it to be drawn; see `crownAt`.
    public private(set) var anchorPointWorld: SIMD3<Float>?
    private var alphaTopRad: Float?
    private var alphaBaseRad: Float?

    /// The trunk pinned as a REAL `ARAnchor`, so `anchorPointWorld` can be
    /// re-read from ARKit's drift-corrected transform for the whole walk-off.
    ///
    /// WHY AN ANCHOR (field round 9). The raw hit point is frozen in the world
    /// frame as it stood at the instant of the raycast, and ARKit keeps
    /// re-fitting that frame underneath it — every loop closure and
    /// relocalization moves world coordinates. The walk-off is the longest
    /// continuous motion the app performs (10–30 m backwards through a stand),
    /// so it collects the most correction, and the correction lands squarely
    /// in d_h, which multiplies straight into H. An anchor gets the correction
    /// applied to it; a frozen point silently keeps the error. And when ARKit
    /// genuinely loses the anchor, `worldAnchorPosition` returns nil and the
    /// screen says so — a marker that disappears honestly beats one that stays
    /// put and lies.
    ///
    /// nil on the non-ARKit stub (`addWorldAnchor` has no anchors to add), and
    /// only there: the ARKit implementation always returns an identifier. The
    /// raw hit point stays the anchor position in that case, which is exactly
    /// the previous behaviour and affects previews and tests only.
    private var trunkAnchorID: UUID?

    /// Monotonic time the trunk anchor first read back as missing, or nil while
    /// it is being served normally. See `observeWalkIntegrity` for why a single
    /// missing frame is not a lost trunk.
    private var anchorPoseStaleSince: TimeInterval?

    /// Require sustained absence during healthy tracking, not a relocalization gap.
    private static let anchorGraceSeconds: TimeInterval = 2.0
    private var lastMissingAnchorFrame: TimeInterval?

    /// Initial standing offset from the trunk, invariant to a shared AR translation.
    private var initialStandingOffset: SIMD3<Float>?

    /// Standing pose at aim-top tap — §7.2 uses the same standing point
    /// for both taps, so we lock it on the first tap and reuse it.
    /// WHERE THE CRUISER STOOD, HELD AGAINST THE ANCHOR — as an OFFSET.
    ///
    /// This one reaches H, unlike the aim spheres. `d_h` is the horizontal
    /// distance between the anchor and this point, and it was computed from an
    /// anchor that IS re-fitted every frame (see `anchorPointWorld`, and the
    /// note in the tracked-anchor poll that says in as many words that the
    /// standing point "was locked at the base tap and is never re-fitted")
    /// against a standing point that is not. Two coordinates, two world
    /// frames, whenever ARKit relocalized between the base and top sightings —
    /// and H = d_h·(tan α_top − tan α_base) is directly proportional to d_h,
    /// so the whole re-fit went into the recorded height.
    ///
    /// Against the anchor the subtraction is (a+d) − a = d: the anchor cancels
    /// and the re-fit cancels with it. The intent is unchanged — both angles
    /// must still come from one spot (§7.2), which is why it is locked at the
    /// base tap at all, and `aimDrift` still measures how far the cruiser
    /// actually moved.
    private var standingOffsetFromAnchor: SIMD3<Float>?

    /// The locked standing point in the CURRENT world frame.
    private var standingPointWorldAtAimTop: SIMD3<Float>? {
        guard let d = standingOffsetFromAnchor,
              let a = anchorPointWorld else { return nil }
        return a + d
    }

    /// How far the camera moved between the base sighting and the top
    /// sighting. nil until a height has been computed (or when the pose was
    /// unavailable). See `captureTopNow` for why this is a measurement fact
    /// and not a nicety.
    @Published public private(set) var aimDriftM: Float?

    /// How far the phone may move between the two sightings before the
    /// drift is large enough to matter.
    ///
    /// 0.25 m clears ordinary hand and wrist movement while tilting up —
    /// a few centimetres on a held phone — and catches the two cases that
    /// actually bias the number: raising the phone overhead to clear a
    /// crown, and taking a step. Android uses the identical value.
    ///
    /// NOTHING READS THIS TODAY — the field warning it gated was removed at
    /// the cruiser's request. It is kept, not deleted, because it is the
    /// cut point of the base-to-top drift analysis that sits in the height
    /// error budget (the analysis that measured a median drift of 0.31 m,
    /// ≈2.8 % of H); `aim_drift_m` is still recorded on every reading and is
    /// scored against this number off-device. A deleted 0.25 would have to
    /// be rediscovered to read the study's own CSVs.
    public static let aimDriftWarnM: Float = 0.25

    /// World hit point for the Aim Top / Aim Base taps, if the host
    /// supplied one (e.g. from a screen-centre raycast). Purely for
    /// marker visualisation — height math still runs on α_top / α_base
    /// + d_h, which is the spec's authoritative input.
    /// HELD AGAINST THE ANCHOR, as OFFSETS, not as world points.
    ///
    /// These were the raycast hit stored at the tap and drawn there forever
    /// after. ARKit does not leave the world frame where it found it: on a
    /// relocalization it moves the camera and every ARAnchor together, and a
    /// bare coordinate the app is holding is the one thing that does not come
    /// along — so the yellow and green spheres slid off the trunk while the
    /// red anchor sphere, which IS re-read per frame, stayed on it. Android
    /// reported the same symptom (commit dbf1545) and got the same fix.
    ///
    /// Display only: the height math runs on alpha_top / alpha_base + d_h.
    private var topAimedOffset: SIMD3<Float>?
    private var baseAimedOffset: SIMD3<Float>?

    /// Last sample count folded into α_top / α_base for diagnostics
    /// (REQ-HGT-004: "sample count logged").
    @Published public private(set) var alphaTopSampleCount: Int = 0
    @Published public private(set) var alphaBaseSampleCount: Int = 0

    /// World-anchored markers rendered by `ARCameraView` so the cruiser
    /// can see where the anchor / top / base points landed and find
    /// them again after panning the camera away. Rebuilt whenever one
    /// of the three reference points is set or cleared.
    @Published public private(set) var sceneMarkers: [ARSceneMarker] = []

    // Stable ids for each of the three marker roles so the RealityKit
    // anchors aren't torn down and rebuilt on every state transition.
    // Force-unwrap is avoided so a future typo can't crash the scan —
    // the `?? UUID()` fallback degrades to per-frame anchor churn
    // instead of an abort.
    private static let anchorMarkerId =
        UUID(uuidString: "00000000-A0A0-0000-0000-000000000001") ?? UUID()
    private static let topMarkerId =
        UUID(uuidString: "00000000-A0A0-0000-0000-000000000002") ?? UUID()
    private static let baseMarkerId =
        UUID(uuidString: "00000000-A0A0-0000-0000-000000000003") ?? UUID()

    private var depthCancellable: AnyCancellable?
    private var walkPoseCancellable: AnyCancellable?

    // MARK: - Raw-capture recording (developer-mode research)

    /// When true (screen sets it from `developerMode && rawCaptureEnabled`),
    /// every height `compute()` — accepted or not — serializes a raw-capture
    /// bundle (anchor + base/top poses + angles + d_h + 5 Hz pose track).
    public var rawCaptureEnabled: Bool = false {
        didSet { if oldValue != rawCaptureEnabled { updateInertialRecording() } }
    }
    private var rawScreenActive = false
    private var rawIMU: RawIMUCapture?
    private var rawObservationTask: Task<Void, Never>?
    private var recordAnchorFrame: ARDepthFrame?
    private var recordAnchorJPEG: Data?
    private var recordAnchorImageMetadata: RawCapturedImage?
    private func updateInertialRecording() {
        rawObservationTask?.cancel(); rawObservationTask = nil
        let allowed = rawCaptureEnabled && rawScreenActive && result == nil && state != .manualEntry
        session.setRawHeightEvidence(client: arClientID,enabled: allowed)
        guard allowed else {
            rawIMU?.pause()
            if !rawCaptureEnabled { rawIMU = nil }
            return
        }
        if rawIMU == nil { rawIMU = RawIMUCapture() }
        rawIMU?.resume()
        rawObservationTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                if let self, let observation = self.session.rawHeightObservation(anchorID: self.trunkAnchorID) {
                    self.rawIMU?.observe(observation)
                }
                do { try await Task.sleep(for: .milliseconds(200)) } catch { break }
            }
        }
    }
    public var rawCaptureContext: RawCaptureContext = .quick
    public var rawCaptureGPS: RawCaptureGPS?
    /// Minted synchronously when the compute finishes, BEFORE the detached
    /// writer runs — so a truth typed and Accepted immediately always has a
    /// bundle to attach to (see DBHScanViewModel for the same fix).
    @Published public private(set) var lastRecordedBundleID: String?
    /// Saved / NOT-saved outcome of the most recent capture attempt.
    @Published public private(set) var lastCaptureOutcome: RawCaptureOutcome?

    private var recordAnchorPose = matrix_identity_float4x4
    private var recordAnchorHitType = "unknown"
    private var recordAnchorTime: TimeInterval = 0
    private var recordBasePose = matrix_identity_float4x4
    private var recordTopPose = matrix_identity_float4x4
    private var recordPoseSamples: [(tMs: Int, pose: simd_float4x4)] = []
    private var lastPoseSampleTime: TimeInterval = 0

    // Schema-2 aim frames: the depth frame + reference RGB retained at the
    // base-aim and top-aim taps (developer mode only), so a height bundle can
    // later re-run depth-based height algorithms, not just tangent.
    private var recordBaseFrame: ARDepthFrame?
    private var recordBaseJPEG: Data?
    private var recordBaseImageMetadata: RawCapturedImage?
    private var recordTopFrame: ARDepthFrame?
    private var recordTopJPEG: Data?
    private var recordTopImageMetadata: RawCapturedImage?

    // MARK: - Construction

    /// Shared-session client token — one per view-model instance so a
    /// mid-transition overlap (DBH → Height full-measurement chain)
    /// can never pause the session under the incoming screen.
    private let arClientID = UUID()

    public init(
        calibration: ProjectCalibration,
        session: ARKitSessionManager? = nil,
        pitchBuffer: IMUPitchBuffer? = nil,
        motion: IMUMotionService? = nil
    ) {
        self.calibration = calibration
        // Default to the APP-SHARED session (field round 8): one ARKit
        // world frame across all measure screens, so the sampling-plot
        // anchor placed elsewhere renders here too.
        self.session = session ?? .shared
        let buffer = pitchBuffer ?? IMUPitchBuffer()
        self.pitchBuffer = buffer
        self.motion = motion ?? IMUMotionService(buffer: buffer)
    }

    // MARK: - Lifecycle

    public func onAppear() {
        rawScreenActive = true
        updateInertialRecording()
        if state == .idle { /* waiting for anchor tap */ }
        // Height keeps the depth stream (the walking readout reads the
        // depth-frame camera pose) + mesh raycasts; no VIO feature
        // stream. Applied with no reset options — anchors survive.
        session.attach(client: arClientID, configuration: .heightScan)
        // Check native observations, not just the slower depth/readout stream:
        // two bad successive frames must never masquerade as one outlier.
        walkPoseCancellable = session.$cameraPositionTimestamp.dropFirst().sink { [weak self] t in
            guard let self, self.state == .walking || self.state == .aimBaseArmed || self.state == .aimTopArmed else { return }
            if let t, let p = self.session.currentCameraWorldPosition {
                _ = self.observePose(position: p, timestamp: t)
            } else {
                _ = self.poseSpeedGuard.interrupt(); self.publishPoseVerdict()
            }
        }
        subscribeToDepth()
    }

    public func onDisappear() {
        walkPoseCancellable?.cancel(); walkPoseCancellable = nil
        _ = poseSpeedGuard.interrupt()
        publishPoseVerdict()
        rawScreenActive = false
        updateInertialRecording()
        session.detach(client: arClientID)
        depthCancellable?.cancel()
        depthCancellable = nil
    }

    /// Release the trunk anchor. Called ONLY when the screen actually goes
    /// away — deliberately NOT from `onDisappear`, which the scan screens also
    /// call on `.background`/`.inactive`. Dropping the anchor when the cruiser
    /// takes a phone call mid-walk would resurrect the exact failure this
    /// round is fixing: the sphere gone and the measurement quietly untethered.
    /// The anchor lives in the app-shared session, so it survives that pause.
    public func releaseTrunkAnchor() {
        rawObservationTask?.cancel(); rawObservationTask = nil
        rawIMU?.pause(); rawIMU = nil
        session.setRawHeightEvidence(client: arClientID,enabled: false)
        if let id = trunkAnchorID { session.removeWorldAnchor(id: id) }
        trunkAnchorID = nil
    }

    private func subscribeToDepth() {
        depthCancellable = session.$latestDepthFrame
            .compactMap { $0 }
            .sink { [weak self] frame in
                guard let self else { return }
                // Integrity FIRST: it publishes `trackingLive` for this frame,
                // and both the pose trail and the walk readout below gate on
                // it. Called the other way round the gate was a frame stale.
                let usable = self.observeWalkIntegrity(frame: frame)
                self.collectPoseSampleIfNeeded(frame)
                guard usable else { return }
                self.samplePoseElevation(frame)
                guard self.state == .walking else { return }
                // No usable camera pose (ARKit reports `.notAvailable`): HOLD
                // the walk readouts rather than recomputing them from a
                // transform ARKit itself does not stand behind.
                // `observeWalkIntegrity` has already put that on screen —
                // silently restarting the walked distance is the one outcome
                // this screen must never produce (field round 9).
                //
                // Only measured, admitted positions reach the walk panel.
                // Predicted positions are never published or used for a tap.
                guard self.trackingLive, !self.poseJumped else { return }
                let pose = frame.cameraPoseWorld
                let standing = SIMD3<Float>(pose.columns.3.x,
                                            pose.columns.3.y,
                                            pose.columns.3.z)
                // Always remember where the cruiser is; publish the walk
                // panel at `liveHintMinIntervalSec`. `updateLiveHint` writes
                // three `@Published` distances, and doing that on every depth
                // frame re-evaluated the whole height screen — AR view
                // included — at the frame rate. Field report 9.
                //
                // The RETAINED point is what makes the throttle safe:
                // `continueToAimTop()` flushes it before freezing d_h, so the
                // baseline the tangent method divides by is the distance at
                // the moment of the tap, not one up to 100 ms stale.
                self.pendingStandingPointWorld = standing
                let now = ProcessInfo.processInfo.systemUptime
                guard now - self.lastLiveHintUpdate >= self.liveHintMinIntervalSec
                else { return }
                self.lastLiveHintUpdate = now
                self.updateLiveHint(standingPointWorld: standing)
            }
    }

    /// Newest camera standing point seen on the depth stream, whether or not
    /// the throttled walk panel has caught up with it yet.
    private var pendingStandingPointWorld: SIMD3<Float>?
    private var lastLiveHintUpdate: TimeInterval = 0
    /// Same 10 Hz cadence the DBH preview and the anchor-aim sampler use.
    private let liveHintMinIntervalSec: TimeInterval = 0.1

    /// Per-frame walk-off integrity, from anchoring through the aim taps.
    ///
    /// Two jobs. It re-reads the trunk anchor's DRIFT-CORRECTED transform so
    /// `anchorPointWorld` — which both aim taps compute d_h from, and which
    /// places the anchor sphere — follows the tree instead of the world frame
    /// as it stood at the raycast. And it latches tracking loss, both live
    /// (`trackingLive`, for the "hold still" status line) and for the whole
    /// measurement (`trackingDroppedDuringWalk`, which the result panel
    /// repeats at the moment the cruiser decides whether to keep the number).
    private func observeWalkIntegrity(frame: ARDepthFrame) -> Bool {
        // EVERY STATE THAT STILL DRAWS A MARKER, not just the aiming ones.
        //
        // `.computed` and `.rejected` were missing and `.aimTopCaptured` is a
        // DEAD case — nothing in this file ever assigns it — so in practice
        // the poll stopped the instant `compute()` ran. The camera stays on
        // screen for the whole result panel and the entire four-tap crown
        // flow, and the crown corners are now stored as offsets from
        // `anchorPointWorld`: a frozen anchor there means live offsets added
        // to a stale origin, which is the drift this was all fixed for,
        // reappearing in the one stretch where the cruiser is looking
        // straight at the spheres. Android got the same extension.
        switch state {
        case .walking, .aimBaseArmed, .aimTopArmed, .aimTopCaptured,
             .computed, .rejected: break
        default: return true
        }
        if let id = trunkAnchorID, !anchorLost {
            // TWO DIFFERENT QUESTIONS, and this block used to ask only the
            // first one with the accessor that answers only the first one.
            //
            //   IS THE ANCHOR STILL THERE? — `worldAnchorPosition`, the
            //   UNGATED accessor. Presence in `currentFrame.anchors` is the
            //   whole of what a plain `ARAnchor` can be asked (it is not
            //   `ARTrackable`), and it is the question the `anchorLost` latch
            //   below is about. Degraded tracking does not mean the trunk is
            //   gone, so the latch must NOT key on tracking.
            //
            //   MAY I MEASURE THROUGH IT? — `trackedWorldAnchorPosition`,
            //   which additionally requires `.normal`. `anchorPointWorld` is
            //   one half of d_h and d_h is the entire scale of H, so it is
            //   world geometry in exactly the sense `ARKitSessionManager`
            //   documents: an anchor transform is a coordinate in whatever
            //   world frame ARKit held when it was read, and relocalization
            //   re-fits that frame underneath it. That is the SAME event for
            //   which `currentCameraTranslation()` refuses the camera pose —
            //   taking the camera's refusal and the anchor's correction from
            //   one relocalization moved d_h by the re-fit with nothing on
            //   screen saying so. `ActiveSamplingPlot.refreshTrackedCentre`
            //   makes the same split for the same reason.
            //
            // When the gate refuses we HOLD the last `.normal` position rather
            // than substituting an untracked one: the frozen point is at least
            // in the same world frame as `standingPointWorldAtAimTop`, which
            // was locked at the base tap and is never re-fitted. The dropout
            // itself is still latched below, warned about on the result panel
            // and carried into the research row.
            if session.worldAnchorExists(id: id) {
                anchorPoseStaleSince = nil
                if let corrected = session.heightReference(id: id, timestamp: frame.timestamp) {
                    // Republish the markers only when the correction is big
                    // enough to see (1 cm). This runs at the depth frame rate
                    // and every rebuild replaces the whole `sceneMarkers` array.
                    let moved = anchorPointWorld.map {
                        simd_distance($0, corrected) > 0.01
                    } ?? true
                    anchorPointWorld = corrected
                    if moved { rebuildSceneMarkers() }
                }
            } else {
                // NOT fatal on the first miss. `session.add(anchor:)` is
                // ASYNCHRONOUS — the anchor is not in `currentFrame.anchors`
                // until ARKit has processed the add — while `anchorHere` moves
                // to `.walking` synchronously, so the very next depth frame
                // reads nil for an anchor that is perfectly healthy. Latching
                // there bricked the measurement outright: both aim taps refuse
                // on `anchorLost`, and Retake re-ran the same race.
                // `currentFrame` is also nil across a pause, which is the other
                // way a live anchor reads as missing for a moment.
                //
                // Count contiguous healthy observations, not wall time.
                let now = frame.timestamp
                let contiguous = lastMissingAnchorFrame.map { now >= $0 && now-$0 <= 0.5 } ?? false
                lastMissingAnchorFrame = now
                // A blind or relocalizing interval is not proof that the trunk disappeared.
                if session.trackingStatus != .normal { anchorPoseStaleSince = nil }
                else if !contiguous || anchorPoseStaleSince == nil { anchorPoseStaleSince = now }
                if let since = anchorPoseStaleSince, now-since >= Self.anchorGraceSeconds {
                    // ARKit dropped the anchor: there is no trunk to measure
                    // d_h to any more, and the aim taps refuse from here.
                    anchorLost = true
                    // THE HONEST VANISH. Clearing the point takes the red
                    // sphere off the scene with it — leaving it drawn would put
                    // a marker on the bark at a pose nothing is correcting any
                    // more, contradicting the status line that has just said
                    // the anchor is gone. A marker that disappears beats one
                    // that stays put and lies; that is the whole argument for
                    // anchoring the trunk in the first place.
                    anchorPointWorld = nil
                    rebuildSceneMarkers()
                }
            }
        }
        // WHAT COUNTS AS A DROPOUT ON iOS.
        //
        // `.notAvailable` alone does not: it is a session-start / post-pause
        // state, and a walk-off through a stand almost never produces one, so
        // gating only on it left `trackingLostNow` and `trackingDroppedDuringWalk`
        // effectively unreachable in the field — while the byte-identical
        // Android strings fired on every routine ARCore PAUSED. Identical
        // warning text with different trigger conditions is a data-comparability
        // defect for a cross-platform accuracy study, not a cosmetic one.
        //
        // `.limited(.relocalizing)` is the ARKit analogue of the failure the
        // cruiser reported: it is precisely when ARKit re-fits the world frame
        // and the camera pose jumps discontinuously, which is what moves d_h
        // under a walk-off. The other `.limited` reasons
        // (`.insufficientFeatures`, `.excessiveMotion`) are degraded but
        // CONTINUOUS — they cover most of a real walk under canopy and stay
        // non-dropouts, exactly as `currentCameraWorldPosition` documents.
        //
        // ONLY ON CHANGE, all three. `@Published` fires `objectWillChange`
        // on every assignment, equal value or not, and this runs on every
        // depth frame — writing an unchanged `true` back re-evaluated the
        // whole height screen, AR view included, at the frame rate for the
        // entire walk-off. Field report 9.
        let live = session.trackingStatus != .notAvailable
            && !session.isRelocalizing
        if trackingLive != live { trackingLive = live }
        if !live, !trackingDroppedDuringWalk { trackingDroppedDuringWalk = true }
        let c = frame.cameraPoseWorld.columns.3
        guard state == .walking || state == .aimBaseArmed || state == .aimTopArmed else { return true }
        return observePose(position: SIMD3<Float>(c.x,c.y,c.z), timestamp: frame.timestamp)
    }

    /// The physical plausibility half of walk-off integrity — see `poseJumped`
    /// for why a tracking latch alone cannot catch this.
    ///
    /// Keep each position paired with its own sensor-frame timestamp. Main
    /// actor delivery can bunch up after a UI stall; processing-time deltas
    /// incorrectly turned an ordinary walk into a permanent pose-jump refusal.
    private func observePose(position: SIMD3<Float>, timestamp: TimeInterval, forTap: Bool = false) -> Bool {
        let verdict: CameraPoseSpeedGuard.Verdict
        if session.trackingStatus == .notAvailable || session.isRelocalizing {
            verdict = poseSpeedGuard.interrupt()
        } else {
            let a = trunkAnchorID.flatMap { session.heightReference(id: $0, timestamp: timestamp) }
            verdict = poseSpeedGuard.observe(position: position, timestamp: timestamp, trackedAnchor: a)
            if forTap, verdict == .usable, let a, anchorPointWorld != a { anchorPointWorld = a }
        }
        publishPoseVerdict(timestamp: timestamp)
        return verdict == .usable
    }

    private func publishPoseVerdict(timestamp: TimeInterval? = nil) {
        guard poseVerdict != poseSpeedGuard.state else { return }
        let prior = poseVerdict
        poseVerdict = poseSpeedGuard.state
        if poseVerdict == .checking { rawIMU?.mark("walk_pose_checking", arTimestamp: timestamp) }
        if prior == .checking && poseVerdict == .usable { rawIMU?.mark("walk_pose_recovered", arTimestamp: timestamp) }
        if poseVerdict == .retake { rawIMU?.mark("walk_pose_retake", arTimestamp: timestamp) }
        if !poseChecking, anchorFailureReason == Self.poseCheckingText {
            anchorFailureReason = poseJumped ? Self.poseJumpedText : nil
        }
    }

    /// Accumulate 5 Hz camera poses from anchor to compute (developer mode
    /// only), so a future d_h derivation can be replayed from the walk track.
    private func collectPoseSampleIfNeeded(_ frame: ARDepthFrame) {
        guard rawCaptureEnabled, anchorPointWorld != nil else { return }
        // SAME GATE AS THE MEASUREMENT PATH. `frame.cameraPoseWorld` is a
        // transform in a world frame ARKit does not stand behind while
        // tracking is down, and the replay re-derives d_h from this trail —
        // an untracked pose entering it unmarked is the measurement bug one
        // more time, in the research artifact instead of on screen. A gap in
        // `t_ms` says "nothing was seen here", which is true; a sample says
        // "the camera was here", which is not.
        guard trackingLive else { return }
        // Deliberately NOT widened like `observeWalkIntegrity`: this trail is
        // the record of the WALK the replay re-derives d_h from, and it ends
        // when the measurement does.
        switch state {
        case .walking, .aimBaseArmed, .aimTopArmed, .aimTopCaptured: break
        default: return
        }
        guard recordPoseSamples.count < 600 else { return }        // ~2 min cap
        guard frame.timestamp - lastPoseSampleTime >= 0.2 else { return }
        lastPoseSampleTime = frame.timestamp
        let tMs = Int((frame.timestamp - recordAnchorTime) * 1000)
        recordPoseSamples.append((tMs: tMs, pose: frame.cameraPoseWorld))
    }

    /// The sighting angle (REQ-HGT-004): the elevation of the camera's
    /// forward axis above the gravity-aligned horizon, read from the tracked
    /// ARKit pose on every depth frame and pushed into `pitchBuffer`, so the
    /// base and top taps take a ±200 ms median of it. Android's
    /// `cameraForwardElevationRad()` is the same quantity from the ARCore
    /// pose: both platforms aim the ray through the on-screen reticle and
    /// measure that ray. Sampled only while the pose is tracked, for the
    /// same reason the walk readout is — an untracked transform is not a
    /// direction ARKit stands behind.
    private func samplePoseElevation(_ frame: ARDepthFrame) {
        guard trackingLive,
              HeightSampleFreshness.isRecent(ageSeconds: nowForPitchBuffer() - frame.timestamp) else { return }
        let c2 = frame.cameraPoseWorld.columns.2
        let fwd = SIMD3<Float>(-c2.x, -c2.y, -c2.z)
        let horiz = (fwd.x * fwd.x + fwd.z * fwd.z).squareRoot()
        let elevation = Double(atan2(fwd.y, horiz))
        guard elevation.isFinite else { return }
        pitchBuffer.append(timestamp: frame.timestamp,
                           pitchRad: elevation)
    }

    /// Retain the base-aim depth frame + reference RGB for the raw-capture
    /// bundle (developer mode only). Grabbed at the base tap so the stored
    /// aim frame matches the pitch the tangent method used.
    private func retainBaseAimFrame() {
        guard rawCaptureEnabled else { return }
        recordBaseFrame = session.latestDepthFrame
        let image = session.currentCameraImageJPEGSnapshot()
        recordBaseJPEG = image?.data; recordBaseImageMetadata = image?.metadata
    }

    /// Retain the top-aim depth frame + reference RGB (developer mode only).
    private func retainTopAimFrame() {
        guard rawCaptureEnabled else { return }
        recordTopFrame = session.latestDepthFrame
        let image = session.currentCameraImageJPEGSnapshot()
        recordTopJPEG = image?.data; recordTopImageMetadata = image?.metadata
    }

    /// Read the current ARKit camera translation in world space. Falls
    /// back through two sources in order:
    ///   1. `session.currentCameraWorldPosition` — published on every
    ///      ARFrame regardless of whether LiDAR is available, so this
    ///      works on non-LiDAR devices too.
    ///   2. `session.latestDepthFrame?.cameraPoseWorld` — secondary path
    ///      kept for preview / test sessions that only exercise depth.
    /// Returns nil before any frame has arrived, while ARKit reports
    /// `.notAvailable` — there is no pose then, only a transform collapsing
    /// toward the identity, and BOTH sources above carry it — and while it is
    /// RELOCALIZING, where the transform is real but expressed in a world
    /// frame that is being re-fitted and will jump. `.limited` for the other
    /// two reasons still returns a position: it is degraded, not absent, and
    /// it covers most of a real walk-off under canopy.
    private func currentCameraTranslation(validateHeightPose: Bool = false) -> SIMD3<Float>? {
        guard session.trackingStatus != .notAvailable,
              !session.isRelocalizing else {
            if validateHeightPose { _ = poseSpeedGuard.interrupt(); publishPoseVerdict() }
            return nil
        }
        let now = nowForPitchBuffer()
        if let p = session.currentCameraWorldPosition,
           let timestamp = session.cameraPositionTimestamp,
           HeightSampleFreshness.isRecent(ageSeconds: now - timestamp),
           p.x.isFinite, p.y.isFinite, p.z.isFinite {
            return !validateHeightPose || observePose(position: p, timestamp: timestamp, forTap: true) ? p : nil
        }
        if let frame = session.latestDepthFrame,
           HeightSampleFreshness.isRecent(ageSeconds: now - frame.timestamp) {
            let c = frame.cameraPoseWorld.columns.3
            guard c.x.isFinite, c.y.isFinite, c.z.isFinite else { return nil }
            let p = SIMD3<Float>(c.x, c.y, c.z)
            return !validateHeightPose || observePose(position: p, timestamp: frame.timestamp, forTap: true) ? p : nil
        }
        return nil
    }

    // MARK: - §4.4 transitions

    /// Step (a) — user touches phone to tree base and taps "Anchor Here".
    /// Caller supplies the current ARKit camera position so the anchor
    /// is placed in world frame.
    public func anchorHere(standingPointWorld: SIMD3<Float>) {
        anchorHere(anchorPointWorld: standingPointWorld,
                   standingPointWorld: standingPointWorld)
    }

    /// Richer overload that separates the tree-base anchor from the
    /// cruiser's current standing pose. Use this when the host has a
    /// screen-centre raycast — pass the hit world point as the anchor
    /// and the live camera pose as the standing point. The height
    /// algorithm only cares about the horizontal distance between them.
    public func anchorHere(anchorPointWorld: SIMD3<Float>,
                           standingPointWorld: SIMD3<Float>) {
        if measurementId == nil { guard beginFieldCapture() != nil else { return } }
        else { guard mayContinueFieldCapture() else { return } }
        self.anchorPointWorld = anchorPointWorld
        // Pin the trunk with a REAL ARKit anchor so its position is re-read
        // from ARKit's drift-corrected transform for the rest of the walk-off
        // (see `trunkAnchorID`). The raw point above stays as the seed and as
        // the non-ARKit fallback.
        if let previous = trunkAnchorID { session.removeWorldAnchor(id: previous) }
        trunkAnchorID = session.addWorldAnchor(at: anchorPointWorld,
                                               name: "forestix.heightAnchor")
        alphaTopRad = nil
        alphaBaseRad = nil
        standingOffsetFromAnchor = nil
        aimDriftM = nil
        topAimedOffset = nil
        baseAimedOffset = nil
        anchorFailureReason = nil
        // A fresh trunk starts a fresh integrity record — the previous tree's
        // dropout says nothing about this one.
        trackingLive = true
        trackingDroppedDuringWalk = false
        anchorLost = false
        poseSpeedGuard.reset()
        if trunkAnchorID != nil, session.currentCameraWorldPosition == standingPointWorld,
           let t = session.cameraPositionTimestamp, HeightSampleFreshness.isRecent(ageSeconds: nowForPitchBuffer()-t) {
            _ = poseSpeedGuard.observe(position: standingPointWorld, timestamp: t, trackedAnchor: anchorPointWorld)
        }
        publishPoseVerdict()
        anchorPoseStaleSince = nil
        lastMissingAnchorFrame = nil
        // Freeze the walk-panel reference values: "Initial dist" is the
        // camera→anchor horizontal distance at this instant, and the
        // camera position becomes the origin the "Walked back"
        // displacement is measured from (so it starts at 0.00).
        initialStandingOffset = standingPointWorld - anchorPointWorld
        initialDistanceM = horizontalDistance(from: standingPointWorld,
                                              to: anchorPointWorld)
        walkedBackMeters = 0
        // Raw-capture arm: reset the walk-track and freeze the anchor pose /
        // clock reference (developer mode only).
        recordPoseSamples.removeAll(keepingCapacity: true)
        lastPoseSampleTime = 0
        recordBaseFrame = nil; recordBaseJPEG = nil; recordBaseImageMetadata = nil
        recordTopFrame = nil; recordTopJPEG = nil; recordTopImageMetadata = nil
        recordAnchorPose = session.latestDepthFrame?.cameraPoseWorld ?? matrix_identity_float4x4
        recordAnchorTime = session.latestDepthFrame?.timestamp ?? 0
        if rawCaptureEnabled {
            rawIMU?.begin(id: measurementId!,arTimestamp: session.latestDepthFrame?.timestamp,
                          cameraPose: session.latestDepthFrame.map { RawCaptureMatrix.flat($0.cameraPoseWorld) })
            recordAnchorFrame = session.latestDepthFrame
            let image = session.currentCameraImageJPEGSnapshot()
            recordAnchorJPEG = image?.data; recordAnchorImageMetadata = image?.metadata
        }
        state = .anchorSet
        state = .walking
        // Seed the throttled walk panel AND the point it flushes from, so a
        // Continue tapped before the first depth frame of the walk still
        // freezes a d_h that belongs to this tree.
        pendingStandingPointWorld = standingPointWorld
        lastLiveHintUpdate = ProcessInfo.processInfo.systemUptime
        updateLiveHint(standingPointWorld: standingPointWorld)
        rebuildSceneMarkers()
    }

    /// Step (b) — refreshes `dhMeters` and `walkHintMeters` as the user
    /// walks back. Driven off the depth stream at 10 Hz, and flushed once
    /// more from the newest pose when Continue freezes d_h.
    public func updateLiveHint(standingPointWorld: SIMD3<Float>) {
        guard let anchor = anchorPointWorld else { return }
        let dx = standingPointWorld.x - anchor.x
        let dz = standingPointWorld.z - anchor.z
        dhMeters = sqrt(dx * dx + dz * dz)
        walkHintMeters = computeWalkHint(dh: dhMeters,
                                         expectedH: expectedHeightM)
        // Horizontal, like every other distance in the walk panel, so
        // Initial dist + Walked back ≈ Total distance on a straight
        // walk-off.
        if let origin = initialStandingOffset {
            walkedBackMeters = horizontalDistance(from: standingPointWorld,
                                                  to: anchor + origin)
        }
    }

    /// User decides they've walked far enough and tapped Continue.
    /// Base-first: from eye level you tilt DOWN to the base, then sweep UP
    /// to the top in one continuous motion — less device rotation than
    /// top-then-base, so we arm the BASE aim first.
    public func continueToAimTop() {
        guard mayContinueFieldCapture() else { return }
        guard !poseChecking, !poseJumped else { return }
        guard state == .walking, anchorPointWorld != nil else { return }
        // d_h freezes here, so it has to be the distance AT THE TAP. The walk
        // panel is published at 10 Hz; the standing point behind it is
        // current to the last depth frame.
        if let standing = pendingStandingPointWorld {
            updateLiveHint(standingPointWorld: standing)
        }
        state = .aimBaseArmed
    }

    /// Step (c) — Aim BASE tap (FIRST). α_base = median pitch over ±200 ms.
    /// Locks the standing pose here (both angles must be measured from the
    /// same spot — see §7.2). `aimedAtWorld` seeds the base marker.
    public func captureBase(at tapTime: TimeInterval,
                            standingPointWorld: SIMD3<Float>,
                            aimedAtWorld: SIMD3<Float>? = nil) {
        guard mayContinueFieldCapture() else { return }
        guard state == .walking || state == .aimBaseArmed, anchorPointWorld != nil else { return }
        guard !poseChecking, !poseJumped else { return }
        guard let median = resilientMedianPitch(tapTime: tapTime) else {
            anchorFailureReason = "A recent camera angle is required. Aim again, then tap +."
            return
        }
        // A successful retry supersedes the earlier sighting refusal. Clear
        // only after all guards pass; missing input must keep its warning.
        anchorFailureReason = nil
        alphaBaseRad = Float(median)
        // The first tap after walking is the BASE sighting itself. No
        // intermediate Continue tap and no automatic capture while moving.
        updateLiveHint(standingPointWorld: standingPointWorld)
        alphaBaseSampleCount = pitchBuffer.sampleCount(centeredOn: tapTime)
        standingOffsetFromAnchor = anchorPointWorld.map { standingPointWorld - $0 }
        baseAimedOffset = anchorPointWorld.map { a in
            (aimedAtWorld ?? a) - a
        }
        recordBasePose = session.latestDepthFrame?.cameraPoseWorld ?? matrix_identity_float4x4
        rawIMU?.mark("base",arTimestamp: tapTime,cameraPose: RawCaptureMatrix.flat(recordBasePose))
        retainBaseAimFrame()
        state = .aimTopArmed
        rebuildSceneMarkers()
    }

    /// Step (d) — Aim TOP tap (SECOND). α_top = median pitch over ±200 ms.
    /// Triggers estimation. `aimedAtWorld` seeds the top marker.
    public func captureTop(at tapTime: TimeInterval,
                           aimedAtWorld: SIMD3<Float>? = nil) {
        guard mayContinueFieldCapture() else { return }
        guard state == .aimTopArmed, anchorPointWorld != nil,
              alphaBaseRad != nil, standingPointWorldAtAimTop != nil
        else { return }
        guard !poseChecking, !poseJumped else { return }
        guard let median = resilientMedianPitch(tapTime: tapTime) else {
            anchorFailureReason = "A recent camera angle is required. Aim again, then tap +."
            return
        }
        anchorFailureReason = nil
        alphaTopRad = Float(median)
        alphaTopSampleCount = pitchBuffer.sampleCount(centeredOn: tapTime)
        topAimedOffset = anchorPointWorld.map { a in
            (aimedAtWorld ?? a) - a
        }
        recordTopPose = session.latestDepthFrame?.cameraPoseWorld ?? matrix_identity_float4x4
        rawIMU?.mark("top",arTimestamp: tapTime,cameraPose: RawCaptureMatrix.flat(recordTopPose))
        retainTopAimFrame()
        compute()
        rebuildSceneMarkers()
    }

    /// Tries the strict 400 ms window first (matches the spec), then
    /// falls back to a wider 1200 ms window, then refuses. Never reuse an
    /// old angle for a new sighting after tracking has stopped.
    private func resilientMedianPitch(tapTime: TimeInterval) -> Double? {
        if let m = pitchBuffer.medianPitch(centeredOn: tapTime) { return m }
        if let m = pitchBuffer.medianPitch(centeredOn: tapTime,
                                           windowMs: 1200) { return m }
        return nil
    }

    /// Button-handler entry for the Anchor Here tap. The cruiser stands
    /// 1–3 m from the tree, aims the screen-centre crosshair at the
    /// trunk at EYE LEVEL (≈ chest height on the trunk), and taps. The
    /// LiDAR mesh raycast (`screenCenterHit`) returns the 3D world
    /// position of that trunk point — that becomes the anchor. The
    /// cruiser then walks back further to do Aim Top / Aim Base.
    ///
    /// Why eye level (not the trunk base):
    ///   • A horizontal ray hits the trunk surface near-perpendicular,
    ///     giving the LiDAR its highest depth confidence.
    ///   • No risk of the ray skimming past the trunk and hitting the
    ///     ground / leaf litter / undergrowth instead.
    ///   • Mesh density is consistently good on the upright stem;
    ///     trunk-ground transitions are noisier (vegetation, buttress).
    ///   • IMU pitch noise (~0.3°) translates to vertical-only error
    ///     for a level ray, so d_h is unaffected.
    /// Only the anchor's XZ is used in d_h — the Y is dropped — so
    /// aiming at any height on the trunk gives the same horizontal
    /// distance once the cruiser walks back. Eye level is just the
    /// cleanest LiDAR target.
    ///
    /// Why this beats the older "touch phone to bark" interaction:
    ///   • No bending. Cruiser stays standing for the entire flow.
    ///   • Works on slope, in vegetation, and around buttresses where
    ///     physically reaching the trunk is awkward.
    ///   • Uses the LiDAR data we already have. The raycast is robust
    ///     at 1–3 m distance (the previous concern about the ray
    ///     hitting the back of the trunk was a point-blank-only issue).
    ///
    /// Anchor range gate: the tap is an inert no-op — matching the other
    /// pre-armed inert "+" states — whenever the raycast missed (no LiDAR
    /// mesh / plane in that direction yet, sky) or the hit is beyond
    /// `anchorMaxRangeM`, where depth is unreliable. The anchor-stage status
    /// line continuously shows "Move closer — stand within 5 m of the trunk,
    /// then tap +." in exactly those conditions, so no banner fires for them.
    /// Refusing the anchor is much better than silently substituting the
    /// camera position, which would leave the trunk-to-cruiser offset baked
    /// into d_h as a systematic bias.
    ///
    /// A MISSING CAMERA POSE IS NOT ONE OF THE INERT CASES, and it used to be
    /// folded in with them. `currentCameraTranslation()` returns nil right
    /// through `.limited(.relocalizing)` — the common field state, not the
    /// rare one — and nothing on the anchor stage mentions tracking: the
    /// integrity block in `statusText` covers the walk states only (so does
    /// Android's), so the screen went on reading "Aim at the trunk at eye
    /// level, then tap +." while the "+" did nothing, tap after tap, with no
    /// reason given. It now says so, in the same order and the same sentence
    /// Android uses at the matching point (`HeightScanScreen.kt`, Stage.ANCHOR:
    /// missing hit → inert, missing pose → this banner).
    public func anchorHereNow(screenCenterHit: SIMD3<Float>? = nil,
                              hitType: String = "unknown",
                              rangeRejection: MeasurementTargetRange.Rejection? = nil) {
        if measurementId != nil { guard mayContinueFieldCapture() else { return } }
        guard let id = measurementId ?? beginFieldCapture() else { return }
        var placed = false
        defer {
            if !placed {
                onFieldCaptureEvent?(.refused(id: id,reason: anchorFailureReason ?? "anchor_hit_unavailable",ai: nil))
                measurementId = nil
            }
        }
        guard let anchor = screenCenterHit else {
            if rangeRejection == .tooClose { anchorFailureReason = MeasurementTargetRange.tooCloseMessage(imperial: unitSystem == .imperial) }
            return
        }
        guard let cam = currentCameraTranslation() else {
            anchorFailureReason = Self.cameraNotReadyText
            return
        }
        if let reason = MeasurementTargetRange.rejection(distanceMeters: simd_distance(cam, anchor),maximumMeters: Self.anchorMaxRangeM) {
            if reason == .tooClose { anchorFailureReason = MeasurementTargetRange.tooCloseMessage(imperial: unitSystem == .imperial) }
            return
        }
        recordAnchorHitType = hitType
        anchorHere(anchorPointWorld: anchor,
                   standingPointWorld: cam)
        placed = true
    }

    /// Lets the host clear `anchorFailureReason` from a banner-dismiss
    /// gesture without driving a full `retake()`.
    public func clearAnchorFailure() {
        anchorFailureReason = nil
    }

    /// Button-handler entry for Aim Top. Uses the current camera pose +
    /// the current timestamp to drive the IMU median. `screenCenterHit`,
    /// when non-nil, seeds the top-marker position.
    ///
    /// Timestamp MUST match the CMDeviceMotion clock — those samples are
    /// stamped with `ProcessInfo.systemUptime` (seconds since boot), NOT
    /// `Date().timeIntervalSinceReferenceDate` (seconds since 2001).
    ///
    /// Bails with a banner if the ARKit camera pose isn't available.
    /// The previous `?? .zero` fallback would silently set the standing
    /// point to the world origin — anchor.xz could be tens of metres
    /// from the origin in any non-fresh session, which inflated d_h by
    /// 10–100× and produced absurd heights (e.g. a desk at 2 m showing
    /// up as 100 m+) instead of an honest "tracking not ready" message.
    public func captureTopNow(screenCenterHit: SIMD3<Float>? = nil) {
        guard mayContinueFieldCapture() else { return }
        let previousGeneration = resultGeneration
        defer {
            if previousGeneration == resultGeneration, let measurementId {
                onFieldCaptureEvent?(.stageRefused(id: measurementId,stage: "top",reason: anchorFailureReason ?? "top_sighting_unavailable"))
            }
        }
        // No trunk anchor left = no d_h, and d_h is the whole scale of H.
        // Refusing here is the only honest branch; the stale anchor point
        // would still produce a confident-looking number.
        guard !anchorLost else {
            anchorFailureReason = Self.anchorLostText
            return
        }
        // A pose that has already run away leaves d_h frozen at whatever it
        // read before the runaway, which is not the distance the cruiser is
        // standing at. Same shape of refusal as the lost anchor, and for the
        // same reason: the stale number would still produce a confident
        // -looking height (field round 10).
        guard !poseJumped else {
            anchorFailureReason = Self.poseJumpedText
            return
        }
        // HOW FAR THE INSTRUMENT MOVED between the two sightings.
        //
        // The §7.2 tangent formula assumes both angles were taken from ONE
        // point: H = d_h(tan α_top − tan α_base). The standing pose is
        // locked at the BASE aim and α_top is read from wherever the camera
        // is now, so a cruiser who raises the phone or shifts a foot while
        // finding the treetop measures a tree that does not exist. The error
        // is roughly the vertical movement one-for-one, plus the horizontal
        // movement scaled by (tree height / d_h) — at 10 m from a 20 m tree
        // a 20 cm step is a 40 cm error, which is inside nothing this app
        // claims. Measured here and RECORDED — on the reading, in the
        // research CSV (`aim_drift_m`) and in the raw-capture manifest. It
        // is no longer shown in the field: the cruiser asked for the panel
        // warning to go, and the reading was never refused on it anyway.
        // The number still has to exist, because the accuracy study carries
        // it in the height error budget (median 0.31 m on iOS, ≈2.8 % of H).
        //
        // THE LIVE POSE IS REQUIRED, not merely nice to have — it used to be
        // optional here, and only here, which is what let a relocalization
        // between the two sightings through. α_top is the elevation of the
        // tracked camera pose (the same quantity Android's
        // `cameraForwardElevationRad()` reads) and is sampled only while
        // tracking is live, but the tap itself must still refuse when the
        // pose is gone — the base tap next door already does. And d_h lives
        // in that frame: the standing
        // point was locked at the base tap and is never re-fitted, so a re-fit
        // in between rescales H by whatever it moved. Same sentence as the base
        // tap and the anchor tap, and the same one Android shows.
        guard let now = currentCameraTranslation(validateHeightPose: true) else {
            anchorFailureReason = poseJumped ? Self.poseJumpedText : poseChecking ? Self.poseCheckingText : Self.cameraNotReadyText
            return
        }
        if [screenCenterHit,anchorPointWorld].compactMap({ $0 }).contains(where: {
            MeasurementTargetRange.rejection(distanceMeters: simd_distance(now,$0)) != nil
        }) {
            anchorFailureReason = MeasurementTargetRange.tooCloseMessage(imperial: unitSystem == .imperial)
            return
        }
        if let locked = standingPointWorldAtAimTop {
            aimDriftM = simd_distance(locked, now)
        } else {
            aimDriftM = nil
        }
        captureTop(at: nowForPitchBuffer(),
                   aimedAtWorld: screenCenterHit)
    }

    /// Button-handler entry for Aim Base (the FIRST aim). Captures the
    /// standing pose used for both angles. Same clock convention as
    /// `captureTopNow()`.
    public func captureBaseNow(screenCenterHit: SIMD3<Float>? = nil) {
        guard mayContinueFieldCapture() else { return }
        defer {
            if state == .walking || state == .aimBaseArmed, let measurementId {
                onFieldCaptureEvent?(.stageRefused(id: measurementId,stage: "base",reason: anchorFailureReason ?? "base_sighting_unavailable"))
            }
        }
        // Same two refusals as the top aim — see `captureTopNow`.
        guard !anchorLost else {
            anchorFailureReason = Self.anchorLostText
            return
        }
        guard !poseJumped else {
            anchorFailureReason = Self.poseJumpedText
            return
        }
        guard let p = currentCameraTranslation(validateHeightPose: true) else {
            anchorFailureReason = poseJumped ? Self.poseJumpedText : poseChecking ? Self.poseCheckingText : Self.cameraNotReadyText
            return
        }
        if [screenCenterHit,anchorPointWorld].compactMap({ $0 }).contains(where: {
            MeasurementTargetRange.rejection(distanceMeters: simd_distance(p,$0)) != nil
        }) {
            anchorFailureReason = MeasurementTargetRange.tooCloseMessage(imperial: unitSystem == .imperial)
            return
        }
        captureBase(at: nowForPitchBuffer(),
                    standingPointWorld: p,
                    aimedAtWorld: screenCenterHit)
    }

    /// Monotonic clock matching `CMDeviceMotion.timestamp`. Keep one
    /// source so every tap and every sample agree.
    private func nowForPitchBuffer() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    /// Test/preview hook: push α_base directly (FIRST), skipping the sample buffer.
    public func captureBaseDirect(alphaBaseRad: Float,
                                  standingPointWorld: SIMD3<Float>) {
        guard mayContinueFieldCapture() else { return }
        guard state == .aimBaseArmed, anchorPointWorld != nil else { return }
        self.alphaBaseRad = alphaBaseRad
        // Same re-basing as the real base tap — a test hook that stored an
        // absolute point would be testing a path the app no longer has.
        standingOffsetFromAnchor = anchorPointWorld.map { standingPointWorld - $0 }
        recordBasePose = session.latestDepthFrame?.cameraPoseWorld ?? matrix_identity_float4x4
        retainBaseAimFrame()
        state = .aimTopArmed
        rebuildSceneMarkers()
    }

    /// Test/preview hook: push α_top directly (SECOND), skipping the IMU.
    public func captureTopDirect(alphaTopRad: Float) {
        guard mayContinueFieldCapture() else { return }
        guard state == .aimTopArmed, anchorPointWorld != nil,
              alphaBaseRad != nil, standingPointWorldAtAimTop != nil
        else { return }
        self.alphaTopRad = alphaTopRad
        recordTopPose = session.latestDepthFrame?.cameraPoseWorld ?? matrix_identity_float4x4
        retainTopAimFrame()
        compute()
        rebuildSceneMarkers()
    }

    public func retake() {
        rawIMU?.pause(); rawIMU = nil
        recordAnchorFrame = nil; recordAnchorJPEG = nil; recordAnchorImageMetadata = nil
        if let measurementId { onFieldCaptureEvent?(.abandoned(id: measurementId,reason: "retake")) }
        measurementId = nil
        anchorPointWorld = nil
        // Release the ARKit trunk anchor with the rest of the geometry — a
        // new measurement must pin its own trunk, never inherit the last one.
        if let id = trunkAnchorID { session.removeWorldAnchor(id: id) }
        trunkAnchorID = nil
        trackingLive = true
        trackingDroppedDuringWalk = false
        anchorLost = false
        poseSpeedGuard.reset()
        publishPoseVerdict()
        anchorPoseStaleSince = nil
        alphaTopRad = nil
        alphaBaseRad = nil
        standingOffsetFromAnchor = nil
        aimDriftM = nil
        topAimedOffset = nil
        baseAimedOffset = nil
        result = nil
        dhMeters = 0
        walkHintMeters = 0
        initialStandingOffset = nil
        initialDistanceM = 0
        walkedBackMeters = 0
        alphaTopSampleCount = 0
        alphaBaseSampleCount = 0
        anchorFailureReason = nil
        recordPoseSamples.removeAll(keepingCapacity: true)
        lastPoseSampleTime = 0
        recordBaseFrame = nil; recordBaseJPEG = nil; recordBaseImageMetadata = nil
        recordTopFrame = nil; recordTopJPEG = nil; recordTopImageMetadata = nil
        lastCaptureOutcome = nil
        // The previous bundle is no longer "the capture on screen" — a truth
        // typed after a retake must not land on the abandoned measurement.
        lastRecordedBundleID = nil
        state = .idle
        updateInertialRecording()
        rebuildSceneMarkers()
    }

    /// A computed height is ALWAYS acceptable, whatever the tier. It used to
    /// be gated on `confidence != .red`, which meant a red fit could never be
    /// committed at all — the cruiser was left with Retake and Manual and no
    /// way to keep a number the geometry had actually produced, and (developer
    /// mode) no way to attach a typed truth to exactly the hard cases the
    /// algorithm comparison needs. The tier is NOT laundered by this: `result`
    /// keeps its red, and so do Tree.heightConfidence, the research CSV row
    /// and the raw-capture manifest.
    ///
    /// What is still refused is a result that is not a measurement — see
    /// `HeightEstimator.canAccept`.
    public func accept() {
        guard let r = result, HeightEstimator.canAccept(r) else { return }
        state = .accepted
    }

    /// Raw adoption is confirmed only after the application's durable save.
    public func confirmResultStored(id: String) {
        guard measurementId == id, lastRecordedBundleID == id else { return }
        markLastBundleAccepted()
    }

    /// Whether the result on screen may be committed — drives the Accept
    /// button's enabled state in both result stages.
    public var canAcceptResult: Bool {
        guard let r = result else { return false }
        return HeightEstimator.canAccept(r)
    }

    /// The host could NOT store the accepted reading. Drop back to the result
    /// panel so the value is still on screen and Accept is tappable again —
    /// the alternative (sitting in `.accepted`, which renders no actions)
    /// would hide a lost measurement behind a dead end.
    ///
    /// Returns to whichever result stage the Accept came from, mirroring
    /// `compute()`'s routing: a red fit must land back on `.rejected`, which
    /// is the stage carrying Manual alongside Retake and Accept.
    public func acceptFailed() {
        guard state == .accepted, let r = result else { return }
        state = (r.confidence == .red) ? .rejected : .computed
    }

    public func enterManualEntry() {
        state = .manualEntry
        updateInertialRecording()
    }

    /// The unit system the cruiser is working in, kept in sync by the screen.
    ///
    /// Two uses, and they must be the same value: the manual-entry field
    /// prompts for FEET under imperial (the typed number used to be stored
    /// straight into `heightM`, a 3.28x corruption), and the estimator quotes
    /// its ± band in these units so a band never arrives in metres beside a
    /// height in feet.
    public var unitSystem: UnitSystem = .metric

    public func submitManualEntry() {
        guard let typed = TruthInput.parsePositive(manualHeightM) else { return }
        let metres = unitSystem == .imperial
            ? Units.feetToMeters(typed) : typed
        // SAME floor as the AR path (`HeightEstimator.minHMeters`, 0.3 m),
        // read from the estimator so the two can never drift apart again.
        // This used to be a hard-coded 1.3 m, which survived the round that
        // dropped the AR floor to 0.3 m — leaving a 0.8 m seedling that the
        // walk-off flow measures happily but that the cruiser could not type
        // in, with the Save button simply doing nothing and no explanation.
        // Imperial input is still converted to metres BEFORE the comparison,
        // so the floor means the same physical height in either unit system.
        guard metres >= Double(HeightEstimator.minHMeters) else { return }
        guard let id = beginFieldCapture(typed: true) else { return }
        var ai = FieldAIProvenance(); ai.reason = "typed_measurement"
        onFieldCaptureEvent?(.result(id: id,value: Double(Float(metres)),sigma: nil,valid: true,reason: nil,ai: ai))
        let m = Float(metres)
        result = HeightResult(
            heightM: m,
            dHm: 0,
            alphaTopRad: 0,
            alphaBaseRad: 0,
            // A typed height has NO propagated σ — there is no baseline and
            // no aim angles to propagate. Recording nil says exactly that;
            // the 0 that used to sit here claimed the cruiser's guess was
            // exact, in the same field the tangent σ_H is stored in.
            sigmaHm: nil,
            confidence: .yellow,
            method: .manualEntry,
            rejectionReason: nil)
        state = .accepted
    }

    // MARK: - Estimation

    private func compute() {
        guard mayContinueFieldCapture() else { return }
        guard let anchor = anchorPointWorld,
              let at = alphaTopRad,
              let ab = alphaBaseRad,
              let standing = standingPointWorldAtAimTop
        else { return }
        let input = HeightMeasureInput(
            anchorPointWorld: anchor,
            standingPointWorld: standing,
            alphaTopRad: at,
            alphaBaseRad: ab,
            // Field fix: the `.limited`-tracking latch that used to feed
            // this flag fired on nearly every real walk-off (canopy +
            // walking flap ARKit tracking constantly) and red-rejected
            // good measurements. The Height flow now always reports
            // normal tracking; the remaining guards (d_h, aim angles,
            // H range, σ ratio) still gate quality.
            trackingStateWasNormalThroughout: true,
            projectCalibration: calibration,
            // Display units only — the estimator quotes its ± band in them.
            // Nothing computed or stored changes.
            unitSystem: unitSystem)
        let r = HeightEstimator.estimate(input: input)
        result = r
        // `.rejected` is the RED-TIER result stage, not a dead end: it
        // renders the same result panel (value + inline reason + the
        // developer truth field) and its action row offers Accept
        // alongside Retake and Manual. The tier itself is untouched.
        state = (r.confidence == .red) ? .rejected : .computed
        // Bumped LAST, once the result and the stage are both settled, so a
        // screen watching it sees a finished measurement. It is the "a new
        // height just landed" edge — distinct from the state, which
        // `acceptFailed()` also moves without producing a new measurement.
        // The Diameter twin does exactly this at the end of
        // `finalizeCapture()`.
        resultGeneration &+= 1
        if let measurementId {
            onFieldCaptureEvent?(.result(id: measurementId,value: Double(r.heightM),sigma: r.sigmaHm.map(Double.init),
                valid: canAcceptResult,reason: r.rejectionReason,ai: FieldAIProvenance()))
        }
        recordRawHeightIfNeeded(result: r, anchor: anchor, standing: standing,
                                alphaTop: at, alphaBase: ab)
    }

    /// Serialize the raw-capture bundle for this height compute (developer
    /// mode only). Off the main actor — pure estimator + IO over Sendable
    /// snapshots; only the bundle id returns to the main actor.
    private func recordRawHeightIfNeeded(result r: HeightResult,
                                         anchor: SIMD3<Float>,
                                         standing: SIMD3<Float>,
                                         alphaTop: Float,
                                         alphaBase: Float) {
        // A NEW compute supersedes the previous bundle on every path below,
        // the failing ones included — never leave the id pointing at the
        // PREVIOUS tree's bundle (DBH sibling carries the same guard).
        lastRecordedBundleID = nil
        guard rawCaptureEnabled else { return }
        let anchorPose = recordAnchorPose
        let hitType = recordAnchorHitType
        let distance = initialDistanceM
        let basePose = recordBasePose
        let topPose = recordTopPose
        let dh = r.dHm
        let samples = recordPoseSamples
        // Latched for the whole walk-off — the same fact the result panel warns
        // about and the research CSV row carries.
        let dropped = trackingDroppedDuringWalk
        let cal = calibration
        let ctx = rawCaptureContext
        let gps = rawCaptureGPS
        let baseFrame = recordBaseFrame
        let baseJPEG = recordBaseJPEG
        let topFrame = recordTopFrame
        let topJPEG = recordTopJPEG
        let baseImageMetadata = recordBaseImageMetadata; let topImageMetadata = recordTopImageMetadata
        let inertial = rawIMU?.finish()
        rawIMU = nil
        let anchorFrame = recordAnchorFrame, anchorJPEG = recordAnchorJPEG
        let anchorImageMetadata = recordAnchorImageMetadata
        rawObservationTask?.cancel(); rawObservationTask = nil
        session.setRawHeightEvidence(client: arClientID,enabled: false)
        guard let id = measurementId else { lastCaptureOutcome = .failed(reason: "measurement identity unavailable"); return }
        lastRecordedBundleID = id
        lastCaptureOutcome = nil
        let captured = RawCaptureEvidence(measurementId: id,resultSeconds: ProcessInfo.processInfo.systemUptime,
            displayedResult: .init(value: Double(r.heightM),sigma: r.sigmaHm.map(Double.init),tier: r.confidence.rawValue,
                method: r.method.rawValue,valid: HeightEstimator.canAccept(r)))
        let fieldEvent = onFieldCaptureEvent
        let publish: @MainActor @Sendable (RawCaptureOutcome,Double?,String?) -> Void = { [weak self] outcome,replayed,status in
            if self?.measurementId == id { self?.lastCaptureOutcome = outcome }
            switch outcome {
            case .saved: fieldEvent?(.raw(id: id,status: .saved,reason: status.flatMap { $0 == "pass" ? nil : "original_input_replay_"+$0 },replayValue: replayed))
            case .failed(let reason): fieldEvent?(.raw(id: id,status: .failed,reason: reason,replayValue: nil))
            }
        }
        PendingWorkRegistry.rawCapture.submit {
            let outcome = RawCaptureRecorder.recordHeight(
                id: id,
                anchorWorld: anchor, anchorHitType: hitType,
                anchorDistanceM: distance, anchorPose: anchorPose,
                basePitchRad: alphaBase, baseStanding: standing,
                baseRotationPose: basePose,
                topPitchRad: alphaTop, topPose: topPose,
                dHM: dh, poseSamples: samples,
                trackingDropped: dropped,
                calibration: cal, context: ctx, gps: gps,
                baseFrame: baseFrame, baseJPEG: baseJPEG,
                topFrame: topFrame, topJPEG: topJPEG,baseImageMetadata: baseImageMetadata,
                topImageMetadata: topImageMetadata,captureEvidence: captured,
                inertial: inertial,anchorFrame: anchorFrame,anchorJPEG: anchorJPEG,anchorImageMetadata: anchorImageMetadata)
            let proof = RawCaptureStore.loadManifest(id: id)?.captureEvidence
            await publish(outcome,proof?.replayValue,proof?.replayStatus)
        }
    }

    /// Stamp `operator_accepted` on the bundle the cruiser just confirmed.
    /// Safe before the writer has finished — the store parks it.
    private func markLastBundleAccepted() {
        guard rawCaptureEnabled, let id = lastRecordedBundleID else { return }
        PendingWorkRegistry.rawCapture.submit {
            _ = RawCaptureStore.markAccepted(id: id)
        }
    }

    // MARK: - Scene marker geometry

    /// Rebuilds the three world-anchored markers that visualise the
    /// measurement. Called on every state transition that adds or
    /// clears one of the reference points.
    ///
    /// Geometry:
    /// • Anchor marker — exact `anchorPointWorld` (the tree-base pose
    ///   captured when the cruiser touched the phone to the stem).
    /// • Top marker — same XZ as the anchor, elevated by
    ///   `standing.y + d_h · tan(α_top)`. The top of the tree sits
    ///   directly above the base, so the two share a horizontal
    ///   position; only the Y differs by the instrument-triangle rise.
    /// • Base marker — same shape, using `α_base`. Lands near ground
    ///   level when the cruiser correctly aimed at the tree base.
    /// Radius of the anchor / top / base aim spheres, at the scaling
    /// reference distance (`ARCameraView.scaleReferenceM`, 2.5 m).
    ///
    /// FIELD REPORT 2 — was 0.08. Together with the sub-linear distance
    /// scaling this makes the far-field marker roughly a third of the
    /// on-screen area it used to cover, which is the difference between
    /// pointing AT a treetop and painting over it. Near-field it is a
    /// quarter smaller and still an easy target to see against foliage.
    private static let aimMarkerRadiusM: Float = 0.06

    private func rebuildSceneMarkers() {
        var markers: [ARSceneMarker] = []

        if let anchor = anchorPointWorld {
            markers.append(ARSceneMarker(
                id: Self.anchorMarkerId,
                worldPosition: anchor,
                shape: .sphere(radiusM: Self.aimMarkerRadiusM),
                colorRGBA: SIMD4(1.00, 0.30, 0.30, 1.00),
                scalesWithDistance: true))  // red
        }

        // Prefer the raycast hit if the host supplied one — that's the
        // exact pixel the cruiser was pointing at. Otherwise compute a
        // fallback position on the anchor's vertical axis at the
        // α-derived height (still visible, just less pixel-accurate).
        if let alphaTop = alphaTopRad {
            let position: SIMD3<Float>? = {
                if let d = topAimedOffset, let a = anchorPointWorld { return a + d }
                if let anchor = anchorPointWorld,
                   let standing = standingPointWorldAtAimTop {
                    let dh = horizontalDistance(from: standing, to: anchor)
                    let y = standing.y + dh * tan(alphaTop)
                    return SIMD3<Float>(anchor.x, y, anchor.z)
                }
                return nil
            }()
            if let p = position {
                markers.append(ARSceneMarker(
                    id: Self.topMarkerId,
                    worldPosition: p,
                    shape: .sphere(radiusM: Self.aimMarkerRadiusM),
                    colorRGBA: SIMD4(1.00, 0.85, 0.15, 1.00),
                    scalesWithDistance: true))  // yellow
            }
        }

        if let alphaBase = alphaBaseRad {
            let position: SIMD3<Float>? = {
                if let d = baseAimedOffset, let a = anchorPointWorld { return a + d }
                if let anchor = anchorPointWorld,
                   let standing = standingPointWorldAtAimTop {
                    let dh = horizontalDistance(from: standing, to: anchor)
                    let y = standing.y + dh * tan(alphaBase)
                    return SIMD3<Float>(anchor.x, y, anchor.z)
                }
                return nil
            }()
            if let p = position {
                markers.append(ARSceneMarker(
                    id: Self.baseMarkerId,
                    worldPosition: p,
                    shape: .sphere(radiusM: Self.aimMarkerRadiusM),
                    colorRGBA: SIMD4(0.25, 0.85, 0.35, 1.00),
                    scalesWithDistance: true))  // green
            }
        }

        sceneMarkers = markers
    }

    private func horizontalDistance(from a: SIMD3<Float>,
                                    to b: SIMD3<Float>) -> Float {
        let dx = a.x - b.x
        let dz = a.z - b.z
        return (dx * dx + dz * dz).squareRoot()
    }

    // MARK: - Walk-hint geometry

    /// Returns the signed distance the user should still travel. Aims for
    /// the §7.2 sweet spot `0.6·H ≤ d_h ≤ 1.0·H`. When inside the band we
    /// return 0 so the UI can render "You're set" rather than "move X m".
    static func computeWalkHint(dh: Float, expectedH: Float) -> Float {
        let lo = 0.6 * expectedH
        let hi = 1.0 * expectedH
        if dh < lo { return lo - dh }
        if dh > hi { return hi - dh }           // negative → walk forward
        return 0
    }

    private func computeWalkHint(dh: Float, expectedH: Float) -> Float {
        Self.computeWalkHint(dh: dh, expectedH: expectedH)
    }
}

// MARK: - Preview / snapshot factories

public extension HeightScanViewModel {

    static func preview(
        state: State,
        result: HeightResult? = nil,
        dhMeters: Float = 0,
        walkHintMeters: Float = 0,
        expectedHeightM: Float = 30,
        initialDistanceM: Float = 0,
        walkedBackMeters: Float = 0
    ) -> HeightScanViewModel {
        let vm = HeightScanViewModel(calibration: ProjectCalibration.identity)
        vm.applyPreview(
            state: state,
            result: result,
            dhMeters: dhMeters,
            walkHintMeters: walkHintMeters,
            expectedHeightM: expectedHeightM,
            initialDistanceM: initialDistanceM,
            walkedBackMeters: walkedBackMeters)
        return vm
    }

    func applyPreview(
        state: State,
        result: HeightResult?,
        dhMeters: Float,
        walkHintMeters: Float,
        expectedHeightM: Float,
        initialDistanceM: Float = 0,
        walkedBackMeters: Float = 0
    ) {
        self.state = state
        self.result = result
        self.dhMeters = dhMeters
        self.walkHintMeters = walkHintMeters
        self.expectedHeightM = expectedHeightM
        self.initialDistanceM = initialDistanceM
        self.walkedBackMeters = walkedBackMeters
    }
}
