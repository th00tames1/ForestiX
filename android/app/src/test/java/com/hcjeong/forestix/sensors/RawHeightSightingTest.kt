package com.hcjeong.forestix.sensors

import kotlinx.serialization.json.double
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class RawHeightSightingTest {
    private val timestamp = 123_456_789_000L
    private val pose = floatArrayOf(
        1f, 0f, 0f, 0f,
        0f, 1f, 0f, 0f,
        0f, 0f, 1f, 0f,
        2f, 3f, 4f, 1f,
    )

    private fun sighting(
        time: Long = timestamp,
        u: Float = 964.5f,
        width: Int = 1920,
        focal: Float = 1530f,
        cameraPose: FloatArray = pose,
    ): RawHeightSighting? = RawHeightSighting.fromArCore(
        time, u, 541f, width, 1080, focal, 1540f, 966f, 533f, cameraPose,
    )

    @Test fun nativeGeometryIsFrozenInColumnMajorOrderWithoutRgbOrDepth() {
        val captured = requireNotNull(sighting())
        pose[12] = 12f  // The later camera pose must not change the recorded sighting.
        val manifest = captured.json(rgbWritten = false, rgbSourceFrameId = null)
        fun numbers(key: String) = manifest.getValue(key).jsonArray.map { it.jsonPrimitive.double }
        assertEquals("arcore_frame_ns:$timestamp", manifest.getValue("source_frame_id").jsonPrimitive.content)
        assertEquals(123.456789, manifest.getValue("camera_frame_seconds").jsonPrimitive.double, 1e-12)
        assertEquals("camera_pixels_native", manifest.getValue("coordinate_space").jsonPrimitive.content)
        assertEquals(listOf(964.5, 541.0), numbers("image_pixel"))
        assertEquals(1920, manifest.getValue("image_width").jsonPrimitive.int)
        assertEquals(1080, manifest.getValue("image_height").jsonPrimitive.int)
        assertEquals(listOf(1530.0, 0.0, 0.0, 0.0, 1540.0, 0.0, 966.0, 533.0, 1.0), numbers("intrinsics"))
        assertEquals(listOf(2.0, 3.0, 4.0, 1.0), numbers("camera_pose").takeLast(4))
        assertEquals("unavailable", manifest.getValue("rgb_frame_relation").jsonPrimitive.content)
    }

    @Test fun frameRelationRequiresASuccessfullyWrittenJpegAndItsExplicitIdentity() {
        val captured = requireNotNull(sighting())
        fun relation(written: Boolean, sourceFrameId: String?) =
            captured.json(written, sourceFrameId).getValue("rgb_frame_relation").jsonPrimitive.content
        assertEquals("unavailable", relation(false, captured.sourceFrameId))
        assertEquals("unverified", relation(true, null))
        assertEquals("unverified", relation(true, ""))
        assertEquals("same", relation(true, captured.sourceFrameId))
        assertEquals("different", relation(true, "arcore_frame_ns:${timestamp + 1}"))
    }

    @Test fun absentOrInvalidDiagnosticDoesNotCreateAnAimAttachment() {
        assertNull(RawCaptureStore.HeightAim(frame = null, rgb = null).sighting)
        assertNull(sighting(time = 0))
        assertNull(sighting(width = 0))
        assertNull(sighting(u = Float.NaN))
        assertNull(sighting(focal = Float.POSITIVE_INFINITY))
        assertNull(sighting(cameraPose = pose.copyOf(15)))
        assertNull(sighting(cameraPose = pose.copyOf().apply { this[12] = Float.NaN }))
    }
}
