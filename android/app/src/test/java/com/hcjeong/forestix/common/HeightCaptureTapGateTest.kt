package com.hcjeong.forestix.common

import org.junit.Assert.*
import org.junit.Test

class HeightCaptureTapGateTest {
    @Test fun blocksOnlyRapidTapsAfterSuccessfulAdvance() {
        val gate = HeightCaptureTapGate()
        assertTrue(gate.allowsTap(1000))
        assertTrue(gate.allowsTap(1001)) // Previous capture did not advance.
        gate.didAdvance(1200)
        assertFalse(gate.allowsTap(1250))
        assertFalse(gate.allowsTap(1599))
        assertTrue(gate.allowsTap(1600))
        gate.didAdvance(1610)
        assertFalse(gate.allowsTap(1690))
        gate.reset()
        assertTrue(gate.allowsTap(1691))
    }
}
