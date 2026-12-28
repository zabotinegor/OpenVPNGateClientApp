package com.yahorzabotsin.openvpnclientgate.core.net.device

import okhttp3.HttpUrl

/** The device headers for one request: the server token and the signature of the signed text. */
class DeviceProof(val token: String, val signature: String)

interface DeviceCredentialProvider {
    /**
     * Never waits for the network: returns what is ready now, or null, and starts any exchange
     * or renewal in the background.
     */
    fun proofFor(url: HttpUrl, text: ByteArray): DeviceProof?

    /** The server refused a request that carried [token]. */
    fun onRefused(token: String)
}
