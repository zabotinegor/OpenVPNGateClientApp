package com.yahorzabotsin.openvpnclientgate.core.settings

import android.content.Context
import android.content.SharedPreferences
import androidx.appcompat.app.AppCompatDelegate
import androidx.core.os.LocaleListCompat
import com.yahorzabotsin.openvpnclientgate.core.ApiConstants
import com.yahorzabotsin.openvpnclientgate.core.dns.DnsOption
import android.net.Uri
import java.util.Locale

data class UserSettings(
    val language: LanguageOption = LanguageOption.SYSTEM,
    val theme: ThemeOption = ThemeOption.SYSTEM,
    val serverSource: ServerSource = ServerSource.DEFAULT_V2,
    val cacheTtlMs: Long = UserSettingsStore.DEFAULT_CACHE_TTL_MS,
    val autoSwitchWithinCountry: Boolean = true,
    val statusStallTimeoutSeconds: Int = UserSettingsStore.DEFAULT_STATUS_STALL_TIMEOUT_SECONDS,
    val dnsOption: DnsOption = DnsOption.SERVER
)

enum class LanguageOption { SYSTEM, ENGLISH, RUSSIAN, POLISH }
enum class ThemeOption { SYSTEM, LIGHT, DARK }
enum class ServerSource { VPNGATE, DEFAULT_V2 }

object UserSettingsStore {
    private const val PREFS_NAME = "user_settings"
    private const val KEY_LANGUAGE = "language"
    private const val KEY_THEME = "theme"
    private const val KEY_SERVER_SOURCE = "server_source"
    private const val KEY_CACHE_TTL_MS = "cache_ttl_ms"
    private const val KEY_AUTO_SWITCH_WITHIN_COUNTRY = "auto_switch_within_country"
    private const val KEY_STATUS_STALL_TIMEOUT_SECONDS = "status_stall_timeout_seconds"
    private const val KEY_DNS_OPTION = "dns_option"
    private const val KEY_AUTO_SWITCH_TIMEOUT_SECONDS_LEGACY = "auto_switch_timeout_seconds"

    // Orphaned by the US-14 removal of the custom-server-URL feature: no code reads or writes
    // this key anymore, but a value entered before the removal survives indefinitely in this
    // SharedPreferences file with no UI left to view or clear it. load() below removes it
    // opportunistically (one-shot, idempotent - a no-op once the key is gone) so it does not
    // linger as retained user-supplied data after the feature that justified it was deleted.
    private const val KEY_CUSTOM_SERVER_URL_ORPHANED = "custom_server_url"
    private const val MIN_CACHE_TTL_MS = 60_000L
    const val DEFAULT_CACHE_TTL_MS = 20 * 60 * 1000L
    const val DEFAULT_STATUS_STALL_TIMEOUT_SECONDS = 5
    private const val MIN_STATUS_STALL_TIMEOUT_SECONDS = 1

    private fun prefs(ctx: Context): SharedPreferences =
        ctx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    // Kept apart from the chosen source, which it never replaces.
    private const val KEY_STAND_IN_SHOWN = "stand_in_source_shown"

    /** VPN Gate lists stand in, for now, for a primary server that asked to wait. */
    fun showStandInSource(ctx: Context, shown: Boolean) {
        val p = prefs(ctx)
        if (p.getBoolean(KEY_STAND_IN_SHOWN, false) != shown) {
            p.edit().putBoolean(KEY_STAND_IN_SHOWN, shown).apply()
        }
    }

    /** The source whose lists the screens show; [UserSettings.serverSource] stays the chosen one. */
    fun shownSource(ctx: Context): ServerSource {
        val chosen = load(ctx).serverSource
        return if (chosen == ServerSource.DEFAULT_V2 &&
            prefs(ctx).getBoolean(KEY_STAND_IN_SHOWN, false)
        ) ServerSource.VPNGATE else chosen
    }

