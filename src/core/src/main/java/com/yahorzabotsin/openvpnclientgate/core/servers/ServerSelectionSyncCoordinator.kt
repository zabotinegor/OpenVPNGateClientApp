package com.yahorzabotsin.openvpnclientgate.core.servers

import android.content.Context
import com.yahorzabotsin.openvpnclientgate.core.logging.AppLog
import com.yahorzabotsin.openvpnclientgate.core.settings.AppLocaleEpoch
import com.yahorzabotsin.openvpnclientgate.core.settings.ServerSource
import com.yahorzabotsin.openvpnclientgate.core.settings.UserSettingsStore
import kotlinx.coroutines.CancellationException
import retrofit2.HttpException

interface ServerSelectionSyncCoordinator {
    suspend fun sync(
        forceRefresh: Boolean,
        cacheOnly: Boolean,
        clearCacheBeforeRefresh: Boolean = false
    ): List<Server>

    /**
     * Relocalize the selected DEFAULT_V2 country on language change.
     * Syncs the selected country's servers in the new locale and updates the persisted
     * country name to match the new locale without requiring manual reselection.
     */
    suspend fun syncSelectedCountryServersForRelocalization(
        forceRefresh: Boolean = false,
        cacheOnly: Boolean = false
    )
}

private fun Throwable.isLoadRefusal(): Boolean =
    generateSequence(this) { it.cause }.any { it is HttpException && (it.code() == 429 || it.code() == 503) }

class DefaultServerSelectionSyncCoordinator(
    private val appContext: Context,
    private val serverRepository: ServerRepository,
    private val selectedCountrySync: SelectedCountryServerSync,
    private val serversV2SyncCoordinator: ServersV2SyncCoordinator
) : ServerSelectionSyncCoordinator {

    private val tag = com.yahorzabotsin.openvpnclientgate.core.logging.LogTags.APP + ':' + "ServerSelectionSyncCoordinator"

    override suspend fun sync(
        forceRefresh: Boolean,
        cacheOnly: Boolean,
        clearCacheBeforeRefresh: Boolean
    ): List<Server> {
        val settings = UserSettingsStore.load(appContext)
        val source = settings.serverSource
        if (source == ServerSource.DEFAULT_V2) {
            try {
                if (clearCacheBeforeRefresh) {
                    serversV2SyncCoordinator.clearCaches(appContext)
                }
                val listLanguage = listLanguage()
                val countries = serversV2SyncCoordinator.syncCountries(
                    context = appContext,
                    forceRefresh = forceRefresh || clearCacheBeforeRefresh,
                    cacheOnly = cacheOnly
                )
                // AC-4.2/AC-4.3: Refresh the currently selected country's server list so the
                // selected-country store stays aligned after every sync trigger (foreground, periodic,
                // settings-triggered) without requiring the user to reopen the country screen.
                runCatching {
                    serversV2SyncCoordinator.syncSelectedCountryServers(
                        context = appContext,
                        forceRefresh = forceRefresh || clearCacheBeforeRefresh,
                        cacheOnly = cacheOnly,
                        // One refresh asks for the countries once; after a change of language the list is of no use.
                        fetchedCountries = countries.takeIf { listLanguage() == listLanguage }
                    )
                }.onFailure { e ->
                    if (e is CancellationException) throw e
                    AppLog.w(tag, "DEFAULT_V2 selected country sync failed after country list refresh", e)
                }
                // The server answered, or its lists are stored. A cache-only sync did not ask it.
                if (!cacheOnly) UserSettingsStore.showStandInSource(appContext, false)
                return emptyList()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                // A server that asks to wait is no reason to leave it: readable stored lists stay,
                // and without them VPN Gate only stands in until the server answers again.
                val askedToWait = e.isLoadRefusal()
                if (askedToWait && serversV2SyncCoordinator.hasStoredList(appContext)) {
                    AppLog.w(tag, "DEFAULT_V2 sync refused for now; keeping the stored lists", e)
                    UserSettingsStore.showStandInSource(appContext, false)
                    return emptyList()
                }
                AppLog.w(tag, "DEFAULT_V2 sync failed; falling back directly to VPN Gate", e)

                if (clearCacheBeforeRefresh) {
                    runCatching { serverRepository.clearServerCache(appContext) }
                        .onFailure { clearError ->
                            if (clearError is CancellationException) throw clearError
                            AppLog.w(tag, "Failed to clear legacy cache before DEFAULT_V2 fallback", clearError)
                        }
                }

                val fallbackSettings = settings.copy(serverSource = ServerSource.VPNGATE)
                val fallbackResult = serverRepository.getServersWithOutcome(
                    context = appContext,
                    forceRefresh = forceRefresh || clearCacheBeforeRefresh,
                    cacheOnly = cacheOnly,
                    settingsOverride = fallbackSettings
                )
                val servers = fallbackResult.servers

                // Only a success or a choice by hand ends a stand-in, not a later failure.
                if (askedToWait && servers.isNotEmpty()) {
                    UserSettingsStore.showStandInSource(appContext, true)
                }

                val persistedSource = UserSettingsStore.load(appContext).serverSource
                if (!askedToWait && persistedSource == ServerSource.DEFAULT_V2 &&
                    fallbackResult.usedIndex == 0
                ) {
                    // Persist VPNGATE only when this fallback invocation successfully fetched the
                    // VPN Gate CSV, not when it returned stale cache or failed outright.
                    UserSettingsStore.saveServerSource(appContext, ServerSource.VPNGATE)
                    AppLog.w(tag, "DEFAULT_V2 primary failed; switched persisted source to VPN Gate fallback.")
                }

                runCatching { selectedCountrySync.syncAfterRefresh(servers) }
                    .onFailure { syncError ->
                        if (syncError is CancellationException) {
                            throw syncError
                        }
                        AppLog.w(tag, "Selected country sync failed after DEFAULT_V2 fallback refresh", syncError)
                    }

                return servers
            }
        }

        if (clearCacheBeforeRefresh) {
            runCatching { serverRepository.clearServerCache(appContext) }
                .onFailure { e ->
                    if (e is CancellationException) throw e
                    AppLog.w(tag, "Failed to clear server cache before sync", e)
                }
        }

        val servers = serverRepository.getServers(
            context = appContext,
            forceRefresh = forceRefresh,
            cacheOnly = cacheOnly
        )

        runCatching { selectedCountrySync.syncAfterRefresh(servers) }
            .onFailure { syncError ->
                if (syncError is CancellationException) {
                    throw syncError
                }
                AppLog.w(tag, "Selected country sync failed after server refresh", syncError)
            }

        return servers
    }

    // The ticket also tells of a language that moved away and back during a request.
    private fun listLanguage(): Pair<Long, String> =
        AppLocaleEpoch.current() to UserSettingsStore.resolvePreferredLocale(appContext)

    override suspend fun syncSelectedCountryServersForRelocalization(
        forceRefresh: Boolean,
        cacheOnly: Boolean
    ) {
        AppLog.d(tag, "syncSelectedCountryServersForRelocalization(forceRefresh=$forceRefresh, cacheOnly=$cacheOnly)")
        try {
            serversV2SyncCoordinator.syncSelectedCountryServers(
                context = appContext,
                forceRefresh = forceRefresh,
                cacheOnly = cacheOnly
            )
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            AppLog.w(tag, "Selected country relocalization failed on language change", e)
            throw e
        }
    }
}