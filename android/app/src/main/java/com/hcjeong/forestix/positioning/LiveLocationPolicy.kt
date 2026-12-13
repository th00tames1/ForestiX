package com.hcjeong.forestix.positioning

import kotlin.math.max

/**
 * Arbitrates framework fixes before they reach the map or the capture screens.
 * Arrival order is not quality: a cell/Wi-Fi update must not replace good GNSS
 * just because it was delivered last. Elapsed time is monotonic since boot.
 */
internal class LiveLocationPolicy {
    enum class Source { GNSS, NETWORK }

    data class Fix(
        val snapshot: CLLocationSnapshot,
        val source: Source,
        val elapsedMs: Long,
    )

    private var last: Fix? = null
    private var pendingJump: Fix? = null
    private var pendingCount = 0

    fun offer(fix: Fix, nowMs: Long, precisePermission: Boolean): CLLocationSnapshot? {
        val sample = fix.snapshot
        val ageMs = nowMs - fix.elapsedMs
        if (fix.elapsedMs <= 0L || ageMs !in 0L..FRESH_MS ||
            !sample.latitude.isFinite() || sample.latitude !in -90.0..90.0 ||
            !sample.longitude.isFinite() || sample.longitude !in -180.0..180.0 ||
            (sample.latitude == 0.0 && sample.longitude == 0.0) ||
            !sample.horizontalAccuracyM.isFinite() || sample.horizontalAccuracyM <= 0 ||
            (precisePermission && sample.horizontalAccuracyM > MAP_ACCURACY_M)) return null

        val old = last
        if (old != null) {
            if (fix.elapsedMs < old.elapsedMs ||
                (fix.elapsedMs == old.elapsedMs && !(old.source == Source.NETWORK && fix.source == Source.GNSS))) return null
            val gapMs = fix.elapsedMs - old.elapsedMs
            val oldAccuracy = old.snapshot.horizontalAccuracyM
            val newAccuracy = sample.horizontalAccuracyM
            // A recent, reasonably accurate satellite fix wins even if a
            // network estimate arrives for an apparent new position.
            if (precisePermission && old.source == Source.GNSS && fix.source == Source.NETWORK &&
                oldAccuracy <= MAP_ACCURACY_M && gapMs <= GNSS_PRIORITY_MS) return null
            if (gapMs <= FRESH_MS && (newAccuracy > max(oldAccuracy * 2.5, oldAccuracy + 10.0) ||
                    (old.source == Source.GNSS && oldAccuracy <= TREE_ACCURACY_M && newAccuracy > TREE_ACCURACY_M))) return null

            if (oldAccuracy <= MAP_ACCURACY_M && newAccuracy <= MAP_ACCURACY_M && gapMs <= JUMP_MEMORY_MS) {
                val moveAllowance = max(80.0, oldAccuracy + newAccuracy + 30.0 * gapMs / 1_000.0)
                if (distance(old, fix) > moveAllowance) {
                    // Never let network alone move an already located map a
                    // long way. Confirm a legitimate relocation with multiple
                    // independently timestamped nearby GNSS fixes.
                    if (fix.source == Source.NETWORK) return null
                    val pending = pendingJump
                    if (pending != null && fix.elapsedMs <= pending.elapsedMs) return null
                    val consecutive = pending != null &&
                        fix.elapsedMs - pending.elapsedMs in 250L..FRESH_MS &&
                        distance(pending, fix) <= 30.0 + pending.snapshot.horizontalAccuracyM + newAccuracy
                    pendingJump = fix
                    pendingCount = if (consecutive) pendingCount + 1 else 1
                    if (pendingCount < 3) return null
                }
            }
        }
        pendingJump = null
        pendingCount = 0
        last = fix
        return sample
    }

    /** No suitable location leaves the coordinate blank, never the DBH/height. */
    fun treeFix(nowMs: Long): CLLocationSnapshot? =
        last?.takeIf {
            it.source == Source.GNSS && nowMs - it.elapsedMs in 0L..FRESH_MS &&
                it.snapshot.horizontalAccuracyM <= TREE_ACCURACY_M
        }?.snapshot

    private fun distance(a: Fix, b: Fix): Double = GeoMath.distanceM(
        a.snapshot.latitude, a.snapshot.longitude, b.snapshot.latitude, b.snapshot.longitude,
    ).takeIf { it.isFinite() } ?: Double.POSITIVE_INFINITY

    private companion object {
        const val FRESH_MS = 5_000L
        const val GNSS_PRIORITY_MS = 15_000L
        const val JUMP_MEMORY_MS = 45_000L
        const val MAP_ACCURACY_M = 50.0
        const val TREE_ACCURACY_M = 25.0
    }
}
