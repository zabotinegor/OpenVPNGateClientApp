package com.yahorzabotsin.openvpnclientgate.core.net

import okhttp3.HttpUrl
import okio.ByteString.Companion.decodeBase64
import okio.ByteString.Companion.toByteString
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/**
 * Signs requests to the primary API server.
 *
 * The signed text is four lines joined with LF: method, path and query exactly as sent on the
 * wire, unix time in seconds, and the app build number. A request body is not covered.
 */
class AppRequestSigner private constructor(
    val keyId: String,
    private val key: ByteArray
) {
    /** HMAC-SHA256 of [text], base64url without padding. */
    fun sign(text: ByteArray): String {
        val mac = Mac.getInstance(ALGORITHM)
        mac.init(SecretKeySpec(key, ALGORITHM))
        return base64Url(mac.doFinal(text))
    }

    companion object {
        private const val ALGORITHM = "HmacSHA256"
        private const val MIN_KEY_BYTES = 32

        /** Returns null, which means "do not sign", when the key or its id is absent or unusable. */
        fun create(keyId: String, keyBase64: String): AppRequestSigner? {
            val key = keyBase64.trim().decodeBase64()?.toByteArray() ?: return null
            if (keyId.isBlank() || key.size < MIN_KEY_BYTES) return null
            return AppRequestSigner(keyId.trim(), key)
        }

        fun signedText(method: String, url: HttpUrl, time: Long, build: Long): ByteArray {
            val query = url.encodedQuery?.let { "?$it" }.orEmpty()
            return "${method.uppercase(java.util.Locale.ROOT)}\n${url.encodedPath}$query\n$time\n$build"
                .toByteArray(Charsets.UTF_8)
        }

        fun base64Url(bytes: ByteArray): String = bytes.toByteString().base64Url().trimEnd('=')
    }
}
