package com.yahorzabotsin.openvpnclientgate.core.di

import com.yahorzabotsin.openvpnclientgate.core.about.AboutInfoProvider
import com.yahorzabotsin.openvpnclientgate.core.about.AboutLinksProvider
import com.yahorzabotsin.openvpnclientgate.core.about.DefaultAboutInfoProvider
import com.yahorzabotsin.openvpnclientgate.core.about.DefaultAboutLinksProvider
import com.yahorzabotsin.openvpnclientgate.core.about.ElapsedRealtimeProvider
import com.yahorzabotsin.openvpnclientgate.core.about.LogExportInteractor
import com.yahorzabotsin.openvpnclientgate.core.about.LogExportUseCase
import com.yahorzabotsin.openvpnclientgate.core.about.SystemElapsedRealtimeProvider
import com.yahorzabotsin.openvpnclientgate.core.about.SystemYearProvider
import com.yahorzabotsin.openvpnclientgate.core.about.YearProvider
import com.yahorzabotsin.openvpnclientgate.core.filter.AppFilterRepository
import com.yahorzabotsin.openvpnclientgate.core.filter.DefaultAppFilterRepository
import com.yahorzabotsin.openvpnclientgate.core.servers.CountryServersInteractor
import com.yahorzabotsin.openvpnclientgate.core.servers.DefaultCountryServersInteractor
import com.yahorzabotsin.openvpnclientgate.core.servers.DefaultFavoritesCountryStore
import com.yahorzabotsin.openvpnclientgate.core.servers.FavoritesCountryStore
import com.yahorzabotsin.openvpnclientgate.core.servers.DefaultFavoritesServerStore
import com.yahorzabotsin.openvpnclientgate.core.servers.FavoritesServerStore
import com.yahorzabotsin.openvpnclientgate.core.servers.DefaultServerListInteractor
import com.yahorzabotsin.openvpnclientgate.core.servers.DefaultServerSelectionSyncCoordinator
import com.yahorzabotsin.openvpnclientgate.core.servers.DefaultServersV2SyncCoordinator
import com.yahorzabotsin.openvpnclientgate.core.servers.ServerListInteractor
import com.yahorzabotsin.openvpnclientgate.core.servers.ServerRepository
import com.yahorzabotsin.openvpnclientgate.core.servers.ServerSelectionSyncCoordinator
import com.yahorzabotsin.openvpnclientgate.core.servers.SelectedCountryServerSync
import com.yahorzabotsin.openvpnclientgate.core.servers.ServersV2Api
import com.yahorzabotsin.openvpnclientgate.core.servers.ServersV2Repository
import com.yahorzabotsin.openvpnclientgate.core.servers.ServersV2SyncCoordinator
import com.yahorzabotsin.openvpnclientgate.core.servers.VpnServersApi
import com.yahorzabotsin.openvpnclientgate.core.servers.probe.HardProbeApiClient
import com.yahorzabotsin.openvpnclientgate.core.servers.sse.SseServerEventsClient
import com.yahorzabotsin.openvpnclientgate.core.servers.probe.ProbeApi
import com.yahorzabotsin.openvpnclientgate.core.servers.probe.ProbeRequestQueue
import com.yahorzabotsin.openvpnclientgate.core.servers.probe.WorkManagerProbeRequestQueue
import com.yahorzabotsin.openvpnclientgate.core.servers.refresh.DefaultServerRefreshScheduler
import com.yahorzabotsin.openvpnclientgate.core.servers.refresh.PeriodicWorkEnqueuer
import com.yahorzabotsin.openvpnclientgate.core.servers.refresh.ServerCacheTtlProvider
import com.yahorzabotsin.openvpnclientgate.core.servers.refresh.ServerRefreshScheduler
import com.yahorzabotsin.openvpnclientgate.core.servers.refresh.SettingsServerCacheTtlProvider
import com.yahorzabotsin.openvpnclientgate.core.servers.refresh.WorkManagerPeriodicWorkEnqueuer
import com.yahorzabotsin.openvpnclientgate.core.settings.DefaultSettingsRepository
import com.yahorzabotsin.openvpnclientgate.core.settings.SettingsRepository
import com.yahorzabotsin.openvpnclientgate.core.dns.DnsSettingsRepository
import com.yahorzabotsin.openvpnclientgate.core.dns.DefaultDnsSettingsRepository
import com.yahorzabotsin.openvpnclientgate.core.ui.about.AboutViewModel
import com.yahorzabotsin.openvpnclientgate.core.ui.common.components.ConnectionControlsUseCase
import com.yahorzabotsin.openvpnclientgate.core.ui.common.components.ConnectionControlsRuntime
import com.yahorzabotsin.openvpnclientgate.core.ui.common.components.ConnectionControlsSelectionStore
import com.yahorzabotsin.openvpnclientgate.core.ui.common.components.DefaultConnectionControlsRuntime
import com.yahorzabotsin.openvpnclientgate.core.ui.common.components.DefaultConnectionControlsSelectionStore
import com.yahorzabotsin.openvpnclientgate.core.ui.dns.DnsLogger
import com.yahorzabotsin.openvpnclientgate.core.ui.dns.DefaultDnsLogger
import com.yahorzabotsin.openvpnclientgate.core.ui.dns.DnsViewModel
import com.yahorzabotsin.openvpnclientgate.core.ui.filter.DefaultFilterLogger
import com.yahorzabotsin.openvpnclientgate.core.ui.filter.FilterLogger
import com.yahorzabotsin.openvpnclientgate.core.ui.filter.FilterViewModel
import com.yahorzabotsin.openvpnclientgate.core.ui.serverlist.DefaultServerListLogger
import com.yahorzabotsin.openvpnclientgate.core.ui.serverlist.CountryServersLogger
import com.yahorzabotsin.openvpnclientgate.core.ui.serverlist.CountryServersViewModel
import com.yahorzabotsin.openvpnclientgate.core.ui.serverlist.DefaultCountryServersLogger
import com.yahorzabotsin.openvpnclientgate.core.ui.serverlist.ServerListLogger
import com.yahorzabotsin.openvpnclientgate.core.ui.serverlist.ServerListViewModel
import com.yahorzabotsin.openvpnclientgate.core.ui.settings.DefaultSettingsLogger
import com.yahorzabotsin.openvpnclientgate.core.ui.settings.SettingsLogger
import com.yahorzabotsin.openvpnclientgate.core.ui.settings.SettingsViewModel
import com.yahorzabotsin.openvpnclientgate.core.ApiConstants
import com.yahorzabotsin.openvpnclientgate.core.ui.splash.DefaultSplashServerPreloadInteractor
import com.yahorzabotsin.openvpnclientgate.core.ui.splash.SplashServerPreloadInteractor
import com.yahorzabotsin.openvpnclientgate.core.ui.main.DefaultMainLogger
import com.yahorzabotsin.openvpnclientgate.core.ui.main.DefaultMainConnectionInteractor
import com.yahorzabotsin.openvpnclientgate.core.ui.main.MainConnectionInteractor
import com.yahorzabotsin.openvpnclientgate.core.ui.main.DefaultMainSelectionInteractor
import com.yahorzabotsin.openvpnclientgate.core.ui.main.DefaultVersionReleaseInteractor
import com.yahorzabotsin.openvpnclientgate.core.ui.main.MainLogger
import com.yahorzabotsin.openvpnclientgate.core.ui.main.MainSelectionInteractor
import com.yahorzabotsin.openvpnclientgate.core.ui.main.MainViewModel
import com.yahorzabotsin.openvpnclientgate.core.ui.main.DefaultUpdateCheckInteractor
import com.yahorzabotsin.openvpnclientgate.core.ui.main.UpdateCheckInteractor
import com.yahorzabotsin.openvpnclientgate.core.ui.main.VersionReleaseInteractor
import com.yahorzabotsin.openvpnclientgate.core.updates.AppUpdateInstaller
import com.yahorzabotsin.openvpnclientgate.core.updates.DefaultAppUpdateInstaller
import com.yahorzabotsin.openvpnclientgate.core.updates.DefaultUpdateCheckRepository
import com.yahorzabotsin.openvpnclientgate.core.updates.UpdateCheckApi
import com.yahorzabotsin.openvpnclientgate.core.updates.UpdateCheckRepository
import com.yahorzabotsin.openvpnclientgate.core.versions.DefaultVersionReleaseRepository
import com.yahorzabotsin.openvpnclientgate.core.versions.VersionReleaseRepository
import com.yahorzabotsin.openvpnclientgate.core.versions.VersionsApi
import com.yahorzabotsin.openvpnclientgate.vpn.DefaultVpnConnectionStateProvider
import com.yahorzabotsin.openvpnclientgate.vpn.ConnectivityUnderlyingNetworkMonitor
import com.yahorzabotsin.openvpnclientgate.vpn.UnderlyingNetworkMonitor
import com.yahorzabotsin.openvpnclientgate.vpn.VpnConnectionStateProvider
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.Cache
import okhttp3.OkHttpClient
import java.io.File
import android.content.Context
import androidx.core.content.pm.PackageInfoCompat
import com.yahorzabotsin.openvpnclientgate.core.BuildConfig
import com.yahorzabotsin.openvpnclientgate.core.PrimaryDomainRoutes
import com.yahorzabotsin.openvpnclientgate.core.net.AppRequestSigner
import com.yahorzabotsin.openvpnclientgate.core.net.PreferencesServerWaitStore
import com.yahorzabotsin.openvpnclientgate.core.net.ServerClock
import com.yahorzabotsin.openvpnclientgate.core.net.ServerWait
import com.yahorzabotsin.openvpnclientgate.core.net.addServerWait
import com.yahorzabotsin.openvpnclientgate.core.net.addAppRequestSigning
import com.yahorzabotsin.openvpnclientgate.core.net.device.AndroidKeystoreDeviceKeys
import com.yahorzabotsin.openvpnclientgate.core.net.device.DeviceAttestation
import com.yahorzabotsin.openvpnclientgate.core.net.device.PreferencesDeviceTokenStore
import androidx.work.WorkManager
import org.koin.android.ext.koin.androidContext
import org.koin.androidx.viewmodel.dsl.viewModel
import org.koin.dsl.module
import org.koin.core.qualifier.named
import retrofit2.Retrofit
import retrofit2.converter.gson.GsonConverterFactory
import retrofit2.converter.scalars.ScalarsConverterFactory
import java.util.concurrent.TimeUnit

