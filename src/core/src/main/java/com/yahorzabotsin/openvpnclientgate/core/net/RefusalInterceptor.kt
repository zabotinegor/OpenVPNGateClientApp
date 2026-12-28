package com.yahorzabotsin.openvpnclientgate.core.net

import com.yahorzabotsin.openvpnclientgate.core.net.device.DeviceCredentialProvider
import okhttp3.HttpUrl
import okhttp3.Interceptor
import okhttp3.Response

/**
 * Reacts to refusals of the primary server. Installed as an application interceptor.
 *
 * `app_time`: corrects the clock from the `Date` header and repeats the request once.
 * `app_device`: drops the device token. Every other refusal is final.
 */
class RefusalInterceptor(
    private val primary: HttpUrl,
    private val clock: ServerClock,
    private val device: DeviceCredentialProvider? = null
) : Interceptor {

    override fun intercept(chain: Interceptor.Chain): Response {
        // Responses do not expose the headers added on the wire, so the signer notes the token here.
        val sent = SentDeviceToken()
        val request = chain.request().newBuilder().tag(SentDeviceToken::class.java, sent).build()
        val response = chain.proceed(request)
        if (!response.request.url.hasSameOrigin(primary)) return response
        return when (response.refusalCode()) {
            CODE_TIME -> {
                val serverTime = response.headers.getDate("Date") ?: return response
                clock.correct(serverTime.time)
                response.close()
                chain.proceed(request)
            }
            CODE_DEVICE -> {
                sent.value?.let { device?.onRefused(it) }
                response
            }
            else -> response
        }
    }

    private companion object {
        const val CODE_TIME = "app_time"
        const val CODE_DEVICE = "app_device"
    }
}

/** Request tag: the device token the last hop of a call carried, if any. */
internal class SentDeviceToken {
    @Volatile
    var value: String? = null
}
