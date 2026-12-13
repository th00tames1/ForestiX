// Bridge that lets Compose callers fire a screen-centre raycast against
// the live ARCore frame — the Android analogue of iOS ARCenterRaycaster +
// the camera-position / projection helpers used across the AR screens.
//
// ARCore's `Frame.hitTest(x, y)` already walks depth points (when the
// Depth API is enabled, the rough equivalent of iOS LiDAR scene-mesh
// raycasting) and detected planes, returning results ordered nearest-
// first. That replaces the hand-rolled Moller-Trumbore mesh walk on iOS
// with one stable platform call.

package com.hcjeong.forestix.ar

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.google.ar.core.Coordinates2d
import com.google.ar.core.DepthPoint
import com.google.ar.core.Frame
import com.google.ar.core.Plane
import com.google.ar.core.Point
import com.google.ar.core.Session
import com.google.ar.core.TrackingState
import com.hcjeong.forestix.common.HeightSampleFreshness
import com.hcjeong.forestix.sensors.ArDepthFrame
import com.hcjeong.forestix.sensors.DbhDepthInputPolicy
import com.hcjeong.forestix.sensors.DbhDepthTrace
import com.hcjeong.forestix.sensors.RawHeightSighting
import com.hcjeong.forestix.common.MeasurementTargetRange
import kotlinx.serialization.json.*
import java.nio.ByteOrder
import java.util.Locale
import kotlin.math.sqrt

// The aim-offset instrument that used to live here (an `OpticalAxisProbe`
// reporting where the lens principal point lands against the view centre) is
// gone: it was built to settle whether the height anchor sphere sits off the
// crosshair, it was tested on device, and the answer was that it does not.
// Nothing measured, stored or exported ever read it.

class ArController {

    @Volatile var frame: Frame? = null
        internal set
    @Volatile private var heightFrame: Pair<HeightCameraSnapshot, Long>? = null
    @Volatile private var lastFrameReceivedNanos: Long = 0L
    private val dbhDepthTrace = DbhDepthTrace()
    private val pendingCameraInputs = java.util.concurrent.atomic.AtomicInteger(0)
    @Volatile var session: Session? = null
        internal set

    /// Viewport in pixels — updated by ArCameraView so screen-centre and
    /// world->screen projection use the right dimensions.
    @Volatile var viewWidthPx: Int = 0
    @Volatile var viewHeightPx: Int = 0

    /// True when the running session supports the Depth API — the closest
    /// Android equivalent of "device has LiDAR". Picks Distance's raw-vs-
    /// smoothed path, gates normal-mode DBH scanning, and enables the
    /// dev-only DBH method selector's Depth segment. Backed by Compose
    /// snapshot state so a Composable reading it recomposes when the
    /// session reports depth support.
    var supportsDepth: Boolean by mutableStateOf(false)
        internal set

    /// True once the running session has actually REPORTED depth capability
    /// — supportsDepth defaults to false before the session configures, so
    /// UI that blocks on missing depth (normal-mode DBH) must wait for this
    /// or it would flash the blocker on capable devices during AR startup.
    var depthSupportKnown: Boolean by mutableStateOf(false)
        internal set

    /// When true (LiDAR mode), screenCenterHit takes the nearest hit of any
    /// kind — including Depth API points. When false (AR mode), it filters
    /// to estimated-plane hits only, the analogue of the iOS raycaster's
    /// `preferLiDARMesh` flag. Pinned false on devices without the Depth API.
    @Volatile var preferDepth: Boolean = true

    /// Raw-capture recorder arm (developer-mode only, set by the scan
    /// screens from `developerMode && tc.rawCaptureEnabled`). While true,
    /// acquireDepthFrame ALSO keeps a de-strided copy of the native u16-mm
    /// depth plane on the returned frame (ArDepthFrame.rawDepthMm) so a
    /// replay bundle can store the sensor bytes verbatim. Zero cost when
    /// false — the copy is simply skipped, exactly the toggle-off contract.
    @Volatile var captureRawDepth: Boolean = false

    fun onUpdate(session: Session, frame: Frame) {
        val previousHeightFrame = if (this.session === session) heightFrame else null
        this.session = session
        this.frame = frame
        val received = System.nanoTime()
        lastFrameReceivedNanos = received
        val camera = frame.camera
        val tracking = camera.trackingState == TrackingState.TRACKING
        val pose = camera.pose
        val t = pose.translation
        val z = pose.zAxis
        val observer = heightPoseObserver
        val heightSample = HeightCameraSnapshot(
            Vec3(t[0], t[1], t[2]),
            kotlin.math.atan2(-z[1], sqrt(z[0]*z[0] + z[2]*z[2])),
            tracking,
            FloatArray(16).also { pose.toMatrix(it, 0) },
            // The base/top taps need this even when developer recording is off.
            frame.timestamp, if (tracking) ArSessionHub.heightAnchorWorld(requireTracking = true) else null,
            if (observer != null && !tracking) camera.trackingFailureReason.name else null,
        )
        val firstReceived = previousHeightFrame?.takeIf {
            it.first.timestampNanos == heightSample.timestampNanos
        }?.second ?: received
        heightFrame = heightSample to firstReceived
        observer?.invoke(heightSample)
        if (frame.camera.trackingState != TrackingState.TRACKING) trackedNormalSinceWatch = false
    }

    // Per-window tracking latch — the Android counterpart of iOS
    // ARKitSessionManager.beginTrackingWatch. Reset at the start of a VIO
    // sweep so an earlier dropout doesn't permanently veto the green tier.
    @Volatile private var trackedNormalSinceWatch = true

    /// Begin a fresh per-window tracking watch (call at sweep start).
    fun beginTrackingWatch() {
        trackedNormalSinceWatch = frame?.camera?.trackingState == TrackingState.TRACKING
    }

    /// True if every frame since the last beginTrackingWatch() was TRACKING.
    fun trackingStayedNormalSinceWatch(): Boolean = trackedNormalSinceWatch

    private fun ready(): Boolean {
        val f = frame ?: return false
        return f.camera.trackingState == TrackingState.TRACKING && viewWidthPx > 1 && viewHeightPx > 1
    }

