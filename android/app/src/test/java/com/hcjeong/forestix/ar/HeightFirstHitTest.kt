package com.hcjeong.forestix.ar

import com.hcjeong.forestix.common.MeasurementTargetRange.Rejection
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class HeightFirstHitTest {
    private val eye = Vec3(0f, 1.5f, 0f)
    private fun hit(point: Vec3, kind: String = "depth") = ArController.HeightAnchorHit(
        point, ArController.HeightCameraSnapshot(eye, 0f, true, FloatArray(16), 1L), kind)

    @Test fun oneInRangeHitNeedsNoHistoryOrConfidenceImage() {
        for (kind in listOf("depth", "plane")) {
            assertNull(hit(Vec3(0f, 1.5f, -1f), kind).rangeRejection(4f))
        }
    }

    @Test fun firstHitStillRespectsBothRangeLimits() {
        assertNull(hit(Vec3(0f, 1.5f, -.5f)).rangeRejection(4f))
        assertNull(hit(Vec3(0f, 1.5f, -4f)).rangeRejection(4f))
        assertEquals(Rejection.TOO_CLOSE, hit(Vec3(0f, 1.5f, -.49f)).rangeRejection(4f))
        assertEquals(Rejection.TOO_FAR, hit(Vec3(0f, 1.5f, -4.01f)).rangeRejection(4f))
        assertEquals(Rejection.UNAVAILABLE, hit(Vec3(0f, 1.5f, Float.NaN)).rangeRejection(4f))
    }

    @Test fun firstTapUsesSlantRangeButWalkingStartsFromHorizontalDistance() {
        val point = hit(Vec3(0f, 1.8f, -.42f))
        assertNull(point.rangeRejection(4f))
        assertEquals(.42f, point.horizontalRangeM, .00001f)
    }
}
