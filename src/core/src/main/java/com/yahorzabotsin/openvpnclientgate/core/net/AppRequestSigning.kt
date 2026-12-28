package com.yahorzabotsin.openvpnclientgate.core.net

import com.yahorzabotsin.openvpnclientgate.core.net.device.DeviceCredentialProvider
import okhttp3.HttpUrl
import okhttp3.OkHttpClient

/** Installs request signing on the shared client. */
fun OkHttpClient.Builder.addAppRequestSigning(
    primary: HttpUrl,
    signer: AppRequestSigner,
    clock: ServerClock,
    appBuild: () -> Long,
    device: DeviceCredentialProvider? = null
): OkHttpClient.Builder = this
    .addInterceptor(RefusalInterceptor(primary, clock, device))
    .addNetworkInterceptor(RequestSigningInterceptor(primary, signer, clock, appBuild, device))
