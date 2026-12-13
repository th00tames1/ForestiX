package com.hcjeong.forestix.ui.screens.dbh

import com.hcjeong.forestix.ui.screens.dbh.DepthMotionHintPhase.DISMISSED
import com.hcjeong.forestix.ui.screens.dbh.DepthMotionHintPhase.PENDING
import com.hcjeong.forestix.ui.screens.dbh.DepthMotionHintPhase.SHOWING
import org.junit.Assert.assertEquals
import org.junit.Test

class DepthMotionHintPolicyTest {
    @Test fun giveDepthTimeBeforeOfferingTheInitialIcon() {
        assertEquals(PENDING, PENDING.tick(stalled = false))
        assertEquals(SHOWING, PENDING.tick())
    }

    @Test fun immediateLockSkipsTheIconForTheRestOfTheVisit() {
        val phase = PENDING.tick(stalled = false, locked = true)
        assertEquals(DISMISSED, phase)
        assertEquals(DISMISSED, phase.tick())
    }

    @Test fun visibleDiameterEndsTheIconEvenIfStallAndSilenceHaveNotCleared() {
        val phase = SHOWING.tick(depthSilent = true, locked = true, diameterVisible = true)
        assertEquals(DISMISSED, phase)
        assertEquals(DISMISSED, phase.tick(depthSilent = true))
    }

    @Test fun aHeldLockWithoutAReadoutDoesNotHideInitialHelpWhenDepthHasStopped() {
        assertEquals(SHOWING, PENDING.tick(depthSilent = true, locked = true, specificError = true))
    }

    @Test fun endingTheAnimationDoesNotRequireAnyDepthAndCannotReplay() {
        // The screen timer enters DISMISSED even if not one frame has arrived.
        assertEquals(DISMISSED, DISMISSED.tick(depthSilent = true))
        assertEquals(DISMISSED, DISMISSED.tick(stalled = false))
        assertEquals(SHOWING, PENDING.tick(depthSilent = true))
    }

    @Test fun leavingAimingOrRestartingAcquisitionWhileTheIconShowsConsumesIt() {
        for (next in listOf(SHOWING.tick(active = false), SHOWING.tick(stalled = false))) {
            assertEquals(DISMISSED, next)
            assertEquals(DISMISSED, next.tick())
        }
    }

    @Test fun anActualWarningTakesPrecedence() {
        assertEquals(PENDING, PENDING.tick(specificError = true))
        assertEquals(PENDING, PENDING.tick(depthSilent = true, failure = true))
        assertEquals(DISMISSED, SHOWING.tick(failure = true))
    }

    @Test fun capturesAndGroundPlacementDoNotStartAnIcon() {
        assertEquals(PENDING, PENDING.tick(active = false, depthSilent = true))
    }

    private fun DepthMotionHintPhase.tick(
        active: Boolean = true,
        stalled: Boolean = true,
        depthSilent: Boolean = false,
        locked: Boolean = false,
        diameterVisible: Boolean = false,
        specificError: Boolean = false,
        failure: Boolean = false,
    ) = update(active, stalled, depthSilent, locked, diameterVisible, specificError, failure)
}
