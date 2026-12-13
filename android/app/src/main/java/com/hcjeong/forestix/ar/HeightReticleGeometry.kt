package com.hcjeong.forestix.ar

import kotlin.math.atan2
import kotlin.math.hypot

/** Geometry for the pixel actually sighted, independent of depth or ARCore. */
internal object HeightReticleGeometry {
    const val SIGHTING_SOURCE = "view_center"
    private const val MIN_HORIZONTAL_FRACTION = 1e-4

    /** The caller maps the reticle to native image pixels using the same frame as [cameraPose]. */
    fun worldDirectionForImagePixel(
        imageX: Float,
        imageY: Float,
        fx: Float,
        fy: Float,
        cx: Float,
        cy: Float,
        cameraPose: FloatArray,
    ): Vec3? {
        if (!imageX.isFinite() || !imageY.isFinite() || !cx.isFinite() || !cy.isFinite() ||
            !fx.isFinite() || !fy.isFinite() || fx <= 0f || fy <= 0f ||
            cameraPose.size != 16 || cameraPose.any { !it.isFinite() }
        ) return null

        // Image pixels are y-down; the AR camera is y-up and looks along -Z.
        // The pose is column-major camera-to-world, with no translation for a ray.
        val x = (imageX.toDouble() - cx) / fx
        val y = (cy.toDouble() - imageY) / fy
        val worldX = x * cameraPose[0] + y * cameraPose[4] - cameraPose[8]
        val worldY = x * cameraPose[1] + y * cameraPose[5] - cameraPose[9]
        val worldZ = x * cameraPose[2] + y * cameraPose[6] - cameraPose[10]
        val length = hypot(hypot(worldX, worldZ), worldY)
        if (!length.isFinite() || length <= 0.0) return null
        return Vec3((worldX / length).toFloat(), (worldY / length).toFloat(), (worldZ / length).toFloat())
    }

    fun pitch(direction: Vec3): Float {
        if (!direction.isFinite()) return Float.NaN
        val horizontal = hypot(direction.x.toDouble(), direction.z.toDouble())
        if (horizontal == 0.0 && direction.y == 0f) return Float.NaN
        return atan2(direction.y.toDouble(), horizontal).toFloat()
    }

    /** Locate the ray at a specified distance in the ground plane, not slant distance. */
    fun pointAtHorizontalDistance(origin: Vec3, direction: Vec3, distanceM: Float): Vec3? {
        if (!origin.isFinite() || !direction.isFinite() || !distanceM.isFinite() || distanceM < 0f) return null
        val horizontal = hypot(direction.x.toDouble(), direction.z.toDouble())
        val length = hypot(horizontal, direction.y.toDouble())
        if (length <= 0.0 || horizontal < MIN_HORIZONTAL_FRACTION * length) return null
        val scale = distanceM.toDouble() / horizontal
        return Vec3(
            (origin.x + direction.x * scale).toFloat(),
            (origin.y + direction.y * scale).toFloat(),
            (origin.z + direction.z * scale).toFloat(),
        ).takeIf { it.isFinite() }
    }

    private fun Vec3.isFinite() = x.isFinite() && y.isFinite() && z.isFinite()
}
