package com.hcjeong.forestix.common

/** Suppress only repeated + taps after a successful capture-stage transition. */
internal class HeightCaptureTapGate {
    private var lastTransitionMs: Long? = null

    fun allowsTap(nowMs: Long): Boolean = lastTransitionMs?.let {
        nowMs >= it && nowMs - it >= 400L
    } ?: true

    fun didAdvance(nowMs: Long) { lastTransitionMs = nowMs }

    fun reset() { lastTransitionMs = null }
}