    /// The live frame ONLY while ARCore is actually tracking — the gate every
    /// pose reader below goes through.
    ///
    /// `Frame.camera.pose` is undefined once the camera's tracking state
    /// drops to PAUSED, and in practice it collapses toward the identity
    /// pose. The readers turn that into a world position, an aim angle or a
    /// distance with nothing in the return value to say the pose was never
    /// real. That is the height walk-off's vanishing anchor (field round 9):
    /// the anchoring pose sits near the session origin, so a distance
    /// measured from an identity pose to it is ~0 and "Walked back" drops to
    /// 0.00 while the cruiser is still walking — and the same untracked pose
    /// is what the base/top aim taps would have read for d_h.
    ///
    /// Null is the honest answer and the contract the hit tests have always
    /// had: it means "no pose", never "a pose that happens to be wrong".
    /// Every caller in the app already treats it that way (`?.let` / `?:`).
    private fun trackingFrame(): Frame? =
        frame?.takeIf { it.camera.trackingState == TrackingState.TRACKING }

    /// Last screenCenterHit's trackable type + distance — dev-HUD readout so
    /// a field run can see WHAT the anchor landed on ("depth 1.62m").
    @Volatile var lastCenterHitInfo: String? = null
        private set
    @Volatile var lastPlacementRangeRejection: MeasurementTargetRange.Rejection? = null
        private set

    /// Hit the scene at the screen centre. Returns the nearest hit's world
    /// translation, or null when tracking isn't ready / nothing is hit.
    /// Callers must treat null as "tracking not ready", never substitute
    /// the camera position (which biases measurements) — same contract as
    /// the iOS raycaster.
    ///
    /// HIT SELECTION (field round 7): depth mode accepts only SURFACE hits —
    /// DepthPoint (the depth-image sample ON the cast ray, the ARCore
    /// analogue of the iOS LiDAR scene-mesh raycast) or Plane. Bare Point
    /// (sparse feature-point) hits are rejected: ARCore returns feature
    /// points NEAR the ray with the hit pose AT the point itself, so taking
    /// the nearest-of-any-kind could anchor on a bark/foliage feature point
    /// off the crosshair — the height-anchor sphere then renders visibly off
    /// the aim and d_h (→ H) is computed from that wrong point. iOS never
    /// consumes feature-point hits (mesh raycast → estimated planes only).
    fun screenCenterHit(): Vec3? = screenHit(viewWidthPx / 2f, viewHeightPx / 2f)

    /// How far a GROUND tap may land, in metres. The cruiser is standing at
    /// the tree they are measuring — the DBH band itself is 0.5–3 m and the
    /// foot of the trunk sits a little further down the ray than the bark
    /// does — so six metres is generous for the act and nowhere near the
    /// tens of metres a grazed ground plane returns.
    private val GROUND_TAP_MAX_M = 6f

    /// The crosshair's own GROUND hit — the "Place base" button and the ghost
    /// preview, which aim at the same thing the tap does and were left on the
    /// ungated `screenCenterHit()` when the tap got its policy.
    fun screenCenterGroundHit(): Vec3? =
        screenGroundHit(viewWidthPx / 2f, viewHeightPx / 2f)

    /// The same hit, at an arbitrary screen point — what a TAP lands on.
    ///
    /// `screenCenterHit` is this with the crosshair's coordinates, so the two
    /// cannot disagree about what counts as a surface: the DepthPoint/Plane
    /// policy, the dev-HUD readout and the null contract are one body of code
    /// rather than two that drift. iOS `ARCenterRaycaster.hit(at:)` is the
    /// same split for the same reason.
    fun screenHit(x: Float, y: Float): Vec3? {
        if (!ready()) { lastCenterHitInfo = null; return null }
        val f = frame ?: return null
        val hits = try { f.hitTest(x, y) } catch (_: Throwable) { return null }
        // LiDAR mode: nearest SURFACE hit (depth-image points + planes).
        // AR mode (no Depth API): estimated-plane hits first, then anything.
        val hit = if (preferDepth) hits.firstOrNull { it.trackable is DepthPoint || it.trackable is Plane }
        else hits.firstOrNull { it.trackable is Plane } ?: hits.firstOrNull()
        lastCenterHitInfo = hit?.let {
            val kind = when (it.trackable) {
                is DepthPoint -> "depth"
                is Plane -> "plane"
                is Point -> "point"
                else -> "other"
            }
            String.format(Locale.US, "%s %.2fm", kind, it.distance)
        }
        hit ?: return null
        val t = hit.hitPose.translation
        return Vec3(t[0], t[1], t[2])
    }

    /// GROUND raycast at an arbitrary screen point — what the breast-height
    /// guide's tap lands on.
    ///
    /// SHAPED LIKE `screenCenterAnchorHit`, deliberately, because it has the
    /// same failure to avoid and that one already learned it in the field.
    /// A tap near the foot of a stem sends a ray down at a shallow angle, and
    /// the plain surface filter in `screenHit` happily returns the ray's
    /// intersection with ARCore's detected ground plane TENS OF METRES OUT —
    /// field round 8 measured 12.78 / 31.11 / 44.33 m as the pitch wobbled a
    /// few degrees. Planting a breast-height guide out there is the same
    /// defect wearing a different hat.
    ///
    /// So, the same three rules, plus the one this case needs:
    ///   • nothing past `maxDistM` — the foot of the tree the cruiser is
    ///     standing at, not a hillside behind it;
    ///   • a DepthPoint within the gate wins outright, as it does there;
    ///   • sparse Point hits never place anything;
    ///   • and a Plane must be HORIZONTAL. That is the rule this raycast adds
    ///     and the anchor one cannot use: the anchor wants the trunk, so it
    ///     asks only that the plane FACE the ray — which a trunk face and a
    ///     floor both do. Ground is the one that has to be told apart from
    ///     bark, and ARCore tags plane type, so it is answerable rather than
    ///     guessed at.
    ///
    /// `lastCenterHitInfo` reports what was accepted or why the tap did
    /// nothing, so a dev-mode field run can see it. iOS
    /// `ARCenterRaycaster.hit(at:intent:.ground)` is the same policy.
    fun screenGroundHit(x: Float, y: Float, maxDistM: Float = GROUND_TAP_MAX_M): Vec3? {
        lastPlacementRangeRejection = null
        if (!ready()) { lastCenterHitInfo = null; return null }
        val f = frame ?: return null
        val hits = try { f.hitTest(x, y) } catch (_: Throwable) { return null }
        var rejected: String? = null
        for (h in hits) {
            val d = h.distance
            if (h.trackable is DepthPoint || h.trackable is Plane) {
                val reason = MeasurementTargetRange.rejection(d,maxDistM)
                if (reason != null) {
                    lastPlacementRangeRejection = reason
                    rejected = String.format(Locale.US,"ground %.2fm %s",d,reason.name)
                    // Do not skip a near foreground surface and place a
                    // guide on a farther background plane instead.
                    if (reason != MeasurementTargetRange.Rejection.TOO_FAR) { lastCenterHitInfo = rejected; return null }
                    continue
                }
            }
            when (val trackable = h.trackable) {
                is DepthPoint -> {
                    if (d <= maxDistM) {
                        lastCenterHitInfo = String.format(Locale.US, "ground depth %.2fm", d)
                        lastPlacementRangeRejection = null
                        val t = h.hitPose.translation
                        return Vec3(t[0], t[1], t[2])
                    }
                    if (rejected == null) rejected = String.format(Locale.US, "depth %.1fm too far", d)
                }
                is Plane -> {
                    if (d > maxDistM) {
                        if (rejected == null) rejected = String.format(Locale.US, "plane %.1fm too far", d)
                        continue
                    }
                    val horizontal = trackable.type == Plane.Type.HORIZONTAL_UPWARD_FACING ||
                        trackable.type == Plane.Type.HORIZONTAL_DOWNWARD_FACING
                    if (!horizontal) {
                        if (rejected == null) rejected = String.format(Locale.US, "plane %.1fm not ground", d)
                        continue
                    }
                    lastCenterHitInfo = String.format(Locale.US, "ground plane %.2fm", d)
                    lastPlacementRangeRejection = null
                    val t = h.hitPose.translation
                    return Vec3(t[0], t[1], t[2])
                }
                else -> { /* sparse Point / other: never places the guide */ }
            }
        }
        lastCenterHitInfo = rejected
        return null
    }

