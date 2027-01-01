package com.yahorzabotsin.openvpnclientgate.core.net

import org.junit.Assert.assertEquals
import org.junit.Test

class BackoffTest {

    @Test
    fun `the wait doubles up to the cap and is spread over its upper half`() {
        val lowest = (1..5).map { Backoff.delayMs(it, 1_000, 8_000) { 0.0 } }
        val highest = (1..5).map { Backoff.delayMs(it, 1_000, 8_000) { 0.999999 } }

        assertEquals(listOf(500L, 1_000L, 2_000L, 4_000L, 4_000L), lowest)
        assertEquals(listOf(999L, 1_999L, 3_999L, 7_999L, 7_999L), highest)
        assertEquals(4_000L, Backoff.delayMs(Int.MAX_VALUE, 1_000, 8_000) { 0.0 })
    }
}
