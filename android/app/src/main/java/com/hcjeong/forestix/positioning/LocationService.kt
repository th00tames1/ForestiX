// Location service — port of iOS Positioning/LocationService.swift
// (spec §7.3 + §4.5, REQ-CTR-001 / REQ-NAV-003), on Android backed by
// android.location.LocationManager (no play-services fused provider).
//
// Responsibilities (mirroring the CoreLocation wrapper):
//  * Surface the permission/authorization status so the UI can show a
//    graceful "location denied" banner. Android has no NOT_DETERMINED
//    vs DENIED distinction without an Activity, so `onPermissionResult`
//    lets the composable that owns the request launcher report back.
//  * Maintain a rolling buffer of up to 120 CLLocationSnapshots (2 min
//    at 1 Hz, enough for the 60 s averaging window + headroom).
//  * Expose StateFlows `latestSnapshot` / `headingTrueDeg` for live
//    tier badges and the cruise map's navigation guide. Heading
//    comes from the rotation-vector sensor with a geomagnetic
//    declination correction (prefer true, fall back to magnetic —
//    same rule as the CLHeading handler on iOS).
//  * `FixFreshness` — the one rule for whether a stored fix still
//    describes where the phone is. (The old REQ-NAV-003
//    `tier(forHorizontalAccuracyM:)` badge helper is gone; the tier of a
//    single fix is `GPSAveraging.classifySingleFix` and nothing else.)

package com.hcjeong.forestix.positioning

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.hardware.GeomagneticField
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.os.Looper
import android.os.SystemClock
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/// Map a framework Location to the pure snapshot the averager consumes.
/// `hasAccuracy() == false` maps to -1 so "no accuracy" flows through
/// the same negative-value guard CoreLocation uses.
private fun Location.toCLLocationSnapshot(fixTimeMs: Long): CLLocationSnapshot = CLLocationSnapshot(
    latitude = latitude,
    longitude = longitude,
    horizontalAccuracyM = if (hasAccuracy()) accuracy.toDouble() else -1.0,
    timestamp = fixTimeMs,
    altitudeM = if (hasAltitude()) altitude else null,
)