    /// Height-anchor raycast (locked spec, field round 8). At eye level the
    /// aim ray is near-horizontal, so when no DepthPoint is available the
    /// plain surface filter above happily returns the ray's intersection
    /// with ARCore's detected GROUND plane — tens of metres out (field:
    /// 12.78 / 31.11 / 44.33 m as the pitch wobbled 7°→2° from ~1.6 m eye
    /// height). Policy here: nearest DepthPoint within `maxDistM`; a Plane
    /// hit is accepted ONLY when it is BOTH within the gate AND facing the
    /// ray (plane normal within 30° of the reverse ray — a grazed ground
    /// plane is ~88° off and can never anchor). Sparse Point hits never
    /// anchor. `lastCenterHitInfo` reports what was accepted, or the first
    /// rejection with its reason ("plane 31.2m rejected") for the dev HUD.
    internal data class HeightAnchorHit(val point: Vec3, val camera: HeightCameraSnapshot, val kind: String) {
        val horizontalRangeM: Float
            get() = kotlin.math.hypot(camera.position.x - point.x, camera.position.z - point.z)

        fun rangeRejection(maxDistM: Float): MeasurementTargetRange.Rejection? {
            val eye = camera.position
            val range = MeasurementTargetRange.distance(eye.x, eye.y, eye.z, point.x, point.y, point.z)
            return MeasurementTargetRange.rejection(range, maxDistM)
        }
    }

    internal fun screenCenterAnchorHit(maxDistM: Float): HeightAnchorHit? {
        lastPlacementRangeRejection = null
        lastCenterHitInfo = null
        if (viewWidthPx <= 1 || viewHeightPx <= 1) return null
        val f = trackingFrame() ?: return null
        // Pair the hit with the camera pose from the same frame.
        val sighting = heightCameraSnapshot()?.takeIf { it.timestampNanos == f.timestamp } ?: return null
        val cameraPosition = sighting.position
        fun accepted(point: FloatArray, kind: String): HeightAnchorHit? {
            if (point.any { !it.isFinite() }) return null
            return HeightAnchorHit(Vec3(point[0], point[1], point[2]), sighting, kind)
        }
        val hits = try { f.hitTest(viewWidthPx / 2f, viewHeightPx / 2f) } catch (_: Throwable) { return null }
        var rejected: String? = null
        for (h in hits) {
            val trackable = h.trackable
            val d = h.distance
            if (trackable is DepthPoint || trackable is Plane) {
                val reason = MeasurementTargetRange.rejection(d,maxDistM)
                if (reason != null) {
                    lastPlacementRangeRejection = reason
                    rejected = String.format(Locale.US,"anchor %.2fm %s",d,reason.name)
                    if (reason != MeasurementTargetRange.Rejection.TOO_FAR) { lastCenterHitInfo = rejected; return null }
                    continue
                }
            }
            when (trackable) {
                is DepthPoint -> {
                    if (d <= maxDistM) {
                        lastCenterHitInfo = String.format(Locale.US, "depth %.2fm", d)
                        lastPlacementRangeRejection = null
                        return accepted(h.hitPose.translation, "depth")
                    }
                    if (rejected == null) rejected = String.format(Locale.US, "depth %.1fm rejected", d)
                }
                is Plane -> {
                    if (d > maxDistM) {
                        if (rejected == null) rejected = String.format(Locale.US, "plane %.1fm rejected", d)
                        continue
                    }
                    // Facing check: plane normal (hit pose +Y) must be
                    // within 30° of the REVERSE ray. dot(n, ray) ≤ −cos30°.
                    val t = h.hitPose.translation
                    val n = h.hitPose.yAxis
                    val rx = t[0] - cameraPosition.x
                    val ry = t[1] - cameraPosition.y
                    val rz = t[2] - cameraPosition.z
                    val len = sqrt(rx * rx + ry * ry + rz * rz)
                    if (len < 1e-4f) continue
                    val dot = (n[0] * rx + n[1] * ry + n[2] * rz) / len
                    if (dot <= -0.866f) {
                        lastCenterHitInfo = String.format(Locale.US, "plane %.2fm", d)
                        lastPlacementRangeRejection = null
                        return accepted(t, "plane")
                    }
                    if (rejected == null) rejected = String.format(Locale.US, "plane %.1fm oblique", d)
                }
                else -> { /* sparse Point / other: never an anchor */ }
            }
        }
        lastCenterHitInfo = rejected
        return null
    }


    /// Project the camera-forward ray to a world point at exactly `d`
    /// metres of horizontal distance — fallback when no surface is hit
    /// (sky / canopy). Direct port of forwardPointAtHorizontalDistance.
    fun forwardPointAtHorizontalDistance(d: Float): Vec3? {
        val f = trackingFrame() ?: return null
        val pose = f.camera.pose
        // ARCore camera looks down -Z of its pose, like ARKit.
        val zAxis = pose.zAxis            // forward = -zAxis
        val forward = Vec3(-zAxis[0], -zAxis[1], -zAxis[2])
        val t = pose.translation
        val origin = Vec3(t[0], t[1], t[2])
        val horizontal = sqrt(forward.x * forward.x + forward.z * forward.z)
        if (horizontal < 1e-4f) return null
        val scale = d / horizontal
        return origin + forward * scale
    }

