package com.yahorzabotsin.openvpnclientgate.core.net

import com.yahorzabotsin.openvpnclientgate.core.net.device.DeviceCredentialProvider
import com.yahorzabotsin.openvpnclientgate.core.net.device.DeviceProof
import okhttp3.HttpUrl
import okhttp3.Interceptor
import okhttp3.Response

/**
 * Reacts to refusals of the primary server. Installed as an application interceptor.
 *
 * `app_time`: corrects the clock from the `Date` header and repeats the request.
 * `app_device`: see [DeviceCredentialProvider.onRefused]; repeats the request when a token was
 * obtained for it. Every other refusal is final.
 *
 * A request is repeated at most once, whatever the refusals are, and never when its body can be
 * sent only once.
 */
class RefusalInterceptor(
    private val primary: HttpUrl,
    private val clock: ServerClock,
    private val device: DeviceCredentialProvider? = null
) : Interceptor {

    override fun intercept(chain: Interceptor.Chain): Response {
        // Responses do not expose the headers added on the wire, so the signer notes the proof here.
        val sent = SentDeviceProof()
        val request = chain.request().newBuilder().tag(SentDeviceProof::class.java, sent).build()
        val body = request.body
        var canRepeat = body == null || !(body.isOneShot() || body.isDuplex())
        var response = chain.proceed(request)
        while (response.request.url.hasSameOrigin(primary)) {
            val repeat = when (response.refusalCode()) {
                CODE_TIME -> canRepeat && correctClock(response)
                CODE_DEVICE ->
                    device?.onRefused(response.request.url, sent.value, canRepeat) == true
                else -> false
            }
            if (!repeat) break
            canRepeat = false
            response.close()
            response = chain.proceed(request)
        }
        return response
    }

    private fun correctClock(response: Response): Boolean {
        val serverTime = response.headers.getDate("Date") ?: return false
        clock.correct(serverTime.time)
        return true
    }

    private companion object {
        const val CODE_TIME = "app_time"
        const val CODE_DEVICE = "app_device"
    }
}

/** Request tag: the device proof the last hop of a call carried, if any. */
internal class SentDeviceProof {
    @Volatile
    var value: DeviceProof? = null
}
