package com.hcjeong.forestix.ar

import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.hypot
import kotlin.math.sin
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class HeightReticleGeometryTest {
    private fun pose(
        right: Vec3 = Vec3(1f, 0f, 0f),
        up: Vec3 = Vec3(0f, 1f, 0f),
        back: Vec3 = Vec3(0f, 0f, 1f),
        origin: Vec3 = Vec3(0f, 0f, 0f),
    ) = floatArrayOf(
        right.x, right.y, right.z, 0f,
        up.x, up.y, up.z, 0f,
        back.x, back.y, back.z, 0f,
        origin.x, origin.y, origin.z, 1f,
    )

    private fun checkVector(expected: Vec3, actual: Vec3, tolerance: Float = 1e-5f) {
        assertEquals(expected.x, actual.x, tolerance)
        assertEquals(expected.y, actual.y, tolerance)
        assertEquals(expected.z, actual.z, tolerance)
    }

    @Test fun centeredPrincipalPointMatchesOpticalAxisAndIgnoresTranslation() {
        val tilt = .35f
        val up = Vec3(0f, cos(tilt), sin(tilt))
        val back = Vec3(0f, -sin(tilt), cos(tilt))
        val matrix = pose(up = up, back = back, origin = Vec3(12f, 2f, -8f))
        val ray = HeightReticleGeometry.worldDirectionForImagePixel(320f, 240f, 500f, 520f, 320f, 240f, matrix)!!
        checkVector(back * -1f, ray)
        assertEquals(tilt, HeightReticleGeometry.pitch(ray), 1e-6f)
    }

    @Test fun portraitCroppedReticleProjectsBackToSameViewPixelAndHorizontalDistance() {
        // A synthetic portrait transform, representing a rotated cropped preview.
        val viewX = 300f
        val viewY = 560f
        val imageX = 170f + .5f * viewY
        val imageY = 360f - .5f * viewX
        val fx = 500f
        val fy = 550f
        val cx = 400f
        val cy = 225f
        val tilt = .55f
        val right = Vec3(1f, 0f, 0f)
        val up = Vec3(0f, cos(tilt), sin(tilt))
        val back = Vec3(0f, -sin(tilt), cos(tilt))
        val origin = Vec3(4f, 1.7f, -9f)
        val matrix = pose(right, up, back, origin)
        val ray = HeightReticleGeometry.worldDirectionForImagePixel(imageX, imageY, fx, fy, cx, cy, matrix)!!
        val marker = HeightReticleGeometry.pointAtHorizontalDistance(origin, ray, 14f)!!
        val offset = marker - origin
        val forward = -offset.dot(back)
        val projectedX = cx + fx * offset.dot(right) / forward
        val projectedY = cy - fy * offset.dot(up) / forward
        assertEquals(viewX, (360f - projectedY) / .5f, 2e-4f)
        assertEquals(viewY, (projectedX - 170f) / .5f, 2e-4f)
        assertEquals(14f, hypot(offset.x, offset.z), 2e-6f)
        assertEquals(atan2(offset.y, 14f), HeightReticleGeometry.pitch(ray), 1e-6f)
    }

    @Test fun rollingDeviceRotatesWhichSensorAxisChangesElevation() {
        val rightTowardWorldUp = pose(right = Vec3(0f, 1f, 0f), up = Vec3(-1f, 0f, 0f))
        val rightTowardWorldDown = pose(right = Vec3(0f, -1f, 0f), up = Vec3(1f, 0f, 0f))
        val angle = atan2(.1f, 1f)
        for ((matrix, expected) in listOf(rightTowardWorldUp to angle, rightTowardWorldDown to -angle)) {
            val ray = HeightReticleGeometry.worldDirectionForImagePixel(370f, 240f, 500f, 520f, 320f, 240f, matrix)!!
            assertEquals(expected, HeightReticleGeometry.pitch(ray), 1e-6f)
        }
        // On a level, unrolled camera moving up in image pixels raises the aim.
        val unrolled = HeightReticleGeometry.worldDirectionForImagePixel(320f, 188f, 500f, 520f, 320f, 240f, pose())!!
        assertEquals(angle, HeightReticleGeometry.pitch(unrolled), 1e-6f)
    }

    @Test fun changingRayLengthDoesNotChangeAngleOrPoint() {
        val origin = Vec3(-3f, 1.5f, 8f)
        val ray = Vec3(.2f, .6f, -.7f)
        val expected = HeightReticleGeometry.pointAtHorizontalDistance(origin, ray, 18f)!!
        for (scale in listOf(.0001f, .3f, 10f, 1000f)) {
            val scaled = ray * scale
            assertEquals(HeightReticleGeometry.pitch(ray), HeightReticleGeometry.pitch(scaled), 1e-6f)
            checkVector(expected, HeightReticleGeometry.pointAtHorizontalDistance(origin, scaled, 18f)!!)
        }
    }

    @Test fun invalidCameraInputsReturnNoReticleRay() {
        val identity = pose()
        assertNull(HeightReticleGeometry.worldDirectionForImagePixel(Float.NaN, 240f, 500f, 520f, 320f, 240f, identity))
        assertNull(HeightReticleGeometry.worldDirectionForImagePixel(320f, 240f, 0f, 520f, 320f, 240f, identity))
        assertNull(HeightReticleGeometry.worldDirectionForImagePixel(320f, 240f, 500f, -520f, 320f, 240f, identity))
        assertNull(HeightReticleGeometry.worldDirectionForImagePixel(320f, 240f, 500f, 520f, 320f, 240f, FloatArray(15)))
        assertNull(HeightReticleGeometry.worldDirectionForImagePixel(320f, 240f, 500f, 520f, 320f, 240f, FloatArray(16)))
        val invalidPose = identity.copyOf().apply { this[8] = Float.POSITIVE_INFINITY }
        assertNull(HeightReticleGeometry.worldDirectionForImagePixel(320f, 240f, 500f, 520f, 320f, 240f, invalidPose))
    }

    @Test fun nearVerticalOrInvalidDirectionCannotPlaceDistanceMarker() {
        val origin = Vec3(0f, 1f, 0f)
        val vertical = Vec3(0f, 1f, 0f)
        assertEquals((Math.PI / 2).toFloat(), HeightReticleGeometry.pitch(vertical), 1e-6f)
        for (direction in listOf(vertical, Vec3(.00008f, 1f, 0f), Vec3(0f, 0f, 0f), Vec3(Float.NaN, 1f, 0f))) {
            assertNull(HeightReticleGeometry.pointAtHorizontalDistance(origin, direction, 12f))
        }
        assertTrue(HeightReticleGeometry.pitch(Vec3(0f, 0f, 0f)).isNaN())
        assertNull(HeightReticleGeometry.pointAtHorizontalDistance(origin, Vec3(0f, 0f, -1f), -1f))
        assertNull(HeightReticleGeometry.pointAtHorizontalDistance(origin, Vec3(0f, 0f, -1f), Float.NaN))
    }
}
