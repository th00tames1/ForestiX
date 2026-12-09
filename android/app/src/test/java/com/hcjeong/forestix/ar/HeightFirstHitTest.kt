package com.hcjeong.forestix.ar

import com.hcjeong.forestix.common.MeasurementTargetRange.HEIGHT_ANCHOR_MAX_METERS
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
            assertNull(hit(Vec3(0f, 1.5f, -1f), kind).rangeRejection(HEIGHT_ANCHOR_MAX_METERS))
        }
    }

    @Test fun firstHitStillRespectsBothRangeLimits() {
        assertEquals(5f, HEIGHT_ANCHOR_MAX_METERS, 0f)
        assertEquals(com.hcjeong.forestix.sensors.DbhDepthInputPolicy.MAX_DISTANCE_M.toFloat(), HEIGHT_ANCHOR_MAX_METERS, 0f)
        for (d in listOf(.5f, 4f, 4.5f, 5f)) {
            assertNull(hit(Vec3(0f, 1.5f, -d)).rangeRejection(HEIGHT_ANCHOR_MAX_METERS))
        }
        assertEquals(Rejection.TOO_CLOSE, hit(Vec3(0f, 1.5f, -Math.nextDown(.5f))).rangeRejection(HEIGHT_ANCHOR_MAX_METERS))
        assertEquals(Rejection.TOO_FAR, hit(Vec3(0f, 1.5f, -Math.nextUp(5f))).rangeRejection(HEIGHT_ANCHOR_MAX_METERS))
        assertEquals(Rejection.UNAVAILABLE, hit(Vec3(0f, 1.5f, Float.NaN)).rangeRejection(HEIGHT_ANCHOR_MAX_METERS))
    }

    @Test fun firstTapUsesSlantRangeButWalkingStartsFromHorizontalDistance() {
        val point = hit(Vec3(0f, 1.8f, -.42f))
        assertNull(point.rangeRejection(HEIGHT_ANCHOR_MAX_METERS))
        assertEquals(.42f, point.horizontalRangeM, .00001f)
    }
}
