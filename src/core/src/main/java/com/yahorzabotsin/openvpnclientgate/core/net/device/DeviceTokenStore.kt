package com.yahorzabotsin.openvpnclientgate.core.net.device

import android.content.Context

data class DeviceToken(
    val token: String,
    val keyAlias: String,
    val issuedAtMs: Long,
    val expiresAtMs: Long
)

interface DeviceTokenStore {
    fun load(): DeviceToken?
    fun save(token: DeviceToken)
    fun clear()

    /** Device time before which no new exchange is started. */
    var retryNotBeforeMs: Long
}

class PreferencesDeviceTokenStore(context: Context) : DeviceTokenStore {
    private val preferences by lazy {
        context.getSharedPreferences("app_device_token", Context.MODE_PRIVATE)
    }

    override fun load(): DeviceToken? {
        val token = preferences.getString(KEY_TOKEN, null) ?: return null
        val alias = preferences.getString(KEY_ALIAS, null) ?: return null
        return DeviceToken(
            token = token,
            keyAlias = alias,
            issuedAtMs = preferences.getLong(KEY_ISSUED, 0L),
            expiresAtMs = preferences.getLong(KEY_EXPIRES, 0L)
        )
    }

    override fun save(token: DeviceToken) {
        preferences.edit()
            .putString(KEY_TOKEN, token.token)
            .putString(KEY_ALIAS, token.keyAlias)
            .putLong(KEY_ISSUED, token.issuedAtMs)
            .putLong(KEY_EXPIRES, token.expiresAtMs)
            .apply()
    }

    override fun clear() {
        preferences.edit()
            .remove(KEY_TOKEN)
            .remove(KEY_ALIAS)
            .remove(KEY_ISSUED)
            .remove(KEY_EXPIRES)
            .apply()
    }

    override var retryNotBeforeMs: Long
        get() = preferences.getLong(KEY_RETRY, 0L)
        set(value) = preferences.edit().putLong(KEY_RETRY, value).apply()

    private companion object {
        const val KEY_TOKEN = "token"
        const val KEY_ALIAS = "key_alias"
        const val KEY_ISSUED = "issued_at"
        const val KEY_EXPIRES = "expires_at"
        const val KEY_RETRY = "retry_not_before"
    }
}
