# Backend endpoints

Every backend route this app calls, verified against source. The backend exposes more than this —
what matters is what the client actually uses.

## Called at runtime

| Endpoint | Caller |
|---|---|
| `GET /api/v2/servers/countries/active?locale=` | `servers/ServersV2Api.kt` |
| `GET /api/v2/servers?locale&countryCode&isActive&skip&take` | `servers/ServersV2Api.kt` — page size 50 |
| `POST /api/v2/servers/{id}/probe` | `servers/probe/ProbeApi.kt` |
| `GET /api/v1/servers/events` (SSE) | `servers/sse/SseServerEventsClient.kt` via `PrimaryDomainRoutes.sseServersEventsUrl` |
| `GET /api/v2/versions/check-update`, then `GET /api/v1/versions/check-update` | `updates/UpdateCheckRepository.kt` via `ApiConstants.primaryUpdateCheckUrls` — **v2 first, v1 as fallback** (not after a 429 or 503) |
| `GET /api/v1/versions/number/{versionName}/build/{buildNumber}?locale=` | `versions/VersionReleaseRepository.kt` |
| `GET {FALLBACK_SERVERS_URL}` (VPN Gate CSV) | `servers/ServerRepository.kt` |
| `POST /api/v1/app-device/challenge`, `POST /api/v1/app-device/attest` | `net/device/DeviceAttestation.kt` — only in builds with a signing key |

Update-check query parameters: `platform`, `releaseType`, `currentBuild`, `locale`. `releaseType`
comes from the `APP_RELEASE_TYPE` build field — see [build-config.md](build-config.md).

## Defined but not called

| Endpoint | Status |
|---|---|
| `GET /api/v1/servers/active` (legacy CSV on the primary host) | **Removed.** The dead `ApiConstants.primaryLegacyServersUrl()` helper (zero callers) was deleted. `resolveServerUrls` returns `[FALLBACK_SERVERS_URL]` for `VPNGATE` and `[]` for `DEFAULT_V2`. Any doc describing a three-step fallback through this route is wrong |
| `/api/v1/legal/*` | Not used. Legal documents are two hardcoded website URLs (`AboutMeta.PRIVACY_POLICY`, `AboutMeta.TERMS_OF_USE`) opened in a browser from the About screen |
| `/api/v1/general-info` | Not used. No reference anywhere in `src/` |

## URL derivation

Nothing is hardcoded. `PRIMARY_SERVERS_URL` and `FALLBACK_SERVERS_URL` are build-time fields;
`PrimaryDomainRoutes` strips any `/api/vN` marker from the configured base and rebuilds each path at
runtime. See [build-config.md](build-config.md).

Production builds set `PRIMARY_SERVERS_URL` to the canonical origin `https://openvpngateclient.com`,
which serves the same contract whether the Azure site or the RackNerd standby is active. Release
builds reject the retired `openvpngateclient.azurewebsites.net` host; see
[build-config.md](build-config.md#canonical-origin-safeguards).

## Request signing

Builds with a signing key (see [build-config.md](build-config.md#request-signing)) add headers to
every request whose scheme, host and port are those of `PRIMARY_SERVERS_URL`, and to no other. The
signing interceptor runs per redirect hop, so headers never travel to another host. Builds without
a key send nothing extra.

| Header | Value |
|---|---|
| `X-App-Key` | key id |
| `X-App-Build` | app `versionCode` |
| `X-App-Time` | unix seconds, device time plus the learned correction |
| `X-App-Sign` | HMAC-SHA256 over `METHOD`, path and query as sent, time and build joined with LF; base64url, no padding |
| `X-App-Device-Token` | token from the device check, when one is held |
| `X-App-Device-Sign` | SHA256withECDSA of the same text with the attested keystore key; base64url, no padding |

A refusal is `application/problem+json` with a `code` member. On `app_time` the app corrects its
clock from the `Date` header and repeats the request.

On `app_device`:

- the request carried a token that has not expired: the token is dropped, the next exchange waits
  six hours, the refusal goes to the caller;
- it carried no token, or an expired one: the request waits up to 10 seconds for one token exchange
  shared by all refused callers and, when a token is then held, is signed anew and sent again. When
  the exchange fails, takes longer or is paused, the refusal goes to the caller. The main thread
  never waits, and the exchange requests themselves never do.

A request is repeated at most once, also when `app_time` and `app_device` follow each other, so one
call makes at most two attempts (the shared exchange adds its own two requests). A request whose
body can be sent only once is not repeated. Refusals of another host, also after a redirect to it,
are ignored. Every other refusal is final.

The device check is best effort and runs in the background: the app posts an empty body to
`challenge` (answer: `challenge`, base64url), creates an EC P-256 keystore key attested with it and
posts `challenge` and `certificateChain` (base64 DER, leaf first) to `attest` (answer: `token`,
`expiresAt`). The token is renewed when a fifth of its lifetime is left. A failed exchange is silent
and waits 6 hours, or 24 hours when the server answers 404. The first requests after an install go
without the device headers.

## Retrofit clients

Two, wired in `core/di/CoreDi.kt`:

- unnamed — dummy base `https://openvpnclientgate.local/` with `ScalarsConverterFactory`, used only
  for `@Url`-driven APIs
- `named("v2")` — `ApiConstants.primaryRetrofitBaseUrl()` with `GsonConverterFactory`, and an HTTP cache
  for the `ETag` of the list routes (`Cache-Control: max-age=0` on each call, so every call asks the
  server)

On 429 and 503 every route of the primary server waits as asked: see
[Waiting When the Server Asks](../features/server-sync.md#waiting-when-the-server-asks).

## SSE has no fallback host

The SSE client rotates through a candidate URL list, but **only the primary is configured**.
`FALLBACK_SERVERS_URL` is deliberately excluded — it is a VPN Gate CSV endpoint and is not
SSE-capable. Rotation exists as a mechanism with nothing to rotate to in production. A doc claiming
"primary → fallback" rotation is describing a chain that is not configured.

*Last verified against: `core/AppConstants.kt`, `servers/ServersV2Api.kt`, `servers/probe/ProbeApi.kt`, `servers/sse/SseServerEventsClient.kt`, `updates/UpdateCheckRepository.kt`, `versions/VersionReleaseRepository.kt`, `core/di/CoreDi.kt` (2026-07-31).*
