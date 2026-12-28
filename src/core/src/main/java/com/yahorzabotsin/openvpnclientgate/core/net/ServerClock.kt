package com.yahorzabotsin.openvpnclientgate.core.net

/** Device time corrected by the difference learned from the server, kept for the process lifetime. */
class ServerClock(private val deviceTimeMs: () -> Long = System::currentTimeMillis) {

    @Volatile
    private var offsetMs = 0L

    fun nowMs(): Long = deviceTimeMs() + offsetMs

    fun correct(serverTimeMs: Long) {
        offsetMs = serverTimeMs - deviceTimeMs()
    }
}