    /// Distance from the device (camera) to whatever the screen centre
    /// hits — the live readout in DistanceMeasureScreen.
    fun cameraToCenterDistance(): Double? {
        val hit = screenCenterHit() ?: return null
        val f = frame ?: return null
        val t = f.camera.pose.translation
        val cam = Vec3(t[0], t[1], t[2])
        return distance(cam, hit).toDouble()
    }

    // SceneView's onSessionUpdated dispatch; owned only by the active height screen.
    var heightPoseObserver: ((HeightCameraSnapshot?) -> Unit)? = null

    data class HeightCameraSnapshot(
        val position: Vec3, val elevationRad: Float,
        val trackingNormal: Boolean, val poseMatrix: FloatArray,
        val timestampNanos: Long,
        val trackedTrunk: Vec3? = null,
        val trackingFailure: String? = null,
    )

    /** A sighting reads one copied AR frame, not separately advancing poses. */
    fun heightCameraSnapshot(): HeightCameraSnapshot? {
        val q = heightFrame ?: return null
        val age = (System.nanoTime() - q.second) / 1e9
        val s = q.first
        if (!s.trackingNormal || !HeightSampleFreshness.isRecent(age) ||
            !s.position.x.isFinite() || !s.position.y.isFinite() || !s.position.z.isFinite() ||
            !s.elevationRad.isFinite()) return null
        return s
    }

    /** One shutter snapshot for both the measured pitch and the green/yellow marker. */
    internal data class HeightAimSighting(
        val camera: HeightCameraSnapshot,
        private val direction: Vec3,
        val evidence: RawHeightSighting?,
    ) {
        val source: String get() = HeightReticleGeometry.SIGHTING_SOURCE
        val elevationRad: Float = HeightReticleGeometry.pitch(direction)

        fun markerAtHorizontalDistance(distanceM: Float): Vec3? =
            HeightReticleGeometry.pointAtHorizontalDistance(camera.position, direction, distanceM)
    }

    internal fun heightAimSighting(recordEvidence: Boolean): HeightAimSighting? {
        if (viewWidthPx <= 1 || viewHeightPx <= 1) return null
        val f = frame ?: return null
        val sample = heightCameraSnapshot() ?: return null
        if (f.timestamp != sample.timestampNanos) return null
        return try {
            val imageCenter = floatArrayOf(Float.NaN, Float.NaN)
            f.transformCoordinates2d(Coordinates2d.VIEW_NORMALIZED, floatArrayOf(0.5f, 0.5f),
                Coordinates2d.IMAGE_PIXELS, imageCenter)
            val intrinsics = f.camera.imageIntrinsics
            val focal = intrinsics.focalLength
            val principal = intrinsics.principalPoint
            val direction = HeightReticleGeometry.worldDirectionForImagePixel(
                imageCenter[0], imageCenter[1], focal[0], focal[1], principal[0], principal[1], sample.poseMatrix,
            ) ?: return null // Never substitute the optical axis for a missing reticle projection.
            // Never mix another frame's view transform/intrinsics with the tap pose.
            if (frame !== f || f.timestamp != sample.timestampNanos) return null

            // Raw-only metadata must never turn an already valid ray into a refused tap.
            val evidence = if (recordEvidence) runCatching {
                val size = intrinsics.imageDimensions
                RawHeightSighting.fromArCore(
                    sample.timestampNanos, imageCenter[0], imageCenter[1], size[0], size[1],
                    focal[0], focal[1], principal[0], principal[1], sample.poseMatrix,
                )?.takeIf { frame === f && f.timestamp == sample.timestampNanos }
            }.getOrNull() else null
            HeightAimSighting(sample, direction, evidence).takeIf { it.elevationRad.isFinite() }
        } catch (_: Exception) {
            null
        }
    }

    fun currentCameraPosition(): Vec3? {
        val f = trackingFrame() ?: return null
        val t = f.camera.pose.translation
        return Vec3(t[0], t[1], t[2])
    }

    /// Optical-axis elevation above the horizon, used for diagnostics (not
    /// the base/top sighting angle). Positive = aiming up. Forward = -zAxis.
    fun cameraForwardElevationRad(): Float? {
        val f = trackingFrame() ?: return null
        val z = f.camera.pose.zAxis
        val fwd = Vec3(-z[0], -z[1], -z[2])
        val horiz = sqrt(fwd.x * fwd.x + fwd.z * fwd.z)
        return kotlin.math.atan2(fwd.y, horiz)
    }

    /// Yaw (degrees, 0…360, clockwise from world −Z toward world +X) of the
    /// camera's forward direction projected onto the horizontal plane — the
    /// ARCore-world "pseudo-heading". Paired with a same-instant compass
    /// azimuth it yields the yaw between the (arbitrary-yaw) ARCore world
    /// frame and true north, which the offset flow needs because ARCore has
    /// no `.gravityAndHeading` world alignment like ARKit. Null while not
    /// tracking or when the forward ray is near-vertical (no stable yaw).
    fun cameraWorldYawDeg(): Double? {
        val f = trackingFrame() ?: return null
        val z = f.camera.pose.zAxis
        val fwd = Vec3(-z[0], -z[1], -z[2])
        val horiz = sqrt(fwd.x * fwd.x + fwd.z * fwd.z)
        if (horiz < 1e-3f) return null
        val yaw = Math.toDegrees(kotlin.math.atan2(fwd.x, -fwd.z).toDouble())
        return (yaw + 360.0) % 360.0
    }

    data class FieldTargetCameraGeometry(val position:Vec3,val worldYawDegrees:Double,
        val horizontalFieldOfViewDegrees:Double,val timestampNanos:Long)
    /** Advisory labels only: never changes ARCore state or measurement inputs. */
    fun fieldTargetCameraGeometry():FieldTargetCameraGeometry?{
        val f=trackingFrame()?:return null
        val age=android.os.SystemClock.elapsedRealtimeNanos()-f.timestamp
        if(age<0||age>500_000_000L||viewWidthPx<=1||viewHeightPx<=1)return null
        val yaw=cameraWorldYawDeg()?:return null
        val projection=FloatArray(16);f.camera.getProjectionMatrix(projection,0,.01f,150f)
        val xScale=projection[0].toDouble()
        if(!xScale.isFinite()||xScale<=0)return null
        val fov=Math.toDegrees(2*kotlin.math.atan(1/xScale))
        if(fov<=0||fov>=179)return null
        val t=f.camera.pose.translation
        return FieldTargetCameraGeometry(Vec3(t[0],t[1],t[2]),yaw,fov,f.timestamp)
    }

