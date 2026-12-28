package com.yahorzabotsin.openvpnclientgate.core.net

import okhttp3.HttpUrl.Companion.toHttpUrl
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test

class AppRequestSignerTest {

    private val signer = AppRequestSigner.create(TEST_KEY_ID, TEST_KEY)!!

    private fun sign(method: String, path: String): String = signer.sign(
        AppRequestSigner.signedText(method, "https://example.invalid$path".toHttpUrl(), TEST_TIME, TEST_BUILD)
    )

    @Test
    fun `signature matches the published test vectors`() {
        assertEquals(
            "511bsZvkBy_98o5OLZvBnOX_jD5r7Nv4-iEBlMULvfo",
            sign("GET", "/api/v2/servers?countryCode=JP&page=1")
        )
        assertEquals("zOQOgdq5P1eZkIVP7YdCBsEgVVjlRFYsvk1AjTJELlA", sign("post", "/api/v2/servers/42/probe"))
        assertEquals("Jv5QON8ikGhdeQOVcNG0FX1MjMc9Z6XOQkKm23BBNv0", sign("GET", "/api/v2/servers/countries/active"))
    }

    @Test
    fun `signed text keeps the query encoded and has a question mark only with a query`() {
        val encoded = AppRequestSigner.signedText("GET", "https://h.invalid/a%20b?q=%D1%8F%2F".toHttpUrl(), 1L, 2L)
        assertEquals("GET\n/a%20b?q=%D1%8F%2F\n1\n2", encoded.toString(Charsets.UTF_8))
        val plain = AppRequestSigner.signedText("GET", "https://h.invalid/a".toHttpUrl(), 1L, 2L)
        assertEquals("GET\n/a\n1\n2", plain.toString(Charsets.UTF_8))
    }

    @Test
    fun `no signer without a usable key and id`() {
        assertNotNull(AppRequestSigner.create(TEST_KEY_ID, TEST_KEY))
        assertNull(AppRequestSigner.create(TEST_KEY_ID, ""))
        assertNull(AppRequestSigner.create("", TEST_KEY))
        assertNull(AppRequestSigner.create(TEST_KEY_ID, "AAECAw=="))
        assertNull(AppRequestSigner.create(TEST_KEY_ID, "not base64 !"))
    }

    companion object {
        // Public test values only.
        const val TEST_KEY = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="
        const val TEST_KEY_ID = "test-1"
        const val TEST_TIME = 1767225600L
        const val TEST_BUILD = 1234L
    }
}
