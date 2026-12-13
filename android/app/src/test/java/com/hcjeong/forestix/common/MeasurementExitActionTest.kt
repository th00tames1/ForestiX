package com.hcjeong.forestix.common

import org.junit.Assert.assertEquals
import org.junit.Test

class MeasurementExitActionTest {
    @Test fun leaveWithoutPromptBeforeResultOrAfterARejectedNonMeasurement() {
        assertEquals(MeasurementExitAction.LEAVE,
            MeasurementExitAction.decide(isBusy = false, hasUnsavedResult = false))
    }

    @Test fun confirmDiscardWhenAValidResultCanStillBeSaved() {
        assertEquals(MeasurementExitAction.CONFIRM_DISCARD,
            MeasurementExitAction.decide(isBusy = false, hasUnsavedResult = true))
    }

    @Test fun waitForAnInFlightSaveRegardlessOfResultVisibility() {
        assertEquals(MeasurementExitAction.WAIT_FOR_SAVE,
            MeasurementExitAction.decide(isBusy = true, hasUnsavedResult = false))
        assertEquals(MeasurementExitAction.WAIT_FOR_SAVE,
            MeasurementExitAction.decide(isBusy = true, hasUnsavedResult = true))
    }
}