    /// Horizontal (XZ) distance from the current camera to a world point —
    /// the live walk-off distance d_h from a trunk anchor.
    fun horizontalDistanceTo(p: Vec3): Float? {
        val cam = currentCameraPosition() ?: return null
        val dx = cam.x - p.x
        val dz = cam.z - p.z
        return sqrt(dx * dx + dz * dz)
    }

    /// Full-resolution camera focal length (x) + image width, used to
    /// project a real-world width (m) to on-screen pixels for the live HUD.

    /// True when the latest frame is tracking, i.e. when every pose reader
    /// above will actually return something. Read live by the height
    /// walk-off so a dropout is announced while it is happening, not
    /// inferred afterwards from a frozen number.
    fun trackingOk(): Boolean = trackingFrame() != null

    /// Camera-forward elevation in degrees (the dev-HUD readout of the
    /// pitch the height tangent uses).
    fun cameraPitchDeg(): Float? = cameraForwardElevationRad()?.let { it * 180f / Math.PI.toFloat() }

    /// Acquire the ARCore Depth-API frame as the platform-independent
    /// ArDepthFrame the DBH estimator consumes — the Android analogue of
    /// ARKit sceneDepth. Returns null when depth isn't available this frame.
    ///
    /// Convention bridge: the depth pixel unprojects in an OpenCV-style
    /// camera frame (+X right, +Y down, +Z forward). ARCore's camera frame
    /// is +Y up / -Z forward, so we post-multiply the pose by diag(1,-1,-1,1)
    /// (negate the Y and Z columns) before back-projection, matching the
    /// world-XZ the iOS pipeline produces. NOTE: depth-image orientation +
    /// intrinsics scaling are device/rotation sensitive — validate on-device.
    ///
    /// GEOMETRY CONTRACT (round-7 audit): the ARCore depth image is
    /// registered to the GPU texture's TEXTURE_NORMALIZED space — the depth
    /// developer guide indexes depth pixels with IMAGE_PIXELS→
    /// TEXTURE_NORMALIZED coordinates, and Google's own BackgroundRenderer
    /// samples the depth texture with the NDC→TEXTURE_NORMALIZED UVs it uses
    /// for the camera texture. So texture intrinsics × depth/texture size
    /// ratio PER AXIS is the correct depth-grid intrinsics — but when the
    /// depth aspect ≠ texture aspect the result has fx ≠ fy (non-square
    /// depth pixels) and consumers MUST pick the focal matching their walk
    /// axis. The depth-px↔view-px affine below comes from ARCore's own
    /// transformCoordinates2d, so tap + overlay mapping track the display
    /// rotation/crop exactly. Re-validate on any ARCore bump (dev "geom"
    /// HUD line: WxH + focal used + raw/smoothed distance).
    fun acquireDepthFrame(): ArDepthFrame? {
        val f = frame ?: return null
        return acquireDepthFrame(f)
    }

    /** DBH alone rejects stale inputs; height, ground placement and caches are unchanged. */
    fun acquireDbhDepthFrame(): ArDepthFrame? {
        val f = frame ?: return null
        return acquireDepthFrame(f, requireFreshDbhInput = true)
    }

    /** Small metadata-only ring; no camera images, IMU integration or GPS changes. */
    fun dbhDepthDiagnostics(): JsonObject = buildJsonObject {
        put("version",1)
        put("callback_clock","system_nano_time_monotonic")
        put("sensor_clock","android_camera_image_timestamp")
        put("recorded_at_monotonic_ns",System.nanoTime().toString())
        runCatching { session?.config }.getOrNull()?.let {
            put("focus_mode",it.focusMode.name);put("depth_mode",it.depthMode.name)
        }
        put("pending_camera_inputs",pendingCameraInputs.get())
        put("samples",JsonArray(dbhDepthTrace.snapshot().map { s -> buildJsonObject {
            put("received_ns",s.receivedNanos.toString());put("ar_frame_ns",s.frameNanos.toString())
            put("sampled_ns",s.sampledNanos.toString())
            put("camera_sensor_ns",s.cameraNanos.toString());s.fullDepthNanos?.let{put("full_depth_ns",it.toString())}
            put("status",s.status);put("tracking_failure",s.trackingFailure)
            put("acquisition_ns",s.acquisitionNanos.toString());put("pending_camera_inputs",s.pendingCameraInputs)
            s.rawDepthNanos?.let{put("raw_depth_ns",it.toString())};s.rawStatus?.let{put("raw_status",it)}
        }}))
    }

