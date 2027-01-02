# Server List Synchronization Flow

## Scope

## Index

Read this list first and jump to the one relevant heading — do not read the whole file.

- [Scope](#scope)
- [Main Details Display Contract](#main-details-display-contract)
- [Source of Truth](#source-of-truth)
- [Trigger Matrix](#trigger-matrix)
- [Decision Conditions](#decision-conditions)
- [Connect-time configData Freshness](#connect-time-configdata-freshness)
- [V2 Server Source (DEFAULT_V2)](#v2-server-source-default_v2)
- [Source-Independent App Metadata Calls](#source-independent-app-metadata-calls)
- [Waiting When the Server Asks](#waiting-when-the-server-asks)
- [Hardprobe Trigger Points](#hardprobe-trigger-points)
- [Status Sync: Live AIDL Push vs. Snapshot-Poll Fallback](#status-sync-live-aidl-push-vs-snapshot-poll-fallback)
- [Foreground Service Lifecycle Guard in `syncEngineState()`](#foreground-service-lifecycle-guard-in-syncenginestate)
- [SSE Server-Push Sync (SUB-02)](#sse-server-push-sync-sub-02)

---

This document describes how server-list synchronization is orchestrated around the shared main UI (speedometer and connection controls) for both mobile and TV launchers.

## Main Details Display Contract
The shared connection details surface uses a split contract:
- `Server` value: selected server position as `current/total` in the selected country list for all sources.
- `Address` value: city + UTC for `DEFAULT_V2` when city metadata is available, city only when UTC is missing, and selected server IP for non-`DEFAULT_V2` sources or when city metadata is unavailable.

The `Server` value applies to `DEFAULT_V2` and `VPNGATE`.
The `Address` value is source-aware and only switches to city/UTC formatting for `DEFAULT_V2`.

## Source of Truth
Use `ServerSelectionSyncCoordinator` as the single synchronization entrypoint:
- `src/core/src/main/java/com/yahorzabotsin/openvpnclientgate/core/servers/ServerSelectionSyncCoordinator.kt`

The coordinator owns this flow:
1. Optional cache reset (`clearCacheBeforeRefresh=true`)
2. Source-aware fetch via `ServersV2SyncCoordinator` for `DEFAULT_V2` or `ServerRepository.getServers(...)` for CSV-backed sources
3. When `DEFAULT_V2` primary fetch fails, fall back **directly** to `FALLBACK_SERVERS_URL` (VPN Gate CSV) — there is no intermediate legacy-CSV step (exception: [Waiting When the Server Asks](#waiting-when-the-server-asks))
4. Post-refresh selected-country alignment via `SelectedCountryServerSync.syncAfterRefresh(...)` for CSV-backed data

## Trigger Matrix
| Trigger | File | Mode |
| --- | --- | --- |
| Splash preload | `src/core/src/main/java/com/yahorzabotsin/openvpnclientgate/core/ui/splash/SplashServerPreloadInteractor.kt` | `forceRefresh=false`, `cacheOnly=feature-flag dependent`, `clearCacheBeforeRefresh=false`. For `DEFAULT_V2`, only country list is pre-fetched; server configs are loaded lazily per country. |
| Main foreground entry (`onStart`) | `src/core/src/main/java/com/yahorzabotsin/openvpnclientgate/core/ui/main/MainActivityCore.kt` -> `MainViewModel` | `forceRefresh=false`, debounced, `cacheOnly=feature-flag dependent` |
| Main initial selection load | `src/core/src/main/java/com/yahorzabotsin/openvpnclientgate/core/ui/main/MainViewModel.kt` | Pre-sync before `MainSelectionInteractor.loadInitialSelection(...)`. After the load completes, `updateSelectedServer(...)` is **skipped** when `pendingUserSelectionOverride=true` (user explicitly selected a server while the coroutine was in-flight). Both `loadInitialSelection()` and `syncServersForForegroundIfDue()` carry this double-guard to prevent any async startup path from clobbering an in-flight user selection. `isBackgroundRefresh=true` is also set on the sync call inside `loadInitialSelection()` to signal that this is a non-user-initiated refresh path. |
| Periodic background refresh | `src/core/src/main/java/com/yahorzabotsin/openvpnclientgate/core/servers/refresh/ServerRefreshWorker.kt` | `forceRefresh=true`, `cacheOnly=false`, `clearCacheBeforeRefresh=false` |
| SSE connection open (`onOpen`) | `src/core/src/main/java/com/yahorzabotsin/openvpnclientgate/core/servers/sse/SseServerEventsClient.kt` | `forceRefresh=true` at most once per 5 min (1 min after a forced one that threw or was cancelled), otherwise `false`; `cacheOnly=false`, `clearCacheBeforeRefresh=false`. Runs on every successful SSE connection open: at once for the first one after a start, after a random wait of up to 10 s for a reconnect. It covers foreground returns, network reconnects, and initial launch. Added in SUB-03 (SSE reconnect correctness). |
| SSE server-changed push event | `src/core/src/main/java/com/yahorzabotsin/openvpnclientgate/core/servers/sse/SseServerEventsClient.kt` | `forceRefresh=true`, `cacheOnly=false`, `clearCacheBeforeRefresh=false`, after a random wait of up to 10 s. Fires when the backend pushes a `servers-changed` SSE event. Events are routed through a `MutableSharedFlow` with `debounce(500 ms)` so a burst of N rapid events collapses into a single sync call (added in SUB-04). Independent of the `onOpen` sync; both may fire in rapid succession on reconnect followed by an immediate push. |
| Background UI update (via signal) | `src/core/src/main/java/com/yahorzabotsin/openvpnclientgate/core/ui/main/MainViewModel.kt` init + `onStoreVersionChanged()` | Cache-only load after `SelectedCountryVersionSignal.version` bump; no network sync |
| Server source switch in settings | `src/core/src/main/java/com/yahorzabotsin/openvpnclientgate/core/ui/settings/SettingsViewModel.kt` | `forceRefresh=true`, `clearCacheBeforeRefresh=false` |

## Decision Conditions
- `cacheOnly` uses `ServerRefreshFeatureFlags.shouldUseCacheOnlyWhenVpnConnected(...)`.
- `forceRefresh` bypasses fresh-cache short-circuit in repository fetch logic.
- `clearCacheBeforeRefresh=true` resets the caches before the fetch; the server-source switch in settings does not set it.
- Main foreground sync is debounced in `MainViewModel` to avoid duplicate work around lifecycle transitions.

## Connect-time configData Freshness

`MainConnectionInteractor.prepareStart()` decides which server config to pass to the VPN engine. When `preferUserSelection=true` (i.e. `pendingUserSelectionOverride` is set), `prepareStart()` reads `configData` from `SelectedCountryStore.currentServer()` at Connect time rather than from the `selectedServer` field in ViewModel state. This is necessary because SSE sync (or any background sync) can push a new server list from the API between user selection and the Connect tap, causing the ViewModel's cached `selectedServer.config` to become stale while `SelectedCountryStore` holds the fresh value.

### Last-successful server restore (shared-IP entries)
- `SelectedCountryStore.saveLastSuccessfulConfig(...)` also persists `last_success_server_key`, the `ServerIdentity` key of the server that connected.
- On a plain Connect with auto-switch enabled, `MainConnectionInteractor.prepareStart()` calls `restoreLastSuccessfulServerIndex()` first, which points the index at that key via `setCurrentIndexByKey`. `ensureIndexForConfig(...)` is only the fallback, used when no key is stored or the server was removed by a refresh.
- `ensureIndexForConfig(...)` matches config+IP, then config, then an entry PROVEN to be the started target (the cursor entry first, then the first entry with the same decoded config and a compatible IP, then, only when no entry has the started config, the entry holding the recorded last-successful identity when the start is that recorded config and that entry still declares the started endpoint, then the first id-less same-IP entry with the same declared endpoint), then IP. A proven entry wins wherever the cursor sits, parked or not, and the cursor moves onto it unparked; the decoded ACTION_START config is therefore found even when it sits behind an earlier same-IP sibling or the selection moved to another same-IP entry while the start was dispatched. Only when no entry is proven does the IP step apply: when the current entry already has the started IP, it keeps the current entry instead of collapsing onto the first same-IP entry. The IP-only step only positions the counter: a parked cursor is left untouched, and an unparked cursor that moves by IP alone is parked on the new position, because an IP cannot prove which same-IP entry was started. Among start paths the park is cleared only by a proven match (the relocation above or `saveLastStartedConfig`, below); any explicit selection or cycle move also replaces it.
- Reconnect `ACTION_START` and the success persist both pass `alignIndex=false`, so neither moves the index.
- A manual start carries the IP the connect interactor resolved (`VpnManager.startVpn(..., ip)`, the `vpn.IP` extra) and `OpenVpnService.resolveStartIp` prefers it over the cursor's own IP. The decoded ACTION_START config usually cannot be matched to a stored entry, so without it a cursor parked on another server (a refresh removed the last-successful one) would overwrite `last_started_ip`, and then `last_success_ip`, with the parked entry's IP. The IP only fills the recorded IP; it never proves identity or unparks the cursor. Reconnect starts pass no IP and keep the previous resolution.
- Identity keys are cached in a single-entry cache (`ServerIdentityKeyCache`) keyed by the exact persisted `selected_country_servers` JSON string, so only the latest raw string and its keys are retained. Every identity consumer reads the raw value and the keys under `SelectionWriteLock.monitor` (the monitor all list writes take), and the list is parsed from that same raw value, so keys always describe the list they were looked up under. Any content change or reorder changes the raw string and rebuilds the keys; an unchanged list costs no JSON parsing, Base64 decoding, config parsing or SHA-256. Every connected-state persistence (each connected AIDL callback and each connected status snapshot, see [Status Sync](#status-sync-live-aidl-push-vs-snapshot-poll-fallback)) therefore derives nothing on an unchanged list, including for CSV servers without positive IDs. `saveSelectionPreservingIndex` derives the previous list's keys before the write for the same reason.
- `saveLastStartedConfig` records `last_started_server_key` at ACTION_START. An aligned start (`alignIndex=true`) records the key of the entry under the cursor only when that entry is proven to be the started target (see below), parked or not; otherwise it records the empty value, which means "no identity", and a parked cursor is unparked only by the proven match. A reconnect start (`alignIndex=false`) never unparks. A successful connection whose config, country and IP equal the last start copies that captured identity instead of reading a live selection that may have changed while connecting. When a start record exists but describes another attempt (a stale snapshot after a newer start), the success records no identity (`last_success_server_key` is removed) rather than pairing its config with another attempt's key. Only legacy prefs that have no `last_started_server_key` at all, and direct callers without any start record, fall back to the current attempted server, and even then only while the entry under the cursor is proven to be the config that succeeded.
- An identity is captured (and a parked cursor cleared) by a manual start (`alignIndex=true`) only when the entry under the cursor is proven to be the started target: the same config (the stored Base64 config or its decoded text, which is what ACTION_START carries) with a compatible IP; or, for an id-less entry only, the same declared endpoint on the same IP; or, as a fallback used only when no listed entry has the started config, the entry that holds the stored `last_success_server_key` when the start is exactly the stored `last_success_config` (same selected country, IP agreeing with `last_success_ip` when both are non-blank) and that still declares the started endpoint. The fallback lets an id-backed server whose config the backend re-issued under the same id keep its identity across Connects instead of losing it to the stale decoded config. It never outranks an entry whose own config is the started one: a key written by an older build without any proof (it could name the wrong same-IP server) is therefore healed by the config match on the first Connect instead of being kept. Accepted residual risk: an old wrong key whose real server was re-issued without changing its endpoint is still taken at face value, because nothing in the list can disprove it. An entry with a positive backend id is otherwise identified by that id, so a same-IP, same-endpoint survivor with another id is not a match unless its config is equivalent, and a different id at the same IP never inherits the stored identity. A same-IP entry with a different config/endpoint never clears the park; the IP alone is not a match. Besides this, the park is cleared when `ensureIndexForConfig` relocates the cursor onto an entry proven by an exact config (or config+IP) match, a decoded-config match, the last-successful identity holder, or an id-less endpoint match (`setIndex` writes the index unparked, and the relocation target is itself the proven entry). This also holds when the index alignment had to fall back to the IP (including the auto-switch `prepareAutoSwitchFromStart` path): the cursor is left parked or re-parked and the start records the empty value, so the next Connect and the auto-switch cycle never treat a never-started same-IP server as attempted. The refresh write itself is a durable `commit()` of the list followed by an `apply()` of the restored index/parked flag; a process kill between the two leaves the new list with index 0 unparked (pre-existing, accepted residual risk). An aligned start with no proven identity parks the current cursor when its non-blank IP differs from the started IP, or when both configs declare different endpoints at the same IP. The numeric selection stays in place, while the empty started identity and parked flag are written together so cycle seeding and hardprobe attribution ignore that disproven entry. Opaque same-IP config drift remains compatible with the historical by-IP failure attribution when endpoints cannot be compared; the IP still does not become a persisted server identity.
- Last-success config, country, IP and identity key are written in one SharedPreferences edit, and every index write (`writeIndex`, `setIndex`, `saveSelection`) writes the index and parked flag in one edit. The one exception is the no-survivor park in `saveSelectionPreservingIndex`: `saveSelection` first writes the list with index 0 and clears the flag, then `markIndexParked` sets the flag in a second edit. Both run under the selection monitor, so in-process readers never observe the gap, but a process kill can persist the list edit without that flag (the same window as the refresh `commit()`+`apply()` residual above). `apply()` guarantees in-process consistency (the in-memory map changes atomically) but not durability: a process kill right after a write may lose the whole edit, never a part of a single edit.

## V2 Server Source (DEFAULT_V2)

### Two-Phase Lazy Load
At splash, `ServersV2SyncCoordinator` pre-fetches the country list only. Per-country server lists are fetched lazily when the user selects a country in the main screen.

### One Country List Request per Refresh
A shared sync entrypoint asks for the country list once and hands it to the selected-country step (`syncSelectedCountryServers(fetchedCountries = ...)`). This also holds when the request failed and the stored list answered it. The selected-country step asks again only when the app language changed while the list was being fetched. Two separate refreshes do not share a request.

### Trusted Fallback Chain
When a shared sync entrypoint runs under `DEFAULT_V2`, the app tries the primary v2 routes first. If that fetch fails, the coordinator falls back directly to `FALLBACK_SERVERS_URL` (VPN Gate CSV). Successful fallback persists `VPNGATE` as the working source, reusing the existing persisted-source behavior for CSV flows. A 429 or 503 is the exception, in both the fallback and the saving: see [Waiting When the Server Asks](#waiting-when-the-server-asks).

### Components
- `ServersV2Api` → `ServersV2Repository` → `ServersV2SyncCoordinator`
- `SplashServerPreloadInteractor` routes to the v2 path or the legacy path based on `UserSettingsStore.serverSource`.
- `CountryServersInteractor` drives lazy per-country loads: UI paged browsing via `getServersPage(skip, take)` (US-23) and eager full fetches via `getServersForCountry()`; it also owns selection resolution and the session-isolated silent backfill.
- `DefaultServerSelectionSyncCoordinator` owns the `DEFAULT_V2 -> VPN Gate CSV` fallback handoff for shared sync triggers. There is no legacy-CSV hop: the dead `ApiConstants.primaryLegacyServersUrl()` helper (zero callers) was removed.

### Localization
- `ServersV2Repository` resolves locale from `UserSettingsStore.resolvePreferredLocale(...)` and sends it as the `locale` query on both `getCountries(...)` and `getServers(...)` v2 API calls.
- Mapping: `SYSTEM` -> runtime locale language code with `en` fallback when blank, `ENGLISH` -> `en`, `RUSSIAN` -> `ru`, `POLISH` -> `pl`.
- Locale parameterization applies only to `DEFAULT_V2`. `VPNGATE` (CSV-backed) does not use locale-parameterized queries.

### Selected-Country Relocalization on Language Change
- Trigger: language selection change in `SettingsViewModel` under `DEFAULT_V2` starts a forced selected-country synchronization path.
- Country matching is code-first against the refreshed localized country list to avoid stale-name mismatches after locale switch.
- Server list rewrite uses `SelectedCountryStore.saveSelectionPreservingIndex(...)` so current server identity/index is retained when available.
- Display label rewrite uses `SelectedCountryStore.updateSelectedCountryName(...)`, which bumps `SelectedCountryVersionSignal` so main UI reloads selection state in-session.
- The index and parked flag are written in a single SharedPreferences edit (`apply()`) when restoring a surviving selection or parking at a surviving successor.
- The index is restored by server identity (`restoreIndexByIdentity`, matching `ServerIdentity` keys), not by config or IP. If the previously current server is gone, the index is parked on the predecessor (in the old order) of the first surviving successor, so a circular scan resumes at that successor without skipping or revisiting survivors. If no old entry survives (the pool was replaced), the index stays on the first new entry and is parked too. The parked index is flagged as a cursor only (`selected_country_index_parked`, cleared by any other index write or by a manual start whose config/endpoint matches the parked entry; a reconnect `ACTION_START` keeps it, because a flag still set at that point means a refresh removed the candidate the auto-switch had selected); while it is set, `currentAttemptedServerKey()` returns `null`, so neither the auto-switch cycle seed nor `last_success_server_key` treats the never-started parked entry as attempted, and `getCurrentServerIdIfMatchingLastStarted()` returns 0 (no hardprobe for the parked entry).
- Non-v2 sources do not execute this relocalization path and keep existing CSV-backed behavior.

### Cache Strategy
- Countries cached per locale in `v2_countries_<locale>.json`; timestamp stored in SharedPrefs key `servers_v2_cache` / `ts_countries_<locale>`.
- Servers cached per country and locale in `v2_servers_<code>_<locale>.json`; timestamp stored as `ts_servers_<code>_<locale>`.
- TTL is read from `UserSettingsStore.cacheTtlMs`.
- On network error or parse failure (including Gson deserialization exceptions), stale cache is returned if available. If no cache exists, IOException is propagated to the caller for graceful handling. This behavior is implemented in `ServersV2Repository.getCountries()` and `ServersV2Repository.getServersForCountry()`.

### Pagination
Two paging paths exist under DEFAULT_V2:

- **Eager full fetch** (`ServersV2Repository.getServersForCountry()` / `fetchAllPages()`) — used by shared sync entrypoints (splash preload, periodic refresh, selected-country sync, relocalization). Page size 50; pages are fetched in a loop until the raw page count is less than 50 or the accumulated total meets or exceeds the authoritative `page.total` field (or `serverCount` fallback when `total=0`), bounded by a 200-page safety limit.
- **UI paged browsing (US-23)** — the country servers screen loads one page at a time via `CountryServersInteractor.getServersPage(skip, take)`. Page size is derived from the device's real screen height and a measured server-row height at runtime (`ServerListPageSizeCalculator` — no hardcoded item-count constant), scrolling within 5 rows of the loaded end triggers the next page, and a loading footer shows while the fetch is in flight. Paging state mutations run on a deferred non-immediate main scope guarded by a synchronous in-flight claim, so adapter updates never execute inside RecyclerView's scroll-callback frame. A failed page keeps `nextSkip` untouched and surfaces an error-footer Retry control that resumes from the same skip. Selecting a server from a partial list resolves the selection immediately and kicks off a session-isolated silent background backfill (`accumulate=false`: own local merge, same 200-page safety limit, non-advancing-cursor guard) that persists the full auto-switch candidate pool plus the country's full-list cache only when complete. Leaving the screen mid-session releases the repository accumulator via `abandonPagingSession()`. Re-opening a country whose full-list cache is still within TTL serves the entire list instantly through the warm-cache fast path with zero network paging requests.

### Filtering
Servers with empty `configData` are dropped silently before caching.

### Migration
Stale persisted values from removed sources (`"DEFAULT"`, `"LEGACY"`, `"CUSTOM"`) are silently migrated to `DEFAULT_V2` on load (see `UserSettingsStore.load()` for the authoritative migration logic). New installs default to `DEFAULT_V2`.

## Source-Independent App Metadata Calls
- Release notes (`What's New`) always use routes derived from `PRIMARY_SERVERS_URL` and do not depend on the selected server source.
- Update checks (`Get Update`) always use routes derived from `PRIMARY_SERVERS_URL`. `FALLBACK_SERVERS_URL` is never trusted as an update host.

## Waiting When the Server Asks

`ServerWait` (`core/net/ServerWait.kt`) applies to the primary server only; VPN Gate is not affected.

- A 429 or 503 starts a wait for that route (method and path, numbers in the path counting as one).
  `Retry-After` is read as seconds or an HTTP date (measured against the answer's `Date`). Absent,
  negative or unreadable: 60 s. Always between 1 s and 1 h.
- While it lasts no request of the route is sent. The caller gets the same status at once, so screens
  and messages are those of the real answer. Nothing sleeps in the request path.
- The end of a wait is stored, so it holds after a process restart. A device clock moved back ends a
  wait that would be longer than 1 h.
- A repeat after `app_time` or `app_device` respects it too. One call sends at most four requests:
  the request, the two steps of a device exchange and one repeat.
- A 429 or 503 on the country list, with or without `Retry-After`, keeps a stored list the screens
  can read (the current language, the legacy file included): no VPN Gate fallback. A list in another
  language or a stored selection alone does not count.
- With no such list, VPN Gate stands in: its lists are shown and read, but it is **not** saved as the
  server source (`UserSettingsStore.shownSource` differs from the chosen `serverSource`, which Settings
  keeps showing). That a stand-in is shown is stored apart from the chosen source, so it holds after a
  restart. It ends when a sync that asks the server succeeds, when a refusal finds a readable list of
  ours, when the user picks a source, or when another failure saves VPN Gate as the source. No other failure and no
  cache-only sync ends it. Screens already open keep working with the rows they
  loaded.
- For every other failure the fallback is unchanged, including saving VPN Gate as the source.
- The update check does not try the older route after a 429 or 503.
- The periodic refresh waits about 10 s and then 20 s (jittered) between its attempts.
- The v2 list routes are cached with their `ETag` (20 MB in the cache directory). Every call still
  asks the server with `If-None-Match`; a 304 uses the stored answer.
- A probe attempt that falls inside a wait counts as one of its five attempts.
- Known limit: a forced refresh after a stream opens counts as done when it silently falls back to a
  stored list, so the next connection does not force it again for 5 min.
- A stream opened within 5 min of that forced refresh reads the stored lists and leaves one forced
  catch-up waiting for the end of the interval. It also waits out a wait on the country or server
  list route, is cancelled with the client, and is dropped when a forced refresh of the stream
  client, started after the skip, has brought the lists up to date. A refresh that stored or stand-in
  lists answered does not count: the catch-up is then made again, an interval later.

## Hardprobe Trigger Points

**This section is the canonical, authoritative list** — `docs/guides/adb-cookbook.md` and
`docs/guides/how-to.md` both link here instead of keeping their own copy, after one of those
copies was found to have drifted stale (undercounting the trigger points). If you add or change a
trigger point, update it here only.

When a VPN disconnect or inactivity event fires, the following code paths can enqueue a hardprobe request via `ProbeRequestQueue`:

1. **Autoswitch timeout / immediate switch** (`ServerAutoSwitcher.requestSwitchNow()`): the failing server ID is captured *before* `SelectedCountryStore.nextUnvisitedServer()` advances to the next unvisited server. If the VPN status level is `LEVEL_NONETWORK` the ID is forced to 0 (no probe enqueued). If the ID is non-zero, `probeRequestQueue?.enqueue(failingServerId)` is called for the server that stalled. Added in SUB-04.

2. **Watchdog recovery** (`OpenVpnService.handleConnectedProbeResult()`): before watchdog recovery starts, `SelectedCountryStore.getCurrentServerIdIfMatchingLastStarted(applicationContext)` is called and a probe is enqueued if the ID is non-zero. The guard matches by server IP to prevent spurious probes when selection changed while connected. Added in SUB-04.

3. **User-initiated disconnect** (`OpenVpnService.finishStopFlowConfirmed()`): when the user explicitly taps Disconnect and the engine confirms the terminal level, `SelectedCountryStore.getCurrentServerIdIfMatchingLastStarted(applicationContext)` is called to obtain the active server ID and `probeQueue?.enqueue(serverId)` is called. Added in US-12.

4. **DEFAULT_V2 hydration early-return** (`ServerAutoSwitcher.requestSwitchNow()`): when an auto-switch fires but the server list is empty and DEFAULT_V2 on-demand hydration is triggered, a probe is enqueued for the failing server before the early return, consistent with all other exit paths of `requestSwitchNow`. Added in US-12.

5. **VPN_STATUS engine auto-switch** (`OpenVpnService.updateState()`): when the engine signals a failure level through the `VPN_STATUS` path and `userInitiatedStart=true`, `probeQueue?.enqueue(vpnStatusFailingServerId)` is called for the failing server before the switch. This is the primary probe trigger in fast-failing scenarios. Added in SUB-04.

In all paths, a server ID of 0 silently suppresses probe enqueue (covers both `LEVEL_NONETWORK` device-loss events and legacy CSV servers that have no integer ID from the v2 API). `ProbeRequestQueue` uses WorkManager `KEEP` deduplication, so rapid re-enqueue for the same server ID does not double-fire. It is wired by Koin in `OpenVpnService.onCreate()` and cleared in `onDestroy()`; `ServerAutoSwitcher.probeRequestQueue` is set from the same Koin instance at that time.

**Delivery limits** (`ProbeRequestWorker`): 202 is success; 403, 404 and 422 are final. 429, 5xx, any other status and network errors are retried with exponential backoff from 30 s (each repeat also waits up to 15 s at random), at most 5 attempts in all; then the request is dropped.

See [adb-cookbook.md](../guides/adb-cookbook.md) for logcat filters and device commands useful when verifying these trigger points.

## Status Sync: Live AIDL Push vs. Snapshot-Poll Fallback

`OpenVpnService` receives engine connection status from two independent sources that both
ultimately call `syncEngineState(level, state, allowAutoSwitch)`, which forwards to
`ConnectionStateManager.updateFromEngine(...)` and — only when `allowAutoSwitch=true` —
`ServerAutoSwitcher.onEngineLevel(...)`:

1. **Live AIDL push** — `updateStateString(...)`, invoked on the engine's binder thread whenever
   the engine itself pushes a state change. This is the primary, low-latency source and always
   passes `allowAutoSwitch=true`.
2. **Snapshot-poll fallback** — `applyStatusSnapshot(snapshot)`, invoked on the main thread from
   three call sites: `trafficPollRunnable` (gated — only fires when
   `now - lastStatusSnapshotMs > 5_000L`), `onServiceConnected` (ungated, on bind), and
   `ACTION_SYNC_STATUS` (ungated, e.g. on app foreground). This path exists to keep
   `ConnectionStateManager` (and therefore the UI) in sync even when the live push channel goes
   quiet.

### Freshness predicate: `isAidlFresh()`

`isAidlFresh()` is the single shared predicate for "has the live push channel reported recently":

```kotlin
private fun isAidlFresh(): Boolean {
    val now = watchdogNowMs()
    return boundToStatus && lastLiveStatusMs > 0L && (now - lastLiveStatusMs) <= aidlFreshWindowMs
}
```

It governs four consumers: `getLatestObservedEngineState()`, `shouldUseVpnStatus()`
(`= !isAidlFresh()`), `shouldSupplementAidlWithVpnStatus()`, and — as of the fix below —
`applyStatusSnapshot()`. `lastLiveStatusMs` (updated on every live push callback) and
`lastStatusSnapshotMs` (updated on every snapshot, live or polled) are both `@Volatile`, since one
is written on the binder thread and read on the main thread.

### Fix: snapshot-poll path must drive auto-switch when push is stale (bug 86cb21563, 2026-08-06)

`applyStatusSnapshot()` previously hardcoded `allowAutoSwitch=false`, on the assumption that the
live push path was always the authoritative auto-switch driver. In practice, when the engine's
live AIDL push callback stalls (observed in the field — see
`docs/guides/troubleshooting.md`), the poll fallback kept the UI accurate but never woke
`ServerAutoSwitcher`, so its timeout timer never started and the app hung on "Connecting..."
indefinitely with no automatic server switch.

The fix computes the flag instead of hardcoding it:

```kotlin
val livePushStale = !isAidlFresh()
syncEngineState(level, snapshot.state, allowAutoSwitch = livePushStale)
```

- **Push healthy** (`isAidlFresh()==true`): `allowAutoSwitch=false`, identical to prior behavior —
  the live push path remains the sole auto-switch driver, no duplicate triggers.
- **Push stale** (`isAidlFresh()==false`): `allowAutoSwitch=true` — the poll fallback takes over
  driving `ServerAutoSwitcher` until the live push channel recovers.

**No duplicate/competing-switch risk under normal operation.** The poll gate in
`trafficPollRunnable` (`> 5_000L` since the last snapshot) is strictly wider than
`aidlFreshWindowMs` (`3_000L`), so a poll-driven `applyStatusSnapshot` call structurally implies
the push channel is already stale — the two paths cannot both be "active drivers" for the same
gated poll tick. `ServerAutoSwitcher.onEngineLevel`'s own timer is additionally idempotent per
level (`if (!timerActive) start() else if (timerLevel != level) restart()`), so even the two
ungated call sites (`onServiceConnected`, `ACTION_SYNC_STATUS`) cannot duplicate or restart an
already-running timer for the same level.

Regression coverage: `OpenVpnServiceStatusSyncTest.kt` (`applyStatusSnapshot_*` tests — stale-wake,
fresh-suppress, exactly-at-threshold boundary, never-pushed boundary, and the widened
`LEVEL_AUTH_FAILED` immediate-switch case) and `ServerAutoSwitcherTest.kt`.

## Foreground Service Lifecycle Guard in `syncEngineState()`

`OpenVpnService.syncEngineState()` is called on every engine-level callback and decides whether
to call `exitControllerForeground()` — which cancels the `startForeground()` safety net established
in `onCreate()`.

**Guard condition (as of 2026-06-25 fix):** `exitControllerForeground()` is NOT called when:

- The engine level is `LEVEL_START` — connection is being established; foreground must stay active.
- The engine level is `UNKNOWN_LEVEL` — engine not yet initialized; foreground must stay active.
- The engine level is an idle level (`LEVEL_NOTCONNECTED` or `LEVEL_NONETWORK`) **and**
  `ConnectionStateManager.reconnectingHint.value` is `true` (a chained auto-switch is pending), or
  a user-started session is live when `LEVEL_NONETWORK` arrives (a hold, see
  [connection-recovery.md](connection-recovery.md#engine-nonetwork-on-a-live-session)).

In code this is expressed as:

```kotlin
val idleLevel = level == LEVEL_NOTCONNECTED || level == LEVEL_NONETWORK
val noNetworkHold = level == LEVEL_NONETWORK && !userInitiatedStop &&
    ConnectionStateManager.isSessionLiveForNoNetwork()
val reconnectPending = idleLevel &&
    (ConnectionStateManager.reconnectingHint.value || userInitiatedStart || noNetworkHold)
if (controllerForegroundActive
    && level != LEVEL_START
    && level != UNKNOWN_LEVEL
    && !reconnectPending) {
    exitControllerForeground()
}
```

**Conditional idle-level guard:** `LEVEL_NOTCONNECTED` and `LEVEL_NONETWORK` only skip
`exitControllerForeground()` when `reconnectingHint=true`. During a chained auto-switch the
engine is intentionally torn down before the next server is started, so keeping the FGS
notification alive avoids reopening the Android Activity Manager's 5-second foreground-service
timer. If the user then reconnects within that window without a matching `startForeground()` call,
Android throws a `RemoteServiceException` crash.

When `reconnectingHint=false` (no reconnect pending), idle levels cause `exitControllerForeground()`
to be called normally, removing the stale "VPN connecting" notification.

**`ACTION_STOP` and `ACTION_SYNC_STATUS` are unaffected:** both handlers call
`exitControllerForeground()` directly and unconditionally on their own paths, so the
`reconnectingHint` guard does not apply to them.

## SSE Server-Push Sync (SUB-02)

`SseServerEventsClient` opens a persistent HTTP/SSE connection to `GET /api/v1/servers/events`
and calls `ServerSelectionSyncCoordinator.sync(forceRefresh=true, cacheOnly=false)` whenever
the backend pushes a `servers-changed` event. This provides near-instant cache invalidation
without polling.

### Lifecycle

- **Start**: `CoreApp.registerSseLifecycleObserver()` adds `SseServerEventsClient` as a
  `ProcessLifecycleOwner` observer after `startKoin`. On `onStart` the SSE connection loop
  begins; on `onStop` it is cancelled gracefully. The client is therefore active only while the
  app is in the foreground.
- **Backoff**: On network error or non-2xx response the client retries with jittered exponential backoff
  starting at 5 s and capping at 5 min (each wait is between half of that value and all of it).
  Only the first connection of a start is made at once. A wait the server asked for is kept. The backoff counter is reset **only** in `onClosed` /
  `onFailure` via `maybeResetBackoff()`, which applies a stability-threshold guard: the counter
  is reset only when the connection was alive for at least `STABLE_CONNECTION_RESET_DELAY_MS`
  (10 s). Receiving an `onEvent` callback does **not** reset the counter (changed in SUB-03 to
  prevent a hot-reconnect loop when a degraded server sends events then drops the connection).
- **Coexistence**: The SSE path and the WorkManager periodic refresh (`ServerRefreshWorker`) are
  independent. The periodic refresh continues on its own schedule; SSE provides an additional
  faster trigger.

### OkHttp client isolation

`SseServerEventsClient` calls `okHttpClient.newBuilder().readTimeout(0, TimeUnit.SECONDS).build()`
to produce a **per-instance child client** for the SSE connection. The shared singleton `OkHttpClient`
wired by Koin retains its default read timeout and is not mutated.

### Endpoint derivation and URL fallback (SUB-05)

`SseServerEventsClient` accepts an ordered list of candidate SSE URLs (`sseUrlsProvider`). By
default this list is built by `defaultSseUrls()`: only `PRIMARY_SERVERS_URL` is used, via
`PrimaryDomainRoutes.sseServersEventsUrl()`. `FALLBACK_SERVERS_URL` is the VPN Gate CSV URL
(`https://www.vpngate.net/api/iphone/`) and is not an SSE-capable endpoint, so it is
intentionally excluded. URLs are never hardcoded. If the primary derivation returns `null`
(e.g. build property absent), the list falls back to the local placeholder
`https://openvpnclientgate.local/api/v1/servers/events`, which always fails safely on a real
device. When the primary SSE endpoint is unreachable, the WorkManager periodic refresh
(`ServerRefreshWorker`) is the safety net.

After `urlFailureThreshold` (default 3) consecutive failures on the current URL the client
advances `currentUrlIndex` to the next candidate and resets `failuresOnCurrentUrl` to zero.
`reconnectAttempt` is intentionally **not** reset on URL rotation: exponential backoff must keep
accumulating across switches so that a complete outage (all URLs failing) eventually reaches
`MAX_BACKOFF_MS` (5 min) instead of spinning at the initial delay. The rotation is circular:
after the last URL the index wraps back to the primary.

**`onOpen` does not reset `failuresOnCurrentUrl`.** It records `openedAt` and triggers a sync,
nothing more. The counter is cleared only by `maybeResetBackoff()`, called from `onClosed`/`onFailure`
and only once the connection has stayed up for `stableConnectionResetDelayMs`. A URL that accepts the
socket and then drops immediately therefore keeps accumulating failures and still rotates away —
which is the point. `SseServerEventsClient.kt:188` carries a comment saying so; a doc claiming a
reset on open is describing the hot-reconnect loop that guard exists to prevent.

> **Edge case — `urlFailureThreshold=1`**: Setting the threshold to 1 causes the client to switch
> URLs on every single failure. The reconnect loop still applies exponential backoff per attempt,
> so the rotation does not become a tight spin. Values below 1 are rejected at construction time
> by `require(urlFailureThreshold >= 1)`.

### Koin wiring

`SseServerEventsClient` is registered as a `single { ... }` in `CoreDi.kt` (the `coreModule`).
It receives the shared `OkHttpClient` and `ServerSelectionSyncCoordinator` from Koin. The
lifecycle observer is registered in `CoreApp.onCreate()` on the main thread, after `startKoin`
completes, using `ProcessLifecycleOwner.get().lifecycle.addObserver(sseClient)`.

### Required library

`okhttp-sse` (`com.squareup.okhttp3:okhttp-sse`) must be pinned to the same version ref as the
main `okhttp` dependency in `src/gradle/libs.versions.toml` to avoid classpath conflicts. Both
use `version.ref = "square-okhttp"`.

*Last verified against: `core/servers/SelectedCountryStore.kt`, `vpn/ServerAutoSwitcher.kt`, `vpn/OpenVpnService.kt`, `core/servers/ServerIdentity.kt` (2026-10-14).*
