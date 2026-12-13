package com.hcjeong.forestix.common

import com.hcjeong.forestix.ar.Vec3
import com.hcjeong.forestix.common.CameraPoseSpeedGuard.Verdict
import org.junit.Assert.*
import org.junit.Test

class HeightTrackingTraceTest {
    private val trace = HeightTrackingTrace()
    private fun frame(ms: Long, suspect: Boolean = false, range: Float = if (suspect) 3f else 2f) =
        HeightTrackingFrame(ms * 1_000_000, ms * 1_000_000, Vec3(range, 0f, 0f), Vec3(0f, 0f, 0f),
            0f, true, null, 2f, if (suspect) Verdict.CHECKING else Verdict.USABLE)

    @Test fun onlyTwoSecondsEitherSideOfTheJumpArePersisted() {
        trace.begin("a", 2f)
        for (ms in 50L..8000L step 50) trace.observe(frame(ms, suspect = ms == 4000L))
        val record = checkNotNull(trace.finish("a"))
        val w = record.windows.single()
        assertTrue(w.complete)
        assertEquals(2000L, w.samples.first().hostNs / 1_000_000L)
        assertEquals(6000L, w.samples.last().hostNs / 1_000_000L)
        assertEquals(81, w.samples.size)
    }

    @Test fun retakeKeepsPartialWindowAndDoesNotLeakToNextTree() {
        trace.begin("a", 2f)
        trace.observe(frame(1000))
        repeat(30) { trace.observe(frame(1100, true)) }
        trace.observe(frame(1200, true))
        val record = checkNotNull(trace.finish("a"))
        assertEquals(3, record.windows.single().samples.size)
        assertFalse(record.windows.single().complete)
        assertEquals(record, trace.finish("a"))
        trace.begin("b", 4f)
        trace.observe(frame(1300, true, 2.01f))
        assertNull(trace.finish("a"))
        assertTrue(checkNotNull(trace.finish("b")).windows.isEmpty())
    }

    @Test fun boundedRecorderDoesNotGrowOverRepeatedJumps() {
        trace.begin("a", 2f)
        for (ms in 50L..20000L step 50) trace.observe(frame(ms, suspect = ms % 3000 == 0L))
        val record = checkNotNull(trace.finish("a"))
        assertEquals(3, record.windows.size)
        assertEquals(3, record.suppressed)
    }
}