    private fun acquireDepthFrame(f: Frame, requireFreshDbhInput: Boolean = false): ArDepthFrame? {
        val started = System.nanoTime()
        val cameraNanos = f.androidCameraTimestamp
        val frameNanos = f.timestamp
        fun trace(status: String, depthNanos: Long? = null, raw: DbhRawDepthCapture.Result? = null) {
            if (!requireFreshDbhInput) return
            dbhDepthTrace.add(DbhDepthTrace.Sample(lastFrameReceivedNanos,frameNanos,cameraNanos,depthNanos,status,
                f.camera.trackingFailureReason.name,System.nanoTime()-started,
                raw?.evidence?.timestampNanos,raw?.status,pendingCameraInputs.get(),sampledNanos=started))
        }
        if (f.camera.trackingState != TrackingState.TRACKING) { trace("tracking_unavailable");return null }
        if (requireFreshDbhInput &&
            !DbhDepthInputPolicy.acceptsArrival(lastFrameReceivedNanos, started)) { trace("camera_callback_stale");return null }
        val image = try { f.acquireDepthImage16Bits() } catch (e: Exception) {
            trace("full_depth_${e.javaClass.simpleName}");return null
        }
        try {
            val depthNanos = image.timestamp
            if (requireFreshDbhInput &&
                !DbhDepthInputPolicy.acceptsSensorTimes(cameraNanos, depthNanos)) {
                trace("full_depth_stale_or_invalid_clock",depthNanos);return null
            }
            // DBH continuously observes real Raw Depth/confidence, including
            // ordinary mode. Preserve the original dense map separately; it
            // must not silently become a measurement-grade distance fallback.
            val auxiliary = if (requireFreshDbhInput)
                DbhRawDepthCapture.acquire(f,cameraNanos) else null
            val w = image.width
            val h = image.height
            val plane = image.planes[0]
            val shorts = plane.buffer.order(ByteOrder.nativeOrder()).asShortBuffer()
            val rowStrideShorts = plane.rowStride / 2
            // D_16 is a packed 16-bit plane (pixelStride 2 → 1 short); honour
            // the reported stride anyway so a padded layout can't shear the
            // grid (a stride bug skews the whole silhouette extraction).
            val pixelStrideShorts = (plane.pixelStride / 2).coerceAtLeast(1)
            val depth = FloatArray(w * h)
            val conf = ByteArray(w * h)
            // Raw-capture arm: keep a compact, de-strided row-major u16-mm
            // copy so a replay bundle stores exactly the bytes the estimator
            // saw (honouring the reported row/pixel stride here means the
            // .bin is a clean w*h grid, never a padded/sheared one).
            val rawMm: ShortArray? = if (captureRawDepth) ShortArray(w * h) else null
            for (y in 0 until h) {
                val base = y * rowStrideShorts
                for (x in 0 until w) {
                    val raw = shorts.get(base + x * pixelStrideShorts)
                    val mm = raw.toInt() and 0xFFFF
                    val idx = y * w + x
                    // Single shared ingest rule (replay uses the identical one).
                    ArDepthFrame.ingestMmInto(mm, idx, depth, conf)
                    if (rawMm != null) rawMm[idx] = raw
                }
            }
            // Scale the full-res texture intrinsics down to the depth image
            // (per axis — see the geometry-contract note above).
            val ti = f.camera.textureIntrinsics
            val dims = ti.imageDimensions   // [texW, texH]
            val fl = ti.focalLength         // [fx, fy]
            val pp = ti.principalPoint      // [cx, cy]
            val sx = w.toDouble() / dims[0]
            val sy = h.toDouble() / dims[1]
            val fx = fl[0] * sx
            val fy = fl[1] * sy
            val cx = pp[0] * sx
            val cy = pp[1] * sy
            // Diagnostic alternative: CPU-image intrinsics scaled the same
            // way — the correct values IF a device registered its depth to
            // the CPU image instead of the texture. HUD-only.
            var fxImg = 0.0
            var fyImg = 0.0
            try {
                val ii = f.camera.imageIntrinsics
                val idims = ii.imageDimensions
                if (idims[0] > 0 && idims[1] > 0) {
                    fxImg = ii.focalLength[0] * w.toDouble() / idims[0]
                    fyImg = ii.focalLength[1] * h.toDouble() / idims[1]
                }
            } catch (_: Throwable) { /* diagnostics only */ }
            // VIEW-px -> depth-px affine from ARCore's own coordinate
            // transform (VIEW → TEXTURE_NORMALIZED is affine: display
            // rotation + centred aspect crop — three points pin it down).
            var depthFromView: FloatArray? = null
            val vw = viewWidthPx.toFloat()
            val vh = viewHeightPx.toFloat()
            if (vw > 1f && vh > 1f) {
                try {
                    val viewPts = floatArrayOf(0f, 0f, vw, 0f, 0f, vh)
                    val tex = FloatArray(6)
                    f.transformCoordinates2d(
                        Coordinates2d.VIEW, viewPts,
                        Coordinates2d.TEXTURE_NORMALIZED, tex,
                    )
                    val u0 = tex[0] * w; val v0 = tex[1] * h
                    val u1 = tex[2] * w; val v1 = tex[3] * h
                    val u2 = tex[4] * w; val v2 = tex[5] * h
                    val m = floatArrayOf(
                        (u1 - u0) / vw, (u2 - u0) / vh, u0,
                        (v1 - v0) / vw, (v2 - v0) / vh, v0,
                    )
                    if (m.all { it.isFinite() }) depthFromView = m
                } catch (_: Throwable) { /* mapping unavailable this frame */ }
            }
            val pose = FloatArray(16)
            f.camera.pose.toMatrix(pose, 0)
            // Negate column 1 (Y) and column 2 (Z) — OpenCV -> ARCore frame.
            for (i in 4..7) pose[i] = -pose[i]
            for (i in 8..11) pose[i] = -pose[i]
            val output = ArDepthFrame(
                w, h, depth, conf, fx, fy, cx, cy, pose,
                fxImg = fxImg, fyImg = fyImg, depthFromViewAffine = depthFromView,
                rawDepthMm = rawMm,
                frameTimestampNanos = frameNanos,
                depthAgeNanos = (cameraNanos - depthNanos).coerceAtLeast(0L),
                rawDepthEvidence = auxiliary?.evidence,
                depthDiagnostics = if(auxiliary==null)emptyMap()else mapOf("raw_acquisition_status" to auxiliary.status),
                depthInputPolicy = if(requireFreshDbhInput)com.hcjeong.forestix.sensors.DbhMeasurementDepth.RAW_RAY
                    else com.hcjeong.forestix.sensors.DbhMeasurementDepth.LEGACY_FULL,
            )
            if(captureRawDepth)com.hcjeong.forestix.sensors.RawFrameClockRegistry.register(output,cameraNanos,depthNanos)
            trace("accepted",depthNanos,auxiliary)
            return output
        } finally {
            image.close()
        }
    }

    /// Full 4x4 column-major camera pose (raw ARCore world frame, +Y up /
    /// −Z forward — NOT the depth-frame's OpenCV-negated matrix). The
    /// raw-capture recorder stores this for the height anchor/base/top +
    /// the 5 Hz pose-sample trail. Null while not tracking.
    fun currentCameraPose(): FloatArray? {
        val f = trackingFrame() ?: return null
        val m = FloatArray(16)
        f.camera.pose.toMatrix(m, 0)
        return m
    }

    /// One reference RGB JPEG of the current camera frame for a raw-capture
    /// bundle (the estimator never consumes it — it's a human/field
    /// reference). Converts ARCore's YUV_420_888 camera image to NV21 then
    /// JPEG at `quality`. Returns false on any failure (bundle still saves,
    /// just without an rgb_file). Best-effort + fully guarded so a recorder
    /// hiccup can never crash the AR screen.
    /// THE CAMERA FRAME, LETTERBOXED AND NORMALISED, ready for the segmenter.
    ///
    /// Straight from the ARCore YUV planes to the network's input buffer — no
    /// JPEG, no Bitmap. `captureCameraJpeg` beside this encodes because its
    /// output is a file a person looks at; this runs several times a second
    /// and an encode/decode round trip would cost more than the network does.
    ///
    /// Captures the camera image immediately; RGB preparation can then run
    /// on a worker without acquiring a different AR frame.
    fun acquireCameraLetterboxInput(size: Int,captureMetadata:Boolean=false): CameraLetterboxInput? {
        val f = trackingFrame() ?: return null
        return acquireCameraLetterboxInput(f,size,captureMetadata)
    }