    fun load(ctx: Context): UserSettings {
        val p = prefs(ctx)
        val language = LanguageOption.values()
            .firstOrNull { it.name == p.getString(KEY_LANGUAGE, null) } ?: LanguageOption.SYSTEM
        val theme = ThemeOption.values()
            .firstOrNull { it.name == p.getString(KEY_THEME, null) } ?: ThemeOption.SYSTEM
        val serverSourceRaw = p.getString(KEY_SERVER_SOURCE, null)
        val serverSource = when (serverSourceRaw) {
            null -> ServerSource.DEFAULT_V2   // new install default
            // Migration: stale persisted values from removed sources (legacy "DEFAULT" CSV string,
            // and the since-deleted LEGACY/CUSTOM enum names) are silently rewritten to DEFAULT_V2.
            "DEFAULT", "LEGACY", "CUSTOM" -> ServerSource.DEFAULT_V2
            else -> ServerSource.values().firstOrNull { it.name == serverSourceRaw } ?: ServerSource.DEFAULT_V2
        }
        val cacheTtl = p.getLong(KEY_CACHE_TTL_MS, DEFAULT_CACHE_TTL_MS).coerceAtLeast(MIN_CACHE_TTL_MS)
        val autoSwitch = p.getBoolean(KEY_AUTO_SWITCH_WITHIN_COUNTRY, true)
        val storedTimeout = if (p.contains(KEY_STATUS_STALL_TIMEOUT_SECONDS)) {
            p.getInt(KEY_STATUS_STALL_TIMEOUT_SECONDS, DEFAULT_STATUS_STALL_TIMEOUT_SECONDS)
        } else {
            p.getInt(KEY_AUTO_SWITCH_TIMEOUT_SECONDS_LEGACY, DEFAULT_STATUS_STALL_TIMEOUT_SECONDS)
        }
        val statusStallTimeoutSeconds = storedTimeout.coerceAtLeast(MIN_STATUS_STALL_TIMEOUT_SECONDS)
        val dnsOption = DnsOption.fromString(p.getString(KEY_DNS_OPTION, null))
        if (p.contains(KEY_CUSTOM_SERVER_URL_ORPHANED)) {
            p.edit().remove(KEY_CUSTOM_SERVER_URL_ORPHANED).apply()
        }
        return UserSettings(language, theme, serverSource, cacheTtl, autoSwitch, statusStallTimeoutSeconds, dnsOption)
    }

    fun save(ctx: Context, settings: UserSettings) {
        // Both epochs are advanced BEFORE the values are published so no source- or
        // language-dependent background job can observe a new value paired with an old epoch.
        // See [ServerSourceEpoch] and [AppLocaleEpoch].
        //
        // Bump and publish run under the selection monitor for the same reason as
        // [saveServerSource]: the epoch guard of a deferred, source-specific write is evaluated
        // under that monitor, so a source transition that is not serialized against it can slip
        // between that guard and the commit it protects. See [SelectionWriteLock].
        synchronized(SelectionWriteLock.monitor) {
            ServerSourceEpoch.bump()
            AppLocaleEpoch.bump()
            prefs(ctx).edit()
                .putString(KEY_LANGUAGE, settings.language.name)
                .putString(KEY_THEME, settings.theme.name)
                .putString(KEY_SERVER_SOURCE, settings.serverSource.name)
                .remove(KEY_STAND_IN_SHOWN)
                .putLong(KEY_CACHE_TTL_MS, settings.cacheTtlMs.coerceAtLeast(MIN_CACHE_TTL_MS))
                .putBoolean(KEY_AUTO_SWITCH_WITHIN_COUNTRY, settings.autoSwitchWithinCountry)
                .putInt(KEY_STATUS_STALL_TIMEOUT_SECONDS, settings.statusStallTimeoutSeconds.coerceAtLeast(MIN_STATUS_STALL_TIMEOUT_SECONDS))
                .putString(KEY_DNS_OPTION, settings.dnsOption.name)
                .apply()
        }
    }

    fun saveLanguage(ctx: Context, language: LanguageOption) {
        // Advanced BEFORE the value is published, and unconditionally -- including a write that
        // stores the same language again. The epoch is what lets an in-flight, language-specific
        // background job (the silent V2 backfill) stand down even when the language moved away
        // and back while one of its page requests was in flight: that request resolved the
        // locale on its own and may have been served in the intermediate language, which a plain
        // equality check against the launch locale cannot see. See [AppLocaleEpoch].
        //
        // The bump and the publish are one critical section under the SELECTION monitor, for the
        // same reason [saveServerSource] takes it. The backfill's freshness predicate compares this
        // epoch, and it is evaluated inside that monitor immediately before the candidate pool is
        // committed. With the two monitors independent, a language change could land after the
        // predicate passed and before the pool was written, leaving a pool built in the old
        // language persisted against the new one; nothing necessarily repairs it, since the
        // relocalization job can be cancelled during recreation or fail to load its data. Sharing
        // the monitor forces the language change to happen either wholly before the predicate
        // (which then sees the advanced epoch and stands down) or wholly after the commit.
        // See [SelectionWriteLock].
        synchronized(SelectionWriteLock.monitor) {
            AppLocaleEpoch.bump()
            prefs(ctx).edit().putString(KEY_LANGUAGE, language.name).apply()
        }
    }

    fun saveTheme(ctx: Context, theme: ThemeOption) =
        prefs(ctx).edit().putString(KEY_THEME, theme.name).apply()

