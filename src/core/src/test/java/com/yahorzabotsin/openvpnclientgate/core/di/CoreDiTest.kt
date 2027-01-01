package com.yahorzabotsin.openvpnclientgate.core.di

import androidx.test.core.app.ApplicationProvider
import com.yahorzabotsin.openvpnclientgate.core.ApiConstants
import com.yahorzabotsin.openvpnclientgate.core.net.ServerWait
import com.yahorzabotsin.openvpnclientgate.core.servers.sse.SseServerEventsClient
import com.yahorzabotsin.openvpnclientgate.core.servers.SelectedCountryServerSync
import com.yahorzabotsin.openvpnclientgate.core.servers.ServerRepository
import com.yahorzabotsin.openvpnclientgate.core.servers.VpnServersApi
import com.yahorzabotsin.openvpnclientgate.core.settings.UserSettingsStore
import com.yahorzabotsin.openvpnclientgate.core.ui.about.AboutViewModel
import com.yahorzabotsin.openvpnclientgate.core.ui.main.MainViewModel
import com.yahorzabotsin.openvpnclientgate.core.ui.main.UpdateCheckInteractor
import com.yahorzabotsin.openvpnclientgate.vpn.ConnectivityUnderlyingNetworkMonitor
import com.yahorzabotsin.openvpnclientgate.vpn.UnderlyingNetworkMonitor
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.koin.android.ext.koin.androidContext
import org.koin.dsl.koinApplication
import org.koin.dsl.module
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [27])
class CoreDiTest {

    @Test
    fun `core module resolves repository`() {
        val koin = koinApplication {
            androidContext(ApplicationProvider.getApplicationContext())
            modules(coreModule)
        }.koin

        val repo = koin.get<ServerRepository>()
        assertNotNull(repo)
    }

    @Test
    fun `api can be injected from custom module`() {
        val fakeApi = FakeVpnServersApi()
        val koin = koinApplication {
            androidContext(ApplicationProvider.getApplicationContext())
            modules(
                module {
                    single<VpnServersApi> { fakeApi }
                    single { ServerRepository(get(), UserSettingsStore) }
                }
            )
        }.koin

        val repo = koin.get<ServerRepository>()
        assertSame(fakeApi, repo.api)
    }

    @Test
    fun `core module resolves update bindings and main view model`() {
        val koin = koinApplication {
            androidContext(ApplicationProvider.getApplicationContext())
            modules(coreModule)
        }.koin

        assertNotNull(koin.get<UpdateCheckInteractor>())
        assertNotNull(koin.get<SelectedCountryServerSync>())
        assertNotNull(koin.get<AboutViewModel>())
        assertNotNull(koin.get<MainViewModel>())
    }

    @Test
    fun `core module resolves one connectivity backed underlying network monitor`() {
        val koin = koinApplication {
            androidContext(ApplicationProvider.getApplicationContext())
            modules(coreModule)
        }.koin

        val monitor = koin.get<UnderlyingNetworkMonitor>()
        assertTrue(monitor is ConnectivityUnderlyingNetworkMonitor)
        assertSame("OpenVpnService and ServerAutoSwitcher must share one monitor", monitor, koin.get<UnderlyingNetworkMonitor>())
    }

    @Test
    fun `the shared client and the event stream respect a recorded wait`() {
        val koin = koinApplication {
            androidContext(ApplicationProvider.getApplicationContext())
            modules(coreModule)
        }.koin
        val url = ApiConstants.PRIMARY_SERVERS_URL.toHttpUrl().resolve("wired")!!
        val request = Request.Builder().url(url).build()
        koin.get<ServerWait>().record(
            Response.Builder()
                .request(request)
                .protocol(Protocol.HTTP_1_1)
                .code(429)
                .message("refused")
                .build()
        )

        // Answered locally: the host of a test build does not resolve.
        assertEquals(429, koin.get<OkHttpClient>().newCall(request).execute().use { it.code })
        assertTrue(koin.get<SseServerEventsClient>().waitRemainingMs(url.toString()) > 0L)
    }

    private class FakeVpnServersApi : VpnServersApi {
        override suspend fun getServers(url: String): ResponseBody =
            "".toResponseBody("text/plain".toMediaType())
    }
}
