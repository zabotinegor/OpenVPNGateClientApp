package com.yahorzabotsin.openvpnclientgate.core.net

import kotlin.math.min
import kotlin.random.Random

/** Bounded exponential backoff with jitter. */
object Backoff {
    /**
     * The wait before repeat number [attempt] (from 1): [baseMs] doubled for every further attempt,
     * at most [capMs], then spread over the upper half of that value.
     *
     * @param random a value in [0, 1).
     */
    fun delayMs(
        attempt: Int,
        baseMs: Long,
        capMs: Long,
        random: () -> Double = Random::nextDouble
    ): Long {
        val doublings = (attempt - 1).coerceIn(0, MAX_DOUBLINGS)
        val full = min(capMs, baseMs * (1L shl doublings))
        return full / 2 + (random() * (full - full / 2)).toLong()
    }

    private const val MAX_DOUBLINGS = 30
}