/** Holds the list answers with their validators, to ask for them with `If-None-Match`. */
private const val LIST_HTTP_CACHE_DIR = "v2_http"
private const val LIST_HTTP_CACHE_BYTES = 20L * 1024 * 1024

internal fun OkHttpClient.withListCache(cacheDir: File): OkHttpClient = newBuilder()
    .cache(Cache(File(cacheDir, LIST_HTTP_CACHE_DIR), LIST_HTTP_CACHE_BYTES))
    .build()

/** After request signing, so that a repeat after a refusal also respects the waits. */
private fun OkHttpClient.Builder.addConfiguredServerWait(wait: ServerWait?): OkHttpClient.Builder =
    if (wait == null) this else addServerWait(wait)

/** Without a signing key in the build the client is left as it is. */
private fun OkHttpClient.Builder.addConfiguredRequestSigning(
    context: Context,
    client: () -> OkHttpClient
): OkHttpClient.Builder {
    val signer = AppRequestSigner.create(BuildConfig.APP_SIGNING_KEY_ID, BuildConfig.APP_SIGNING_KEY)
        ?: return this
    val base = ApiConstants.PRIMARY_SERVERS_URL
    val primary = base.toHttpUrlOrNull() ?: return this
    val challengeUrl = PrimaryDomainRoutes.deviceChallengeUrl(base)?.toHttpUrlOrNull() ?: return this
    val attestUrl = PrimaryDomainRoutes.deviceAttestUrl(base)?.toHttpUrlOrNull() ?: return this
    val clock = ServerClock()
    val device = DeviceAttestation(
        challengeUrl = challengeUrl,
        attestUrl = attestUrl,
        client = client,
        keys = AndroidKeystoreDeviceKeys(),
        store = PreferencesDeviceTokenStore(context),
        clock = clock
    )
    val appBuild by lazy {
        runCatching {
            PackageInfoCompat.getLongVersionCode(
                context.packageManager.getPackageInfo(context.packageName, 0)
            )
        }.getOrDefault(0L)
    }
    return addAppRequestSigning(primary, signer, clock, { appBuild }, device)
}

