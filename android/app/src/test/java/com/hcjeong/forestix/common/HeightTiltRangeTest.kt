package com.hcjeong.forestix.common

import com.hcjeong.forestix.ar.Vec3
import com.hcjeong.forestix.common.CameraPoseSpeedGuard.Verdict.CHECKING
import com.hcjeong.forestix.common.CameraPoseSpeedGuard.Verdict.USABLE
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class HeightTiltRangeTest {
    private val guard = CameraPoseSpeedGuard()
    private fun frame(i: Int, range: Float, pitch: Float, origin: Float = 0f) =
        guard.observe(Vec3(origin + range, 0f, 0f), 1.0 + i / 30.0, Vec3(origin, 0f, 0f), pitch)

    @Test fun tiltDoesNotPassASpreadOutRangeErrorOrWrongPlateau() {
        assertEquals(USABLE, frame(0, 2f, 0f))
        for (i in 1..15) assertEquals(CHECKING, frame(i, 2f + i * .09f, i * .04f))
        for (i in 16..100) assertEquals(CHECKING, frame(i, 3.35f, 0f))
        assertEquals(2f, checkNotNull(guard.heldTiltOffset).x, .0001f)
        for (i in 101..112) frame(i, 2.01f, 0f)
        assertEquals(USABLE, guard.state)
        assertNull(guard.heldTiltOffset)
    }

    @Test fun tiltingToAimAtTheBaseOrTopDoesNotRequireReturningToEyeLevel() {
        frame(0, 14f, 0f)
        for (i in 1..12) frame(i, 14f, -i * .04f)
        for (i in 13..24) frame(i, 14f, -.48f)
        assertEquals(USABLE, guard.state)
        for (i in 25..48) frame(i, 14f, -.48f + (i - 24) * .05f)
        for (i in 49..60) frame(i, 14f, .72f)
        assertEquals(USABLE, guard.state)
        assertEquals(USABLE, frame(61, 14f, .72f))
    }

    @Test fun steadyPitchWalkAndSharedWorldTranslationStillPass() {
        for (i in 0..150) {
            val pitch = -.22f + .032f * kotlin.math.sin(i * .38f)
            assertEquals(USABLE, frame(i, 2f + i * .04f, pitch, if (i < 60) 0f else 4f))
        }
    }

    @Test fun gradualTiltStillProtectsTheUntiltedRange() {
        frame(0, 2f, 0f)
        for (i in 1..20) frame(i, 2f + .08f * i, -.01f * i)
        assertEquals(CHECKING, guard.state)
        assertEquals(2f, checkNotNull(guard.heldTiltOffset).x, .0001f)
    }

    @Test fun duplicateFramesAndTrackingGapsCannotVerifyAHold() {
        frame(0, 2f, 0f)
        assertEquals(CHECKING, frame(1, 2.3f, .1f))
        repeat(30) { assertEquals(CHECKING, frame(2, 2f, .1f)) }
        guard.interrupt()
        assertEquals(CHECKING, frame(30, 2f, .1f))
        assertEquals(CHECKING, frame(31, 2f, .1f))
        assertEquals(CHECKING, frame(60, 2f, .1f))
        for (i in 61..72) frame(i, 2f, .1f)
        assertEquals(USABLE, guard.state)
    }
}
