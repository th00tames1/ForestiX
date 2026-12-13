package com.hcjeong.forestix.positioning

import com.hcjeong.forestix.positioning.LiveLocationPolicy.Source.GNSS
import com.hcjeong.forestix.positioning.LiveLocationPolicy.Source.NETWORK
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class LiveLocationPolicyTest {
    private fun fix(
        elapsedMs: Long,
        latitude: Double = 44.55,
        accuracy: Double = 5.0,
        source: LiveLocationPolicy.Source = GNSS,
    ) = LiveLocationPolicy.Fix(CLLocationSnapshot(latitude, -123.11, accuracy, 123456L), source, elapsedMs)

    @Test fun networkCannotClobberLiveGnssEvenWithGoodClaimedAccuracy() {
        val policy = LiveLocationPolicy()
        val trunk = fix(10_000)
        assertEquals(trunk.snapshot, policy.offer(trunk, 10_001, precisePermission = true))
        assertNull(policy.offer(fix(11_000, 44.60, source = NETWORK), 11_001, precisePermission = true))
        assertEquals(trunk.snapshot, policy.treeFix(11_001))
        assertNull(policy.offer(fix(26_000, 44.60, source = NETWORK), 26_001, precisePermission = true))
        assertNull(policy.treeFix(26_001))
    }

    @Test fun oneGnssTeleportDoesNotReplaceTheTreeFixButRealRelocationRecovers() {
        val policy = LiveLocationPolicy()
        val trunk = fix(10_000)
        policy.offer(trunk, 10_000, precisePermission = true)
        assertNull(policy.offer(fix(11_000, 44.60), 11_000, precisePermission = true))
        assertEquals(trunk.snapshot, policy.treeFix(11_000))
        val near = fix(12_000, 44.55001)
        assertEquals(near.snapshot, policy.offer(near, 12_000, precisePermission = true))

        assertNull(policy.offer(fix(13_000, 44.60), 13_000, precisePermission = true))
        assertNull(policy.offer(fix(14_000, 44.60001), 14_000, precisePermission = true))
        val moved = fix(15_000, 44.60002)
        assertEquals(moved.snapshot, policy.offer(moved, 15_000, precisePermission = true))
        assertEquals(moved.snapshot, policy.treeFix(15_000))
    }

    @Test fun approximateProviderCanDisplayButCannotStampTree() {
        val policy = LiveLocationPolicy()
        val approximate = fix(1_000, accuracy = 2_000.0, source = NETWORK)
        assertNull(policy.offer(approximate, 1_000, precisePermission = true))
        assertEquals(approximate.snapshot, policy.offer(approximate, 1_000, precisePermission = false))
        assertNull(policy.treeFix(1_000))
        val mapOnly = fix(8_000, accuracy = 40.0)
        assertEquals(mapOnly.snapshot, policy.offer(mapOnly, 8_000, precisePermission = true))
        assertNull(policy.treeFix(8_000))
    }

    @Test fun timestampsUseElapsedAgeAndCannotBeRefreshedByReplayedFix() {
        val policy = LiveLocationPolicy()
        val trunk = fix(20_000)
        assertNull(policy.offer(fix(13_000), 20_000, precisePermission = true))
        assertNull(policy.offer(fix(25_000), 20_000, precisePermission = true))
        assertNull(policy.offer(fix(19_000, Double.NaN), 20_000, precisePermission = true))
        assertEquals(trunk.snapshot, policy.offer(trunk, 20_000, precisePermission = true))
        assertNull(policy.offer(trunk, 24_000, precisePermission = true))
        assertNull(policy.offer(fix(19_500), 24_000, precisePermission = true))
        assertEquals(trunk.snapshot, policy.treeFix(25_000))
        assertNull(policy.treeFix(25_001))
    }

    @Test fun recentlyGoodGpsIsNotReplacedByANewerLowQualitySatelliteFix() {
        val policy = LiveLocationPolicy()
        val good = fix(20_000, accuracy = 21.0)
        assertEquals(good.snapshot, policy.offer(good, 20_000, precisePermission = true))
        assertNull(policy.offer(fix(21_000, accuracy = 30.0), 21_000, precisePermission = true))
        assertEquals(good.snapshot, policy.treeFix(21_000))
        val mapOnly = fix(26_000, accuracy = 30.0)
        assertEquals(mapOnly.snapshot, policy.offer(mapOnly, 26_000, precisePermission = true))
        assertNull(policy.treeFix(26_000))
    }
}
