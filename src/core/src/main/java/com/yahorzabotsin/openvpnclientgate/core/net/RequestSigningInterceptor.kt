package com.yahorzabotsin.openvpnclientgate.core.net

import com.yahorzabotsin.openvpnclientgate.core.net.device.DeviceCredentialProvider
import okhttp3.HttpUrl
import okhttp3.Interceptor
import okhttp3.Request
import okhttp3.Response

/**
 * Adds the signature headers to requests for the primary server.
 *
 * Must be installed as a *network* interceptor: it then runs for every hop of a redirect, so
 * headers copied onto a redirected request are removed before they can reach another host.
 */
class RequestSigningInterceptor(
    private val primary: HttpUrl,
    private val signer: AppRequestSigner,
    private val clock: ServerClock,
    private val appBuild: () -> Long,
    private val device: DeviceCredentialProvider? = null
) : Interceptor {

    override fun intercept(chain: Interceptor.Chain): Response {
        val original = chain.request()
        val request = original.newBuilder().apply { HEADERS.forEach { removeHeader(it) } }
        // Holds the proof of the last hop only, so an earlier attempt or redirect leaves none.
        original.tag(SentDeviceProof::class.java)?.value = null
        if (original.url.hasSameOrigin(primary)) sign(original, request)
        return chain.proceed(request.build())
    }

    private fun sign(original: Request, request: Request.Builder) {
        val build = appBuild()
        if (build <= 0L) return
        val time = clock.nowMs() / 1000
        val text = AppRequestSigner.signedText(original.method, original.url, time, build)
        request.header(HEADER_KEY, signer.keyId)
            .header(HEADER_BUILD, build.toString())
            .header(HEADER_TIME, time.toString())
            .header(HEADER_SIGN, signer.sign(text))

        val proof = device?.proofFor(original.url, text) ?: return
        original.tag(SentDeviceProof::class.java)?.value = proof
        request.header(HEADER_DEVICE_TOKEN, proof.token)
            .header(HEADER_DEVICE_SIGN, proof.signature)
    }

    companion object {
        const val HEADER_KEY = "X-App-Key"
        const val HEADER_BUILD = "X-App-Build"
        const val HEADER_TIME = "X-App-Time"
        const val HEADER_SIGN = "X-App-Sign"
        const val HEADER_DEVICE_TOKEN = "X-App-Device-Token"
        const val HEADER_DEVICE_SIGN = "X-App-Device-Sign"

        private val HEADERS = listOf(
            HEADER_KEY, HEADER_BUILD, HEADER_TIME, HEADER_SIGN,
            HEADER_DEVICE_TOKEN, HEADER_DEVICE_SIGN
        )
    }
}
