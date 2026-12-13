package com.hcjeong.forestix.common

/** Presentation policy only; measurement eligibility comes from the existing save gate. */
internal enum class MeasurementExitAction {
    WAIT_FOR_SAVE, CONFIRM_DISCARD, LEAVE;

    companion object {
        fun decide(isBusy: Boolean, hasUnsavedResult: Boolean): MeasurementExitAction =
            if (isBusy) WAIT_FOR_SAVE else if (hasUnsavedResult) CONFIRM_DISCARD else LEAVE
    }
}