    fun saveServerSource(ctx: Context, source: ServerSource) {
        // Advanced BEFORE the value is published, and unconditionally -- including a write that
        // stores the same source again. The epoch is what lets an in-flight, source-specific
        // background job (the silent V2 backfill) stand down even when the source-change sync
        // that would normally supersede it is cancelled or returns before writing, and even when
        // the source moved away and back while that job was parked. See [ServerSourceEpoch].
        //
        // The bump and the publish are one critical section under the SELECTION monitor, not just
        // an ordered pair. The backfill's freshness predicate -- which compares this epoch -- is
        // evaluated inside that monitor immediately before it commits its candidate pool. With the
        // two monitors independent, a source change could land after the predicate passed and
        // before the pool was written, leaving a V2 pool persisted against a VPN Gate source; the
        // source-change sync does not necessarily repair it, since it returns early when the
        // country is missing from the new source or its configs fail to load. Sharing the monitor
        // forces the transition to happen either wholly before the predicate (which then sees the
        // advanced epoch and stands down) or wholly after the commit. See [SelectionWriteLock].
        synchronized(SelectionWriteLock.monitor) {
            ServerSourceEpoch.bump()
            prefs(ctx).edit()
                .putString(KEY_SERVER_SOURCE, source.name)
                .remove(KEY_STAND_IN_SHOWN)
                .apply()
        }
    }

    fun saveCacheTtlMs(ctx: Context, ttlMs: Long) =
        prefs(ctx).edit().putLong(KEY_CACHE_TTL_MS, ttlMs.coerceAtLeast(MIN_CACHE_TTL_MS)).apply()

    fun saveAutoSwitchWithinCountry(ctx: Context, enabled: Boolean) =
        prefs(ctx).edit().putBoolean(KEY_AUTO_SWITCH_WITHIN_COUNTRY, enabled).apply()

    fun saveStatusStallTimeoutSeconds(ctx: Context, seconds: Int) =
        prefs(ctx).edit()
            .putInt(KEY_STATUS_STALL_TIMEOUT_SECONDS, seconds.coerceAtLeast(MIN_STATUS_STALL_TIMEOUT_SECONDS))
            .apply()

    fun saveDnsOption(ctx: Context, option: DnsOption) =
        prefs(ctx).edit().putString(KEY_DNS_OPTION, option.name).apply()

    fun applyThemeAndLocale(ctx: Context) {
        val settings = load(ctx)
        AppCompatDelegate.setDefaultNightMode(
            when (settings.theme) {
                ThemeOption.SYSTEM -> AppCompatDelegate.MODE_NIGHT_FOLLOW_SYSTEM
                ThemeOption.LIGHT -> AppCompatDelegate.MODE_NIGHT_NO
                ThemeOption.DARK -> AppCompatDelegate.MODE_NIGHT_YES
            }
        )

        val locales = when (settings.language) {
            LanguageOption.SYSTEM -> LocaleListCompat.getEmptyLocaleList()
            LanguageOption.ENGLISH -> LocaleListCompat.create(Locale("en"))
            LanguageOption.RUSSIAN -> LocaleListCompat.create(Locale("ru"))
            LanguageOption.POLISH -> LocaleListCompat.create(Locale("pl"))
        }
        AppCompatDelegate.setApplicationLocales(locales)
    }
    /**
     * Resolves the preferred locale based on the user's language setting.
     * SYSTEM maps to the runtime locale, with fallback to 'en' if blank or unsupported.
     */
    fun resolvePreferredLocale(ctx: Context): String {
        val settings = load(ctx)
        return resolvePreferredLocale(settings.language, Locale.getDefault())
    }

    /**
     * Checks if the given locale is supported.
     */
    private fun isSupportedLocale(locale: String): Boolean {
        return locale in listOf("en", "ru", "pl")
    }

    fun resolvePreferredLocale(
        language: LanguageOption,
        systemLocale: Locale = Locale.getDefault()
    ): String = when (language) {
        LanguageOption.SYSTEM -> {
            val normalized = systemLocale.language.lowercase(Locale.ROOT)
            if (normalized.isBlank() || !isSupportedLocale(normalized)) "en" else normalized
        }
        LanguageOption.ENGLISH -> "en"
        LanguageOption.RUSSIAN -> "ru"
        LanguageOption.POLISH -> "pl"
    }

    fun resolveServerUrls(settings: UserSettings): List<String> {
        val rawUrls = when (settings.serverSource) {
            ServerSource.VPNGATE -> listOf(ApiConstants.FALLBACK_SERVERS_URL)
            ServerSource.DEFAULT_V2 -> emptyList()
        }
        return rawUrls.map { it.trim() }
            .filter { it.isNotBlank() }
            .filter { isUsableServerUrl(it) }
    }

    fun isUsableServerUrl(url: String): Boolean {
        val uri = runCatching { Uri.parse(url) }.getOrNull() ?: return false
        val scheme = uri.scheme?.lowercase() ?: return false
        val host = uri.host?.lowercase() ?: return false
        if (scheme != "https") return false
        if (host == "placeholder") return false
        return true
    }

}
