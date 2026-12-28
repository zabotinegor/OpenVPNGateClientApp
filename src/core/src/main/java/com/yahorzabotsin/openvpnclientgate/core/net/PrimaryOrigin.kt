package com.yahorzabotsin.openvpnclientgate.core.net

import okhttp3.HttpUrl

/** True when [url] has the scheme, host and port of the primary server. */
internal fun HttpUrl.hasSameOrigin(url: HttpUrl): Boolean =
    scheme == url.scheme && host == url.host && port == url.port
