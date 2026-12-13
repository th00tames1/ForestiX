package com.hcjeong.forestix.ui.screens.dbh

internal const val DEPTH_MOTION_HINT_DURATION_MS = 2_400

/** One optional introduction per screen visit. Never gates an estimate or shutter. */
internal enum class DepthMotionHintPhase {
    PENDING, SHOWING, DISMISSED;

    fun update(
        active: Boolean,
        stalled: Boolean,
        depthSilent: Boolean,
        locked: Boolean,
        diameterVisible: Boolean,
        specificError: Boolean,
        failure: Boolean,
    ): DepthMotionHintPhase = when {
        this == DISMISSED || diameterVisible || (active && locked && !depthSilent) -> DISMISSED
        active && stalled && !failure && (depthSilent || (!locked && !specificError)) -> SHOWING
        // If an interruption hides an already-shown hint, don't replay it.
        this == SHOWING -> DISMISSED
        else -> PENDING
    }
}
