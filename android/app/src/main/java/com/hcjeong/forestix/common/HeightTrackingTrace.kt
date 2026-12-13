package com.hcjeong.forestix.common

import com.hcjeong.forestix.ar.Vec3
import kotlin.math.abs
import kotlin.math.hypot

internal data class HeightTrackingFrame(
    val arNs: Long,
    val hostNs: Long,
    val camera: Vec3?,
    val anchor: Vec3?,
    val pitchRad: Float?,
    val tracking: Boolean,
    val trackingFailure: String?,
    val trustedRangeM: Float?,
    val verdict: CameraPoseSpeedGuard.Verdict,
) {
    val observedRangeM: Float? get() = camera?.let { c ->
        anchor?.let { a -> hypot(c.x - a.x, c.z - a.z).takeIf(Float::isFinite) }
    }
}

internal class HeightTrackingTrace {
    data class Window(val triggeredNs: Long, val samples: List<HeightTrackingFrame>, val complete: Boolean)
    data class Attempt(val id: String, val initialRangeM: Float, val windows: List<Window>, val suppressed: Int)
    private data class OpenWindow(val start: Long, val frames: MutableList<HeightTrackingFrame>)
    private val recent = ArrayDeque<HeightTrackingFrame>()
    private val windows = ArrayList<Window>()
    private var active: OpenWindow? = null
    private var id: String? = null
    private var initialRangeM = 0f
    private var lastAr = 0L
    private var lastHost = 0L
    private var discrepancy = false
    private var suppressed = 0
    private var finished: Attempt? = null

    fun begin(id: String, rangeM: Float) {
        this.id = id; initialRangeM = rangeM; finished = null
        windows.clear(); recent.clear(); active = null
        lastAr = 0L; lastHost = 0L; discrepancy = false; suppressed = 0
    }

    fun observe(frame: HeightTrackingFrame) {
        if (id == null || frame.arNs <= lastAr || frame.hostNs <= lastHost) return
        lastAr = frame.arNs; lastHost = frame.hostNs
        val time = frame.hostNs
        val played = active
        if (played != null && time - played.start > WINDOW_NS) finishWindow(complete = true)
        while (recent.isNotEmpty() && (time - recent.first().hostNs > WINDOW_NS || recent.size >= MAX_PRE))
            recent.removeFirst()

        val observed = frame.observedRangeM
        val trusted = frame.trustedRangeM
        val suspect = observed != null && trusted != null &&
            (frame.verdict == CameraPoseSpeedGuard.Verdict.CHECKING || frame.verdict == CameraPoseSpeedGuard.Verdict.RETAKE) &&
            abs(observed - trusted) >= maxOf(.12f, .015f * trusted)
        if (suspect && !discrepancy && active == null) {
            if (windows.size < MAX_WINDOWS) active = OpenWindow(time, recent.toMutableList())
            else suppressed++
        }
        if (suspect || frame.verdict == CameraPoseSpeedGuard.Verdict.USABLE) discrepancy = suspect
        active?.let { if (it.frames.size < MAX_SAMPLES) it.frames.add(frame) }
        recent.addLast(frame)
    }

    // Repeated finish (e.g. Retake from an already computed result) returns
    // the same evidence and ID without recording the next tree's observations.
    fun finish(id: String): Attempt? {
        if (this.id != id) return finished?.takeIf { it.id == id }
        finishWindow(complete = active?.let { lastHost - it.start >= WINDOW_NS } ?: false)
        return Attempt(id, initialRangeM, windows.toList(), suppressed).also {
            finished = it
            this.id = null
            recent.clear(); windows.clear()
        }
    }

    private fun finishWindow(complete: Boolean) {
        val w = active ?: return
        windows.add(Window(w.start, w.frames.toList(), complete && w.frames.size < MAX_SAMPLES))
        active = null
    }

    companion object {
        const val WINDOW_NS = 2_000_000_000L
        private const val MAX_WINDOWS = 3
        private const val MAX_PRE = 128
        private const val MAX_SAMPLES = 256
    }
}