class LocationService(
    private val context: Context,
    val bufferCapacity: Int = 120,
) {

    enum class AuthStatus {
        NOT_DETERMINED, DENIED, RESTRICTED, AUTHORIZED_WHEN_IN_USE, AUTHORIZED,

        /// Platform has no location manager at all.
        UNSUPPORTED,
    }

    /// Up to `bufferCapacity` recent samples in insertion order. The
    /// PlotCenter averager pulls the last 60 when the user accepts.
    private val _buffer = MutableStateFlow<List<CLLocationSnapshot>>(emptyList())
    val buffer: StateFlow<List<CLLocationSnapshot>> = _buffer.asStateFlow()

    private val _latestSnapshot = MutableStateFlow<CLLocationSnapshot?>(null)
    val latestSnapshot: StateFlow<CLLocationSnapshot?> = _latestSnapshot.asStateFlow()

    // Keep the last persistable fix for the scan chip's age indicator. The
    // actual shutter still checks its age again and never uses a stale one.
    private val _latestTreeSnapshot = MutableStateFlow<CLLocationSnapshot?>(null)
    val latestTreeSnapshot: StateFlow<CLLocationSnapshot?> = _latestTreeSnapshot.asStateFlow()

    private val _authStatus = MutableStateFlow(AuthStatus.NOT_DETERMINED)
    val authStatus: StateFlow<AuthStatus> = _authStatus.asStateFlow()

    /// Compass heading in degrees true north (0…360). null until the
    /// first heading update arrives.
    private val _headingTrueDeg = MutableStateFlow<Double?>(null)
    val headingTrueDeg: StateFlow<Double?> = _headingTrueDeg.asStateFlow()
    /** Optical-axis heading, not the legacy top-of-device azimuth. */
    data class OverlayHeading(val trueDegrees:Double,val accuracyDegrees:Double,val elapsedRealtimeNanos:Long)
    private val _overlayHeading=MutableStateFlow<OverlayHeading?>(null)
    val overlayHeading:StateFlow<OverlayHeading?> = _overlayHeading.asStateFlow()

    private val locationManager: LocationManager? =
        context.getSystemService(Context.LOCATION_SERVICE) as? LocationManager
    private val sensorManager: SensorManager? =
        context.getSystemService(Context.SENSOR_SERVICE) as? SensorManager

    private var running = false
    private val liveLocation = LiveLocationPolicy()

    init {
        if (locationManager == null) {
            _authStatus.value = AuthStatus.UNSUPPORTED
        } else {
            refreshAuthStatus()
        }
    }

    // MARK: - Lifecycle

    /// On iOS this pops the system dialog. Android permission requests
    /// need an Activity result launcher, which lives in the composable
    /// layer (see GpsFixChip) — here we just re-read the current
    /// grant state so callers observing `authStatus` stay fresh.
    fun requestAuthorization() {
        refreshAuthStatus()
    }

    /// Report the outcome of a runtime permission request made by the
    /// UI layer, resolving the NOT_DETERMINED / DENIED ambiguity.
    fun onPermissionResult(granted: Boolean) {
        _authStatus.value =
            if (granted) AuthStatus.AUTHORIZED_WHEN_IN_USE else AuthStatus.DENIED
    }

    /// Begin 1 Hz location updates (GPS + network providers) and
    /// rotation-vector heading updates. No-op without permission or on
    /// unsupported hosts — mirroring the iOS stub path that "refuses
    /// to start".
    fun start() {
        val lm = locationManager ?: return
        refreshAuthStatus()
        if (!hasLocationPermission(context)) return
        if (running) return
        try {
            // 1 Hz matches the CoreLocation cadence the 120-sample
            // buffer was sized for. GPS_PROVIDER needs the FINE grant;
            // with a coarse-only ("Approximate location") grant we still
            // run on NETWORK_PROVIDER at degraded accuracy.
            val providers = if (hasFineLocationPermission(context)) {
                listOf(LocationManager.GPS_PROVIDER, LocationManager.NETWORK_PROVIDER)
            } else {
                listOf(LocationManager.NETWORK_PROVIDER)
            }
            for (provider in providers) {
                if (lm.allProviders.contains(provider)) {
                    lm.requestLocationUpdates(
                        provider,
                        1000L,
                        0f,
                        locationListener,
                        Looper.getMainLooper(),
                    )
                }
            }
            running = true
        } catch (_: SecurityException) {
            _authStatus.value = AuthStatus.DENIED
            return
        }
        sensorManager?.getDefaultSensor(Sensor.TYPE_ROTATION_VECTOR)?.let { sensor ->
            sensorManager.registerListener(headingListener, sensor, SensorManager.SENSOR_DELAY_UI)
        }
    }

    fun stop() {
        locationManager?.removeUpdates(locationListener)
        sensorManager?.unregisterListener(headingListener)
        running = false
    }

    // MARK: - Shared-instance subscriber ref-counting (mirror of iOS)

    /// Number of live `acquire()` holders on this instance.
    private var subscriberCount = 0

    /// Subscriber-counted `start()`: updates start on the 0 → 1 transition
    /// and keep running until the last holder calls `release()`. Passive
    /// consumers call this from the same DisposableEffect where they
    /// previously start()/stop()'d their own per-screen instance. Without
    /// a location grant start() still no-ops — the composable that owns
    /// the permission launcher calls `start()` directly on grant (the
    /// subscription is already counted, so the later release() balances).
    fun acquire() {
        subscriberCount += 1
        if (subscriberCount == 1) start()
    }

    /// Balances `acquire()`. The listeners fully stop when the last
    /// subscriber leaves, so the shared instance costs no battery while
    /// no screen is showing live GPS.
    fun release() {
        subscriberCount = maxOf(0, subscriberCount - 1)
        if (subscriberCount == 0) stop()
    }

    /// Grab the most recent `n` samples — what the centre-recording
    /// sheet feeds into `GPSAveraging.compute` once the averaging
    /// window elapses.
    fun recentSamples(n: Int): List<CLLocationSnapshot> =
        _buffer.value.takeLast(n)

    fun clearBuffer() {
        _buffer.value = emptyList()
    }

    /** Latch good satellite GPS at the near-tree capture, not at result Save. */
    fun treeCaptureFix(): CLLocationSnapshot? =
        if (hasFineLocationPermission(context)) liveLocation.treeFix(SystemClock.elapsedRealtime()) else null

    // MARK: - Internal

    private fun ingest(s: CLLocationSnapshot) {
        val next = _buffer.value + s
        _buffer.value =
            if (next.size > bufferCapacity) next.takeLast(bufferCapacity) else next
        _latestSnapshot.value = s
        if (this === sharedInstance) lastGlobalFix = s
    }

    private fun refreshAuthStatus() {
        if (locationManager == null) {
            _authStatus.value = AuthStatus.UNSUPPORTED
            return
        }
        if (hasLocationPermission(context)) {
            // Android runtime grants are foreground-only by default,
            // the analogue of CoreLocation's whenInUse.
            _authStatus.value = AuthStatus.AUTHORIZED_WHEN_IN_USE
        } else if (_authStatus.value != AuthStatus.DENIED) {
            _authStatus.value = AuthStatus.NOT_DETERMINED
        }
    }

    private val locationListener = object : LocationListener {
        override fun onLocationChanged(location: Location) {
            val source = when (location.provider) {
                LocationManager.GPS_PROVIDER -> LiveLocationPolicy.Source.GNSS
                LocationManager.NETWORK_PROVIDER -> LiveLocationPolicy.Source.NETWORK
                else -> return
            }
            val nowElapsedMs = SystemClock.elapsedRealtime()
            val fixElapsedMs = location.elapsedRealtimeNanos / 1_000_000L
            // Project monotonic fix age onto the phone's wall clock for
            // existing UI/export timestamps instead of mixing satellite UTC
            // with device UTC when deciding whether a fix is current.
            val snapshot = location.toCLLocationSnapshot(System.currentTimeMillis() - (nowElapsedMs - fixElapsedMs))
            liveLocation.offer(LiveLocationPolicy.Fix(snapshot, source, fixElapsedMs), nowElapsedMs,
                precisePermission = hasFineLocationPermission(context))?.let {
                ingest(it)
                liveLocation.treeFix(nowElapsedMs)?.let { treeFix -> _latestTreeSnapshot.value = treeFix }
            }
        }

        override fun onProviderEnabled(provider: String) {}
        override fun onProviderDisabled(provider: String) {}

        @Deprecated("Deprecated in API 29; required override on older devices")
        override fun onStatusChanged(provider: String?, status: Int, extras: android.os.Bundle?) {}
    }

    private val headingListener = object : SensorEventListener {
        private val rotationMatrix = FloatArray(9)
        private val orientation = FloatArray(3)
        private var lastOverlayNanos=0L

        override fun onSensorChanged(event: SensorEvent) {
            if (event.sensor.type != Sensor.TYPE_ROTATION_VECTOR) return
            SensorManager.getRotationMatrixFromVector(rotationMatrix, event.values)
            SensorManager.getOrientation(rotationMatrix, orientation)
            var deg = Math.toDegrees(orientation[0].toDouble())
            // Prefer true heading: add magnetic declination when we
            // have a fix to compute it at; fall back to magnetic
            // otherwise (mirror of the CLHeading trueHeading >= 0 rule).
            val snap = _latestSnapshot.value
            if (snap != null) {
                val field = GeomagneticField(
                    snap.latitude.toFloat(),
                    snap.longitude.toFloat(),
                    0f,
                    System.currentTimeMillis(),
                )
                deg += field.declination
            }
            _headingTrueDeg.value = (deg + 360.0) % 360.0
            // SensorEvent.values[4] is heading accuracy in radians; -1/missing
            // means unavailable, never a fabricated degree accuracy from HIGH/LOW.
            if(event.timestamp-lastOverlayNanos>=100_000_000L){
                lastOverlayNanos=event.timestamp
                val east=-rotationMatrix[2].toDouble();val north=-rotationMatrix[5].toDouble()
                val error=event.values.getOrNull(4)?.toDouble()?.takeIf{it.isFinite()&&it>=0}
                val fixAge=snap?.let{(System.currentTimeMillis()-it.timestamp)/1000.0}
                _overlayHeading.value=if(snap!=null&&fixAge!=null&&fixAge in 0.0..5.0&&error!=null&&
                    event.accuracy!=SensorManager.SENSOR_STATUS_UNRELIABLE&&kotlin.math.hypot(east,north)>.01){
                    val declination=GeomagneticField(snap.latitude.toFloat(),snap.longitude.toFloat(),0f,System.currentTimeMillis()).declination
                    OverlayHeading((Math.toDegrees(kotlin.math.atan2(east,north))+declination+360.0)%360.0,
                        Math.toDegrees(error),event.timestamp)
                }else null
            }
        }

        override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) {
            if(sensor?.type==Sensor.TYPE_ROTATION_VECTOR&&accuracy==SensorManager.SENSOR_STATUS_UNRELIABLE)_overlayHeading.value=null
        }
    }

    companion object {
        /// App-scoped instance for PASSIVE consumers — the map home's GPS
        /// chip + camera seeding, the scan screens' GpsFixChip, the
        /// plot mini-map, the cruise-mode navigation reads, and the plot
        /// start / stratum-draw single-fix stamps. One LocationManager
        /// client instead of one per screen; subscriber ref-counting
        /// (`acquire()`/`release()`) keeps it running while at least one
        /// screen holds it and fully stops it at zero. Mirror of iOS
        /// LocationService.shared.
        ///
        /// The GPS-AVERAGING flow (RecordCentreSheet / OffsetFlowScreen)
        /// deliberately does NOT use this instance: it `clearBuffer()`s and
        /// reads the rolling buffer as private state, which must stay
        /// isolated from passive subscribers.
        @Volatile
        private var sharedInstance: LocationService? = null

        fun shared(context: Context): LocationService =
            sharedInstance ?: synchronized(this) {
                sharedInstance
                    ?: LocationService(context.applicationContext).also { sharedInstance = it }
            }

        /// Most recent selected fix from the shared live client. Dedicated
        /// plot-centre averaging sessions cannot replace the map position.
        /// Tree captures use treeCaptureFix() for stricter GNSS quality.
        @Volatile
        var lastGlobalFix: CLLocationSnapshot? = null
            private set


        /// The runtime permissions the positioning stack requests. On
        /// Android 12+ FINE must be requested together with COARSE (a
        /// FINE-only request is ignored by the system), and the user may
        /// answer "Approximate location", granting only COARSE. Either
        /// grant lets the service run — coarse-only fixes simply classify
        /// to a worse tier downstream, matching iOS reduced-accuracy
        /// behaviour (LocationService.swift never gates on
        /// accuracyAuthorization).
        val PERMISSIONS: Array<String> = arrayOf(
            Manifest.permission.ACCESS_FINE_LOCATION,
            Manifest.permission.ACCESS_COARSE_LOCATION,
        )

        fun hasLocationPermission(context: Context): Boolean =
            PERMISSIONS.any {
                context.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED
            }

        /// Precise-location grant — required for GPS_PROVIDER updates.
        fun hasFineLocationPermission(context: Context): Boolean =
            context.checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) ==
                PackageManager.PERMISSION_GRANTED

        // (`tier(forHorizontalAccuracyM:)` — the old REQ-NAV-003
        // header-badge helper — is DELETED. It graded a SINGLE fix A below
        // 5 m and B below 10 m, which is the averaged-centre scale applied
        // to a one-shot reading: those two rows require a sample spread
        // under a bound and one fix has no spread to measure.
        // `GPSAveraging.classifySingleFix` is the rule for one fix, and it
        // is the only one. The badge that called this went with field
        // report F9, so nothing was left using it — and a dead second
        // answer to "what tier is this fix?" is exactly what the next
        // person finds first.)
    }
}