    private fun acquireCameraLetterboxInput(f:Frame,size:Int,captureMetadata:Boolean):CameraLetterboxInput? {
        val vw = viewWidthPx.toFloat(); val vh = viewHeightPx.toFloat()
        if (vw <= 1 || vh <= 1) return null
        val image = try { f.acquireCameraImage() } catch (_: Throwable) { return null }
        return try {
            val out = FloatArray(6)
            f.transformCoordinates2d(Coordinates2d.VIEW, floatArrayOf(0f,0f,vw,0f,0f,vh),
                Coordinates2d.IMAGE_PIXELS, out)
            val affine = floatArrayOf((out[2]-out[0])/vw,(out[4]-out[0])/vh,out[0],
                (out[3]-out[1])/vw,(out[5]-out[1])/vh,out[1])
            if (!affine.all { it.isFinite() }) { image.close(); null }
            else {
                val metadata=if(captureMetadata)cameraImageMetadata(f,image,affine.map{it.toDouble()})else null
                pendingCameraInputs.incrementAndGet()
                CameraLetterboxInput(image,size,affine,f.timestamp,metadata,
                    jpegEncoder = { quality -> cameraJpegBytes(image,quality) },
                    onClosed = { pendingCameraInputs.decrementAndGet() })
            }
        } catch (_: Throwable) { image.close(); null }
    }

    /** Retains the captured camera image while preprocessing runs off the UI thread. */
    class CameraLetterboxInput(private val image: android.media.Image,private val size:Int,
        val imageFromViewAffine:FloatArray,val frameTimestampNanos:Long,
        val imageMetadata:com.hcjeong.forestix.sensors.RawCapturedImage?=null,
        private val jpegEncoder:((Int)->ByteArray?)?=null,
        private val onClosed:(()->Unit)?=null):AutoCloseable {
        private val closed = java.util.concurrent.atomic.AtomicBoolean(false)
        override fun close() { if(closed.compareAndSet(false,true))try{image.close()}finally{onClosed?.invoke()} }
        fun referenceJPEG():com.hcjeong.forestix.sensors.RawCameraJPEG? {
            if(closed.get())return null
            val metadata=imageMetadata?:return null
            return jpegEncoder?.invoke(80)?.let { com.hcjeong.forestix.sensors.RawCameraJPEG(it,metadata) }
        }
        /** Live inference owns the copied CHW array, not the native camera
         * image. Release that scarce image BEFORE waiting for/running ONNX.
         * Shutter preparation still encodes its reference JPEG before close. */
        fun prepareAndClose():Pair<FloatArray,com.hcjeong.forestix.sensors.Letterbox>? = use { it.convert() }
        fun convert():Pair<FloatArray,com.hcjeong.forestix.sensors.Letterbox>? {
            if(closed.get() || size<=0)return null
            return try {
                if (image.format != android.graphics.ImageFormat.YUV_420_888) return null
                val w = image.width
                val h = image.height
                if (w <= 0 || h <= 0) return null
                val box = com.hcjeong.forestix.sensors.Letterbox(w, h, size)
                val yP = image.planes[0]; val uP = image.planes[1]; val vP = image.planes[2]
                val yB = yP.buffer; val uB = uP.buffer; val vB = vP.buffer
                val yRow = yP.rowStride; val yPix = yP.pixelStride
                val uRow = uP.rowStride; val uPix = uP.pixelStride
                val vRow = vP.rowStride; val vPix = vP.pixelStride
                val area = size * size
                val out = FloatArray(3 * area)
                // 114/255, the grey the letterbox pads with.
                val pad = 114f / 255f
                java.util.Arrays.fill(out, pad)
                val nw = kotlin.math.max(1, kotlin.math.round(w * box.scale).toInt())
                val nh = kotlin.math.max(1, kotlin.math.round(h * box.scale).toInt())
                val ox = box.padX.toInt()
                val oy = box.padY.toInt()
                for (dy in 0 until nh) {
                    val my = oy + dy
                    if (my < 0 || my >= size) continue
                    val sy = (dy * h / nh).coerceIn(0, h - 1)
                    val outRow = my * size
                    val yBase = sy * yRow
                    val cBaseU = (sy / 2) * uRow
                    val cBaseV = (sy / 2) * vRow
                    for (dx in 0 until nw) {
                        val mx = ox + dx
                        if (mx < 0 || mx >= size) continue
                        val sx = (dx * w / nw).coerceIn(0, w - 1)
                        val yv = (yB.get(yBase + sx * yPix).toInt() and 0xFF)
                        val uv = (uB.get(cBaseU + (sx / 2) * uPix).toInt() and 0xFF) - 128
                        val vv = (vB.get(cBaseV + (sx / 2) * vPix).toInt() and 0xFF) - 128
                        // BT.601, the conversion YuvImage uses, so this and the
                        // reference JPEG describe the same colours.
                        val r = (yv + 1.402f * vv).coerceIn(0f, 255f)
                        val g = (yv - 0.344136f * uv - 0.714136f * vv).coerceIn(0f, 255f)
                        val b = (yv + 1.772f * uv).coerceIn(0f, 255f)
                        val idx = outRow + mx
                        out[idx] = r / 255f
                        out[area + idx] = g / 255f
                        out[2 * area + idx] = b / 255f
                    }
                }
                return out to box
            } catch (_: Throwable) { null }
        }
    }

    fun cameraLetterboxCHW(size: Int): Pair<FloatArray, com.hcjeong.forestix.sensors.Letterbox>? =
        acquireCameraLetterboxInput(size)?.prepareAndClose()

    data class DBHShutterInput(val depth:ArDepthFrame,val camera:CameraLetterboxInput,
        val viewWidth:Int,val viewHeight:Int):AutoCloseable {
        override fun close()=camera.close()
    }

    /** One ARCore Frame supplies depth, image, pose and both coordinate maps. */
    fun captureDBHSnapshot():DBHShutterInput? {
        val source=trackingFrame()?:return null
        val width=viewWidthPx;val height=viewHeightPx
        val depth=acquireDepthFrame(source, requireFreshDbhInput = true)?:return null
        val camera=acquireCameraLetterboxInput(source,640,true)?:return null
        if(!com.hcjeong.forestix.sensors.DBHSnapshotIdentity.matches(depth,camera.imageMetadata) ||
            width!=viewWidthPx||height!=viewHeightPx){camera.close();return null}
        return DBHShutterInput(depth,camera,width,height)
    }

    private fun cameraJpegBytes(image:android.media.Image,quality:Int):ByteArray? = runCatching {
        val nv21=yuv420ToNv21(image,image.width,image.height)
        val output=java.io.ByteArrayOutputStream()
        check(android.graphics.YuvImage(nv21,android.graphics.ImageFormat.NV21,image.width,image.height,null)
            .compressToJpeg(android.graphics.Rect(0,0,image.width,image.height),quality,output))
        output.toByteArray()
    }.getOrNull()