val coreModule = module {
    // Absent without a usable server address: then there is no server of our own to wait for.
    ApiConstants.PRIMARY_SERVERS_URL.toHttpUrlOrNull()?.let { primary ->
        single { ServerWait(primary, PreferencesServerWaitStore(androidContext())) }
    }

    single {
        val context = androidContext()
        OkHttpClient.Builder()
            .readTimeout(30, TimeUnit.SECONDS)
            .connectTimeout(30, TimeUnit.SECONDS)
            .addConfiguredRequestSigning(context) { get<OkHttpClient>() }
            .addConfiguredServerWait(getOrNull<ServerWait>())
            .build()
    }

    single {
        Retrofit.Builder()
            .baseUrl("https://openvpnclientgate.local/")
            .client(get())
            .addConverterFactory(ScalarsConverterFactory.create())
            .build()
    }

    single<VpnServersApi> {
        get<Retrofit>().create(VpnServersApi::class.java)
    }

    single(named("v2")) {
        Retrofit.Builder()
            .baseUrl(ApiConstants.primaryRetrofitBaseUrl())
            .client(
                get<OkHttpClient>().withListCache(androidContext().cacheDir)
            )
            .addConverterFactory(GsonConverterFactory.create())
            .build()
    }

    single<ServersV2Api> {
        get<Retrofit>(named("v2")).create(ServersV2Api::class.java)
    }

    single<ProbeApi> {
        get<Retrofit>(named("v2")).create(ProbeApi::class.java)
    }

    single<ProbeRequestQueue> { WorkManagerProbeRequestQueue(get<WorkManager>()) }
    // Classifies engine LEVEL_NONETWORK for ServerAutoSwitcher; started/stopped by OpenVpnService.
    single<UnderlyingNetworkMonitor> {
        ConnectivityUnderlyingNetworkMonitor(androidContext())
    }
    // HardProbeApiClient is available for injection by future callers that need direct probe results
    // (e.g. immediate one-shot probes without WorkManager durability). Not used at runtime today.
    single { HardProbeApiClient(get()) }

    single { ServersV2Repository(get()) }
    single<ServersV2SyncCoordinator> { DefaultServersV2SyncCoordinator(get()) }
    single<VersionsApi> {
        get<Retrofit>().create(VersionsApi::class.java)
    }

    single<SettingsRepository> { DefaultSettingsRepository(androidContext()) }
    single<DnsSettingsRepository> { DefaultDnsSettingsRepository(androidContext()) }
    single<AppFilterRepository> { DefaultAppFilterRepository(androidContext()) }
    single<VersionReleaseRepository> { DefaultVersionReleaseRepository(androidContext(), get()) }
    single<VersionReleaseInteractor> { DefaultVersionReleaseInteractor(get()) }
    single<UpdateCheckApi> { get<Retrofit>().create(UpdateCheckApi::class.java) }
    single<UpdateCheckRepository> { DefaultUpdateCheckRepository(androidContext(), get()) }
    single<UpdateCheckInteractor> { DefaultUpdateCheckInteractor(get()) }
    single<AppUpdateInstaller> { DefaultAppUpdateInstaller(androidContext(), get()) }

    single { ServerRepository(get()) }
    single { SelectedCountryServerSync(androidContext(), get()) }
    single<ServerSelectionSyncCoordinator> { DefaultServerSelectionSyncCoordinator(androidContext(), get(), get(), get()) }
    single<ServerListInteractor> { DefaultServerListInteractor(androidContext(), get(), get()) }
    single<FavoritesCountryStore> { DefaultFavoritesCountryStore(androidContext()) }
    single<FavoritesServerStore> { DefaultFavoritesServerStore(androidContext()) }
    single<CountryServersInteractor> { DefaultCountryServersInteractor(androidContext(), get(), get()) }
    single { WorkManager.getInstance(androidContext()) }
    single<PeriodicWorkEnqueuer> { WorkManagerPeriodicWorkEnqueuer(get()) }
    single<ServerCacheTtlProvider> { SettingsServerCacheTtlProvider(androidContext()) }
    single<ServerRefreshScheduler> { DefaultServerRefreshScheduler(get(), get()) }

    single {
        val wait = getOrNull<ServerWait>()
        val lists = get<ServersV2Repository>()
        SseServerEventsClient(
            okHttpClient = get(),
            syncCoordinator = get(),
            waitRemainingMs = { url ->
                url.toHttpUrlOrNull()?.let { wait?.remainingMs("GET", it) } ?: 0L
            },
            listWaitRemainingMs = {
                listOfNotNull(
                    PrimaryDomainRoutes.v2CountriesUrl(ApiConstants.PRIMARY_SERVERS_URL),
                    PrimaryDomainRoutes.v2ServersUrl(ApiConstants.PRIMARY_SERVERS_URL)
                ).maxOfOrNull { url ->
                    url.toHttpUrlOrNull()?.let { wait?.remainingMs("GET", it) } ?: 0L
                } ?: 0L
            },
            listFetchFailures = { lists.listFetchFailures }
        )
    }

    single<YearProvider> { SystemYearProvider() }
    single<AboutInfoProvider> { DefaultAboutInfoProvider(get(), get()) }
    single<AboutLinksProvider> { DefaultAboutLinksProvider() }
    single<ElapsedRealtimeProvider> { SystemElapsedRealtimeProvider() }
    single<LogExportInteractor> { LogExportUseCase(get()) }

    viewModel { AboutViewModel(get(), get(), get(), get(), get()) }
    single<DnsLogger> { DefaultDnsLogger() }
    viewModel { DnsViewModel(get(), get()) }
    single<FilterLogger> { DefaultFilterLogger() }
    viewModel { FilterViewModel(get(), get()) }
    single<VpnConnectionStateProvider> { DefaultVpnConnectionStateProvider() }
    single<ServerListLogger> { DefaultServerListLogger() }
    viewModel { ServerListViewModel(get(), get(), get(), get()) }
    single<CountryServersLogger> { DefaultCountryServersLogger() }
    viewModel { CountryServersViewModel(get(), get(), get(), get()) }
    single<SettingsLogger> { DefaultSettingsLogger() }
    viewModel { SettingsViewModel(get(), get(), get(), get(), get()) }
    single<MainSelectionInteractor> { DefaultMainSelectionInteractor(androidContext(), get(), get()) }
    single<SplashServerPreloadInteractor> { DefaultSplashServerPreloadInteractor(get(), get(), androidContext()) }
    single<MainConnectionInteractor> { DefaultMainConnectionInteractor(androidContext()) }
    single<MainLogger> { DefaultMainLogger() }
    single { ConnectionControlsUseCase() }
    single<ConnectionControlsRuntime> { DefaultConnectionControlsRuntime() }
    single<ConnectionControlsSelectionStore> { DefaultConnectionControlsSelectionStore() }
    viewModel { MainViewModel(get(), get(), get(), get(), get(), get(), get()) }
}
