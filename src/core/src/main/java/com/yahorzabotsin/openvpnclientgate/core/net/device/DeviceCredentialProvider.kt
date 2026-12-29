package com.yahorzabotsin.openvpnclientgate.core.net.device

import okhttp3.HttpUrl

/** The device headers for one request: the server token and the signature of the signed text. */
class DeviceProof(
    val token: String,
    val signature: String,
    val expiresAtMs: Long = Long.MAX_VALUE
)

interface DeviceCredentialProvider {
    /**
     * Never waits for the network: returns what is ready now, or null, and starts any exchange
     * or renewal in the background.
     */
    fun proofFor(url: HttpUrl, text: ByteArray): DeviceProof?

    /**
     * The server refused the device proof of a request to [url] that carried [sent], or none.
     *
     * A token that is still valid is dropped and the next exchange waits for a long pause. Without
     * one, and only when [canRepeat], this may wait a short time for a token exchange shared by all
     * callers. Never waits on the main thread.
     *
     * @return true when the request is worth sending once more.
     */
    fun onRefused(url: HttpUrl, sent: DeviceProof?, canRepeat: Boolean): Boolean
}