    fun captureCameraJpeg(dest: java.io.File, quality: Int = 80): Boolean {
        return captureCameraJpegMetadata(dest,quality)!=null
    }
    private fun cameraImageMetadata(f:Frame,image:android.media.Image,affine:List<Double>?):com.hcjeong.forestix.sensors.RawCapturedImage {
        val p=FloatArray(16);f.camera.pose.toMatrix(p,0)
        val k=f.camera.imageIntrinsics;val focal=k.focalLength;val center=k.principalPoint
        return com.hcjeong.forestix.sensors.RawCapturedImage("inference_source",null,image.width,image.height,f.timestamp/1e9,image.timestamp/1e9,
            "arcore_camera_image_timestamp",listOf(focal[0].toDouble(),0.0,0.0,0.0,focal[1].toDouble(),0.0,
                center[0].toDouble(),center[1].toDouble(),1.0),p.map{it.toDouble()},affine,
            sourceFrameId="arcore_frame_ns:${f.timestamp}",imageSensorId="camera_image_ns:${image.timestamp}")
    }
    /** Same camera image bytes, with geometry/times latched before closing the image. */
    fun captureCameraJpegMetadata(dest: java.io.File, quality: Int = 80): com.hcjeong.forestix.sensors.RawCapturedImage? {
        val f = frame ?: return null
        return try {
            val image = f.acquireCameraImage()
            try {
                if (image.format != android.graphics.ImageFormat.YUV_420_888) return null
                val w = image.width
                val h = image.height
                val nv21 = yuv420ToNv21(image, w, h)
                val yuv = android.graphics.YuvImage(nv21, android.graphics.ImageFormat.NV21, w, h, null)
                val written=java.io.FileOutputStream(dest).use { out ->
                    yuv.compressToJpeg(android.graphics.Rect(0, 0, w, h), quality, out)
                }
                if(!written)return null
                val p=FloatArray(16);f.camera.pose.toMatrix(p,0)
                val k=f.camera.imageIntrinsics;val focal=k.focalLength;val center=k.principalPoint
                val vw=viewWidthPx.toFloat();val vh=viewHeightPx.toFloat()
                val affine=if(vw>1&&vh>1)runCatching{
                    val xy=FloatArray(6)
                    f.transformCoordinates2d(Coordinates2d.VIEW,floatArrayOf(0f,0f,vw,0f,0f,vh),Coordinates2d.IMAGE_PIXELS,xy)
                    listOf((xy[2]-xy[0])/vw,(xy[4]-xy[0])/vh,xy[0],(xy[3]-xy[1])/vw,(xy[5]-xy[1])/vh,xy[1])
                        .map{it.toDouble()}.takeIf{it.all{n->n.isFinite()}}
                }.getOrNull()else null
                com.hcjeong.forestix.sensors.RawCapturedImage("reference",null,w,h,f.timestamp/1e9,image.timestamp/1e9,
                    "arcore_camera_image_timestamp",listOf(focal[0].toDouble(),0.0,0.0,0.0,focal[1].toDouble(),0.0,
                        center[0].toDouble(),center[1].toDouble(),1.0),p.map{it.toDouble()},affine,
                    sourceFrameId="arcore_frame_ns:${f.timestamp}",imageSensorId="camera_image_ns:${image.timestamp}")
            } finally {
                image.close()
            }
        } catch (_: Throwable) {
            null
        }
    }

    /// Pack a YUV_420_888 Image into an NV21 byte array (Y plane, then
    /// interleaved V/U), honouring row + pixel strides. Standard conversion
    /// used only by the raw-capture reference JPEG.
    private fun yuv420ToNv21(image: android.media.Image, w: Int, h: Int): ByteArray {
        val out = ByteArray(w * h * 3 / 2)
        val yPlane = image.planes[0]
        val uPlane = image.planes[1]
        val vPlane = image.planes[2]
        val yBuf = yPlane.buffer
        val uBuf = uPlane.buffer
        val vBuf = vPlane.buffer
        var pos = 0
        val yRowStride = yPlane.rowStride
        val yPixStride = yPlane.pixelStride
        for (row in 0 until h) {
            var col = row * yRowStride
            for (x in 0 until w) {
                out[pos++] = yBuf.get(col)
                col += yPixStride
            }
        }
        // Chroma: NV21 wants V,U interleaved at half resolution.
        val uRowStride = uPlane.rowStride
        val uPixStride = uPlane.pixelStride
        val vRowStride = vPlane.rowStride
        val vPixStride = vPlane.pixelStride
        val cw = w / 2
        val ch = h / 2
        for (row in 0 until ch) {
            var uCol = row * uRowStride
            var vCol = row * vRowStride
            for (x in 0 until cw) {
                out[pos++] = vBuf.get(vCol)
                out[pos++] = uBuf.get(uCol)
                uCol += uPixStride
                vCol += vPixStride
            }
        }
        return out
    }

    /// World -> screen-pixel projection so two-point markers track the
    /// scene as the camera moves. Uses ARCore's view * projection matrices
    /// (the platform analogue of ARView.project on iOS). Returns null when
    /// the point is behind the camera or off-screen math fails.
    fun projectToScreen(p: Vec3): Pair<Float, Float>? {
        val f = frame ?: return null
        if (viewWidthPx <= 0 || viewHeightPx <= 0) return null
        val view = FloatArray(16)
        val proj = FloatArray(16)
        f.camera.getViewMatrix(view, 0)
        f.camera.getProjectionMatrix(proj, 0, 0.01f, 100f)
        val vp = FloatArray(16)
        multiplyMM(vp, proj, view)
        val clip = FloatArray(4)
        multiplyMV(clip, vp, floatArrayOf(p.x, p.y, p.z, 1f))
        val w = clip[3]
        if (w <= 0f) return null   // behind camera
        val ndcX = clip[0] / w
        val ndcY = clip[1] / w
        val sx = (ndcX * 0.5f + 0.5f) * viewWidthPx
        val sy = (1f - (ndcY * 0.5f + 0.5f)) * viewHeightPx
        return sx to sy
    }

    // Column-major 4x4 helpers (match android.opengl.Matrix conventions).
    private fun multiplyMM(out: FloatArray, a: FloatArray, b: FloatArray) {
        for (c in 0 until 4) for (r in 0 until 4) {
            var s = 0f
            for (k in 0 until 4) s += a[k * 4 + r] * b[c * 4 + k]
            out[c * 4 + r] = s
        }
    }

    private fun multiplyMV(out: FloatArray, m: FloatArray, v: FloatArray) {
        for (r in 0 until 4) {
            var s = 0f
            for (k in 0 until 4) s += m[k * 4 + r] * v[k]
            out[r] = s
        }
    }
}
