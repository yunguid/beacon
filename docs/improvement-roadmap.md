# Beacon improvement roadmap

This roadmap ranks 26 improvements for Beacon from a full audit of `Sources/`, `Tests/`, `scripts/`, `Makefile`, `.github/workflows/ci.yml`, and `docs/`, combined with live CLI, speed-test, benchmark, and offscreen UI captures against `origin/integration` (`e2678e0`).

Items #1 through #8 were completed in the Stage 4 implementation sprint and verified in Stage 5. Items #9 through #26 capture larger architectural, diagnostic, UI, and packaging leaps for future iterations.

## Stage 4/5 verification highlights

- `make build` (universal `arm64` + `x86_64`) and `make app`: pass, 0 compiler warnings.
- `make test` (`swift test --no-parallel`): **853 / 853 tests across 91 suites pass in 95.48 s** (up from 807 tests in 89 suites in 99.41 s; +46 regression tests and 3.93 s faster despite the larger suite).
- `make test-build`: **9 / 9 Python build-script tests pass in 5.78 s** (up from 8 / 8).
- Micro-benchmarks (`arm64`, `-O`):
  - `BandwidthCounterReader.routeDump()`: **25.34 us -> 13.06 us** (1.94x faster, single syscall with persistent scratch buffer).
  - `HistoryPlot` `Equatable` check (24h model): **21.89 us -> 5.20 us** (4.21x faster per chart on hover and overview ticks).
  - `ConnectionCounts.parse` (2x120-row table): **302.01 us -> 241.71 us** (1.25x faster, plus quoted CSV and malformed-row resilience).
  - Speed test upload 8 x 4 MB buffer prep: **6.95 ms (33.5 MB allocs) -> 0.0011 ms (0 B fresh allocs)** (>6,300x faster via shared pre-filled slab).

## Summary table

| Rank | Area | Summary | Sprint status |
| --- | --- | --- | --- |
| #1 | Reliability | Prevent false 0% outage when IPv4 checks are unmeasured on IPv4-only networks; publish website/DNS failures immediately | Completed |
| #2 | Concurrency & Privacy | Eliminate `JSONSerialization` NaN crash, fix `HistoryLog` `JSONDecoder` data race with zero-copy reads, tighten `Beacon.log` to `0o600`, fix resource teardown | Completed |
| #3 | Probe Safety & Perf | Fix `ICMPPinger` ancillary bounds and `IPv6Pinger` zero-byte busy spin, bracket IPv6 `Host:`, use monotonic clock, reuse `DatagramReceiver` and `routeDump` buffers | Completed |
| #4 | Speed Test Perf & Reliability | Reuse shared random upload buffer, make idle latency warmup cancellable, wake loaded-latency monitor via semaphore, fix post-budget upload drain | Completed |
| #5 | State Machines | Fix negative battery router interval, preserve fresh gateway RTT, clear speed-test freeze on sleep/network change, fix fallback loss, stale Wi-Fi outage block, negative `newLoss` | Completed |
| #6 | UI Perf & Accessibility | Decouple `HistoryPlot` `Equatable` from `HistoryModel`, guard `HistoryLayout` zero-width division, add VoiceOver labels and occlusion pause to `StatusBarRenderer`, fix `MenuReadout` and `OverviewPane` wrapping | Completed |
| #7 | CLI, Privacy & Build | Add `--help`/`--version`/unknown-flag rejection, include Wi-Fi fields in `--sample` JSON, harden `Makefile` and scripts, sanitize test fixtures, remove `try! #require` | Completed |
| #8 | Lifecycle & Parsing | Fix `AppDelegate` teardown, Dock toggle with About panel, `KeepOpenMenuRow` keyboard highlight and hit target, `Notifier` sound/permission refresh, `ConnectionCounts` CSV parsing | Completed |
| #9 | Architecture | Epoch-cancellable structured probe engine for instant recovery on network/VPN/wake changes | Future |
| #10 | Background Cost | Zero-subprocess networking core (`NET_RT_DUMP2`, `SCNetworkInterfaceCopyAll`, `SCDynamicStore`, unified `HTTPFetch` fallback, shared `IPv6Pinger`) | Future |
| #11 | Battery | Unified adaptive wake budgeter, offline probe pause, and `CoreWLANSource` cache deduplication (720 to <=360 wakes/hr on battery) | Future |
| #12 | Storage | Indexed multi-resolution history store (SQLite WAL or rollup sidecars) with 30-day chart range | Future |
| #13 | Visualization | Zoomable/brushable History charts, click-event-to-jump, and dual-series Router vs Internet latency/loss overlay | Future |
| #14 | Telemetry | Per-stage DNS/TCP/TLS/TTFB waterfall telemetry and direct DNS resolver health fingerprinting | Future |
| #15 | Diagnostics | Hop-aware mini-traceroute (auto-calibrating `maxLocalHops`) and PMTUD black-hole detection | Future |
| #16 | Diagnostics | Bufferbloat, roam-handoff drop, VPN underlay vs overlay diagnostics, and persistent per-network baselines | Future |
| #17 | Local Router | Interface-bound local router ICMP (`IP_BOUND_IF`, `TTL=1`) and kernel ARP/NDP L2 probe replacing port-68 DHCP | Future |
| #18 | Speed Test | RFC 9097 / Apple Responsiveness (RPM) bufferbloat grading and upload reservation overshoot fix | Future |
| #19 | Traffic Inspector | Cross-window `ProcessAncestry` caching from `kinfo_proc`, PID-reuse-safe `HelperPIDs`, and in-window Apps & Connections tab | Future |
| #20 | Observability | One-click redacted ISP evidence export and versioned sorted-key `Codable` telemetry schema | Future |
| #21 | macOS UX | Native Settings window (`Cmd-,`), `SMAppService` Launch at Login, window menu parity, and notch rescue quick action | Future |
| #22 | Accessibility | VoiceOver Audio Graphs (`AXChartDescriptorRepresentable`) and keyboard timeline scrubbing | Future |
| #23 | Alerting | Priority alert queue (preventing `recovery` from shadowing `unstable`), monotonic outage durations, and per-network quiet rules | Future |
| #24 | Reliability | Zero-overlap `flock` Watchdog handoff, awake-only `systemUptime` hang detection, and single-thread `poll()` in `runProcess` | Future |
| #25 | Packaging | HIG-compliant macOS 26 App Icon, WidgetKit widget, App Intents/Shortcuts, and signed/notarized Homebrew Cask release pipeline | Future |
| #26 | Engineering Quality | Swift 6 strict concurrency mode, pure config DI, sub-15s virtual-clock test harness, and strict CI gates | Future |

---

## Rank-ordered improvements

### #1. Fix false 0% outage on IPv4-only networks and immediate failure publish

- Files: `Sources/Beacon/Monitoring/ipconnectivity.swift:28-33`, `Sources/Beacon/Monitoring/latency.swift:318-320`, `Sources/Beacon/Monitoring/livehealth.swift:144-150`, `Sources/Beacon/Monitoring/health.swift:318-322`, `Sources/Beacon/Monitoring/probestats.swift:17-20`.
- Problem: When `!hasIPv6Route()`, `checkInternet` records IPv6 checks as `.failed("no IPv6 route")` rather than `.unmeasured`. If IPv4 checks are simultaneously `.unmeasured` (Mac stall or helper launch failure), `IPWebsiteChecks.combined` returns `false` for every site, and `LiveHealthTracker.recordIPWeb` records a failed website round that triggers warnings or a 0% outage. In addition, `HealthDisplay.publish` only bypasses `displayInterval` when `internetReachable`, `ipv4Unavailable`, or `ipv6Reachable` changes, delaying `websitesFailing` and `dnsFailing` warnings up to 10 seconds. `ProbeStatsWindow.recordRouter` also lacks `finiteNonNeg(ms)` validation.
- Fix: Treat missing IPv6 route as `.unmeasured` (or keep `IPWebsiteChecks.combined` empty when IPv4 is `.unknown` and IPv6 failed only from no route), bypass `displayInterval` when `websitesFailing` or `dnsFailing` changes, and guard `recordRouter` with `finiteNonNeg(ms)`.

### #2. Fix `JSONSerialization` crash, `HistoryLog` data race, `Beacon.log` permissions, and resource leaks

- Files: `Sources/Beacon/Support/statsevents.swift:5-26, 38-107`, `Sources/Beacon/Support/historystore.swift:49, 144, 173-185, 222-236`, `Sources/Beacon/Support/statslog.swift:41-75, 184-193`, `Sources/Beacon/Support/diaglog.swift:41, 86-98, 147`, `Sources/Beacon/Support/powermonitor.swift:25-39`, `Sources/Beacon/Support/watchdog.swift:48-61`, `Sources/Beacon/Support/probelog.swift:52-76`.
- Problem: `jsonLine` passes unvalidated `Double` values to `JSONSerialization.data(withJSONObject:)`, where any NaN or Infinity raises an uncatchable Objective-C `NSInvalidArgumentException`. `HistoryLog` shares one non-Sendable `JSONDecoder` across caller threads (`forEachLine`) and `HistoryLog.queue` (`write` -> `newestInFile`), and copies every JSONL line via `Data(line)` (tens of thousands of heap allocations per query). `HistoryStore.record` allows `.infinity` in `seconds`. `StatsLogReader.init?` ignores `lseek` returning `-1`, and `StatsLog.append([])` performs unnecessary disk I/O. `Beacon.log` records SSIDs and router IPs with mode `0o644` instead of `0o600`, leaks its file descriptor without `deinit`, and throttles on wall-clock `Date()`. `PowerMonitor.deinit` removes its run-loop source without calling `CFRunLoopSourceInvalidate`, and `Watchdog` has no `deinit` to cancel its timer. `ProbeLog.record` formats messages eagerly and runs O(N) `removeAll` on every healthy probe.
- Fix: Sanitize non-finite numbers and check `JSONSerialization.isValidJSONObject` in `jsonLine`. Use thread-local/per-call `JSONDecoder` and zero-copy `Data(bytesNoCopy:deallocator:.none)` in `HistoryLog`, plus guard `point.seconds.isFinite`. Check `lseek >= 0` in `StatsLogReader` and short-circuit `StatsLog.append([])`. Create `Beacon.log` with `0o600`, close `fd` in `DiagLog.deinit`, switch throttle to monotonic `BandwidthClock.now()`, invalidate `CFRunLoopSource` in `PowerMonitor.deinit`, cancel timer in `Watchdog.deinit` and `start()`, and use an index-tracked queue with lazy message formatting in `ProbeLog`.

### #3. Fix low-level probe safety (`ICMPPinger`, `IPv6Pinger`, `HTTPRequest`) and hot-path allocations

- Files: `Sources/Beacon/Monitoring/icmp.swift:218-231, 283-303`, `Sources/Beacon/Monitoring/icmp6.swift:20, 58-72`, `Sources/Beacon/Monitoring/httpmessage.swift:50-65, 388`, `Sources/Beacon/Monitoring/latency.swift:324-326, 366, 481, 656-673`, `Sources/Beacon/Monitoring/bandwidth.swift:83-98`.
- Problem: `ICMPPinger.timestamp` checks `<= control.count` instead of `<= min(length, control.count)` and skips verifying `len >= headerSize + MemoryLayout<timeval>.size`, allowing out-of-bounds reads on truncated ancillary data. `DatagramReceiver.read` allocates 2304 bytes on every incoming ICMP packet and trailing `EAGAIN` wake. `IPv6Pinger.ping` busy-spins at 100% CPU when `recvmsg` returns `0` and omits `SO_NOSIGPIPE` and `finiteNonNeg`. `HTTPRequest` omits brackets around IPv6 literal hosts in the `Host:` header. `hasIPv6Route()` and `canOpenSocket()` open sockets without `FD_CLOEXEC`. `httpTrace` and `checkInternet` time durations with wall-clock `Date()` instead of monotonic `BandwidthClock.now()`. `BandwidthCounterReader.routeDump()` issues two `sysctl` calls and allocates two buffers on every tick.
- Fix: Bound `ICMPPinger.timestamp` to `min(length, control.count)` with full size checks. Reuse scratch buffers on `DatagramReceiver`'s serial queue and a locked persistent buffer in `BandwidthCounterReader.routeDump()`. Break on `recvmsg == 0` and apply `SO_NOSIGPIPE` + `finiteNonNeg` in `IPv6Pinger` / `Latency.ping`. Bracket IPv6 hosts in `HTTPRequest`, set `FD_CLOEXEC` on helper sockets, and switch `httpTrace`/`checkInternet` elapsed timings to `BandwidthClock.now()`.

### #4. Eliminate Speed Test 64 MB upload CSPRNG churn, hung-final-request stall, and uncancellable warmup

- Files: `Sources/Beacon/Monitoring/speedtransport.swift:66-71, 139-145`, `Sources/Beacon/Monitoring/speedtest.swift:136-139, 395-404, 501-505, 525-532, 568-570`.
- Problem: Every upload request in `URLSessionSpeedTransport` allocates a fresh up-to-8 MB `Data` and fills it with `arc4random_buf` inside the measured request timer (up to 64 MB of allocations per 8-stream wave). `SpeedTest.idleLatency` skips cancellation checks during its 6-second warmup probe and never cancels the transport. The loaded-latency loop sleeps 400 ms with `Thread.sleep`, delaying phase teardown by up to 0.8 seconds per test. After budget exhaustion, a stalled trailing upload request keeps `meter.complete(at: t) < t` until `stallTimeout` (8 s) fires and marks the finished upload as failed instead of draining cleanly.
- Fix: Pre-allocate one shared 9 MB incompressible random buffer and slice random offsets for upload bodies. Check `control.isCancelled` in `idleLatency` warmup and wire cancellation cleanly. Replace `Thread.sleep` in loaded-latency polling with a semaphore signalled on stop. Allow `drainTimeout` after budget exhaustion to conclude upload phases cleanly when bytes have already been measured.

### #5. Fix `LiveProbes`, `ConnectionWatch`, and `FaultFinder` state-machine edge cases

- Files: `Sources/Beacon/Monitoring/liveprobes.swift:240-252`, `Sources/Beacon/Monitoring/connectionwatch.swift:62, 82-85, 93-107, 134, 158-174, 262-265`, `Sources/Beacon/Monitoring/faultfinder.swift:283-343`.
- Problem: On battery (`pace = 10s`), `slack = pace * wake.earlyShare = 1.5s` makes `localConfirmationInterval - slack = -0.5s`, firing `router.start` on every wake. A single lost or unmeasured router ICMP probe wipes `self.gateway = nil`, defeating `gatewayFreshFor`. `ConnectionWatch` never clears `testStarted` in `sleep()`, `wake()`, or `networkChanged()`, freezing updates after a speed test if no website check arrives. Successful HTTPS fallback omits `loss: 0`, so one failed fallback averages to 100% bucket loss. `ConnectionWatch` passes raw `wifi?.at` instead of `reading?.at` to `OutageLog.open`, allowing a stalled CoreWLAN read to permanently block `.offline` outage recording. `OutageLog.Checks.forget(until:)` does not clear `backAt`. `DiagnosisTracker.newLoss` is unclamped and can go negative, masking genuine new loss.
- Fix: Clamp router lane interval slack proportionally (`min(slack, interval * wake.earlyShare)`), retain fresh `gateway` RTT until `gatewayFreshFor` expires, clear `testStarted` on sleep/wake/network change, record `loss: 0` on successful HTTPS fallback, pass `reading?.at` to `OutageLog.open`, clear `backAt` in `forget(until:)`, and clamp `newLoss = max(0, newLoss + lost)`.

### #6. Optimize `HistoryWindow` hover diffing and fix `StatusBarRenderer`, `MenuReadout`, and `OverviewPane` UI/accessibility

- Files: `Sources/Beacon/UI/historywindow.swift:200-210, 361-365, 515`, `Sources/Beacon/UI/historymodel.swift:505-524, 594-597`, `Sources/Beacon/UI/statusbar.swift:115, 124-127, 166-199`, `Sources/Beacon/UI/menureadout.swift:85, 183, 229-232`, `Sources/Beacon/UI/overview.swift:24-72`.
- Problem: `HistoryPlot` holds the full `HistoryModel`, triggering deep array comparisons across thousands of vertices, buckets, and rows on every 60-120 Hz hover move and overview tick. `HistoryLayout.place(ofX:inWidth:)` divides by a negative width when `width <= 120`, returning bogus hover positions on initial layout. `HistoryModel.summary` can divide by zero or negative `measurable` when `interval.duration <= 2 * allowance`. `StatusBarRenderer` leaves the status button completely unlabeled for VoiceOver in `.health` and `.throughput` modes, runs its 12 FPS spinner with `tolerance == 0` even when occluded, and re-measures strings inside the `NSImage` drawing closure. `MenuReadout.health` corrupts internal commas via `.replacingOccurrences(of: ", ", with: " · ")`. Visual inspection of `OverviewPane` showed ugly mid-token line breaks (`SNR 40` / `dB`, `Wi-` / `Fi 6`) inside the Wi-Fi tile.
- Fix: Pass a lean `Equatable` plot snapshot (`interval`, `ticks`, `shades`, `markers`, `metric`, `height`) to `HistoryPlot`. Guard `plotWidth > 0` in `HistoryLayout.place` and `measurable > 0` in `HistoryModel.summary`. Add descriptive VoiceOver labels in all `StatusBarRenderer` styles, add timer tolerance and occlusion pause to the spinner, and precompute slot text widths outside the draw closure. Join `MenuReadout.health` parts directly with `" · "`. Apply non-breaking spaces/hyphens for units and `Wi-Fi` inside `OverviewPane` tile text. Remove the stale `HistoryWindow` comment.

### #7. Upgrade CLI ergonomics, `--sample` JSON completeness, public privacy hygiene, and build/script hardening

- Files: `Sources/Beacon/App/CLI.swift`, `Sources/Beacon/App/main.swift`, `Makefile:69, 116`, `scripts/prepare-swift-build.py:37-45, 67-76`, `scripts/launch-check.sh:4-26`, `Tests/BeaconTests/CLITests.swift`, `Tests/BeaconTests/ProcessTests.swift:184-224`, `Tests/BeaconTests/HealthTests.swift`, `docs/USER-GUIDE.md`, `docs/DEVELOPMENT.md`, `docs/LOGS.md`.
- Problem: `CLI` lacks `--help`/`-h` and `--version`, silently opens the GUI on unknown flags, omits CoreWLAN fields (`rssi`, `noise`, `tx_rate_mbps`, `channel`) from `--sample` JSON despite just querying them, prints `method:` on every `--local-sample` probe, and buffers `--speedtest` progress when piped. `Makefile` leaks live network info to `/tmp/beacon_check.txt` without cleanup and breaks offline local self-signed builds (`SIGN_ID=beacon-selfsign`) by passing `--timestamp` unconditionally. `prepare-swift-build.py` leaves orphaned `.o`/`.swiftdeps` after renames/deletes. `launch-check.sh` omits `set -e` and sleeps 60 seconds after a launch crash. `ProcessTests.swift` contains a real-looking SSID and router address, and 12 test assertions use `try! #require(...)`. Docs drift on `Beacon.log` mode, heartbeat fields, "Icon only" style name, and sound notifications.
- Fix: Add `--help`, `-h`, `--version`, and unknown-flag error handling to `CLI`; merge fetched `WiFiReading` into `Identity` before `buildSampleJSON`; flush `--speedtest` progress; print `method:` only on change in `--local-sample`. Use `mktemp` + cleanup in `make check`, apply `--timestamp` only for non-local/Developer ID signing (or `CODESIGN_TIMESTAMP`), prune stale objects in `prepare-swift-build.py`, fail fast in `launch-check.sh` when Beacon exits, replace `try! #require` with `try #require`, sanitize `ProcessTests.swift` fixtures to RFC 5737 / invented names, and reconcile doc drift.

### #8. Fix `AppDelegate` teardown, `KeepOpenMenuRow` accessibility, `Notifier` sound/refresh, and `ConnectionCounts` CSV parsing

- Files: `Sources/Beacon/App/beacon.swift:256-269, 296-334`, `Sources/Beacon/App/appwindow.swift:23, 51-92`, `Sources/Beacon/App/appmenu.swift`, `Sources/Beacon/App/speedtestmenu.swift:22-28`, `Sources/Beacon/UI/keepopenmenuitem.swift:69, 110-129`, `Sources/Beacon/UI/notifier.swift:28, 46, 81`, `Sources/Beacon/Monitoring/connections.swift:41-77`.
- Problem: `applicationWillTerminate` does not cancel `speedControl`, stop `clock`/`watchdog`/`termSource`, end `napGuard`, or remove observers. `toggleDock` ignores non-history titled windows (such as the About panel), `aWindowCloses` captures `self` strongly and never removes its observer, and `makeMainMenu()` omits `Edit` and `NSApp.windowsMenu`. `startPathMonitor()` posts two separate main-queue dispatches and runs `updateTitle()` even when the path summary is unchanged. Clicking "Cancel speed test" leaves the button enabled while displaying "Cancelling...". `KeepOpenMenuRow` never highlights on keyboard/VoiceOver focus and leaves dead click margins around the highlight pill. `Notifier` requests `.sound` authorization despite silent alerts and does not refresh permission when the app becomes active. `ConnectionCounts.parse` drops quoted CSV process names, hardcodes column positions, re-scans `columns.firstIndex(of:)` on every socket row, and fails the whole table on one malformed row.
- Fix: Clean up `applicationWillTerminate` and observer tokens; check all visible titled windows in `toggleDock`; add standard `Edit` menu and `NSApp.windowsMenu`; coalesce `startPathMonitor()` and skip no-op `updateTitle()`; disable the speed-test button while cancelling; wire `menu(_:willHighlight:)` to refresh `KeepOpenMenuRow` and expand its click target; request `[.alert]` only in `Notifier` and refresh permissions on `NSApplication.didBecomeActiveNotification`; parse quoted CSV labels, hoist header column indices, and skip isolated malformed rows in `ConnectionCounts.parse`.

---

### #9. Epoch-cancellable structured probe engine

- Files: `Sources/Beacon/Monitoring/liveprobes.swift:227-405`, `httpfetch.swift`, `icmp.swift`, `icmp6.swift`, `localprobe.swift`.
- Opportunity: On network switch, VPN toggle, or wake, `ProbeLane.resetSchedule()` leaves `busy = true` and `wanBusy` occupied until dead-network timeouts expire (8 to 15 seconds), and `staggeredChecks` orphans stalled website fetches past 2 seconds while freeing the lane.
- Vision: Replace fire-and-forget GCD closures with cancellable per-epoch operations (`NWConnection.cancel`, ICMP waiter abort, `URLSessionTask.cancel`, helper kill) so new networks begin measuring in milliseconds with zero overlapping rounds.

### #10. Zero-subprocess networking core

- Files: `Sources/Beacon/Monitoring/identity.swift:109-235`, `localhealth.swift:122-126`, `latency.swift:609-676`, `icmp6.swift:19-72`, `httpmessage.swift:346-441`.
- Opportunity: `RouteCache.defaultRoutes()` already fetches `NET_RT_DUMP2` via `sysctl` yet discards it and spawns `/sbin/route` and `/usr/sbin/netstat`; `networksetup` spawns every 15 seconds for virtual interfaces; IPv6 HTTPS fallback spawns `/usr/bin/curl` every 3 seconds; IPv4 fallback reuses a shared `URLSession` that violates fresh-connection/no-proxy rules; `CFNetworkCopySystemProxySettings()` blocks `beacon.http` via synchronous XPC on every fetch.
- Vision: Parse routes/gateways directly from `NET_RT_DUMP2`, enumerate hardware ports via `SCNetworkInterfaceCopyAll()`, cache proxy config via `SCDynamicStore` change notifications, unify IPv4 and IPv6 HTTPS fallback onto `HTTPFetch`, and move `IPv6Pinger` to a shared non-blocking `DispatchSourceRead` socket.

### #11. Unified adaptive wake budgeter and offline probe pause

- Files: `Sources/Beacon/Shared/ActivityLevel.swift:31-32`, `Support/wakeschedule.swift`, `Monitoring/liveprobes.swift:235-365`, `Monitoring/wifisource.swift:133-250`, `Support/historystore.swift:150-220`.
- Opportunity: Full WAN, website, portal, and fallback probing keeps running even when `offline == true`. `WiFiMonitor` (`nil` key) and `identity.swift` (`"en0"` key) populate separate `CoreWLANSource` caches, causing 5 to 10 redundant synchronous `airportd` XPC calls every 15 seconds. On battery with the menu closed, `tick: 5, wifi: 5` causes 720 wakes/hr and 3,600 CoreWLAN calls/hr despite CoreWLAN push events.
- Vision: Pause WAN/web/portal probes when offline, normalize `CoreWLANSource` cache keys by interface name, gate router dispatch on `LocalProbeSession.nextDue`, align idle battery wakes to 10 seconds with explicit timer leeway, and cut battery wakes by 50% or more.

### #12. Indexed multi-resolution history store (SQLite WAL or rollup sidecars) and 30-day view

- Files: `Sources/Beacon/Support/historystore.swift`, `historyaccumulator.swift`, `UI/historymodel.swift`.
- Opportunity: Seven-day queries scan up to 24 MB of raw JSONL linearly (~200 to 350 ms and ~14 MB peak RAM), and `HistoryStore` already keeps 30 days on disk that the UI never exposes.
- Vision: Back history with native `libsqlite3` in WAL mode (or pre-aggregated 5-minute/30-minute sidecar rollups) for sub-10 ms 7-day and 30-day queries under 2 MB RAM, crash-safe transactions, cross-process locking, and a "Last 30 days" range option.

### #13. Zoomable/brushable History charts, click-event-to-jump, and Router vs Internet overlay

- Files: `Sources/Beacon/UI/historywindow.swift`, `UI/historymodel.swift`, `Shared/History.swift`.
- Opportunity: In day and week views, brief outages and roam spikes compress into narrow slivers, and users cannot compare router RTT/loss directly against internet RTT/loss on the same timeline.
- Vision: Support drag-to-zoom brushing down to 15-second raw buckets, click-any-event-row to highlight and center across all charts, and optionally store router RTT/loss in `HistoryPoint` (backward compatible) for a dual-series Router vs Internet overlay.

### #14. Per-stage HTTP/TLS/DNS waterfall telemetry and direct DNS resolver health fingerprinting

- Files: `Sources/Beacon/Monitoring/httpfetch.swift:25-56, 112`, `httpmessage.swift`, `latency.swift`, `faultfinder.swift`.
- Opportunity: `httpfetch.swift:112` already requests `NWConnection.requestEstablishmentReport` yet discards DNS/TCP/TLS timing splits, and `HTTPFetch.nameResolves` blocks up to 1 second on `NXDOMAIN` and misclassifies queue stalls as DNS failures.
- Vision: Extract DNS lookup, TCP SYN-ACK, TLS handshake, and TTFB timings as first-class telemetry, and add lightweight direct UDP/DoH probes against the system resolver and public resolvers to pinpoint slow/hijacked local DNS before full failure.

### #15. Hop-aware mini-traceroute and Path MTU (PMTUD) black-hole detection

- Files: `Sources/Beacon/Monitoring/icmp.swift`, `icmp6.swift`, `latency.swift:517-528`, `faultfinder.swift`.
- Opportunity: Fixed `maxLocalHops = 3` falsely rejects real replies on direct-peered fiber ISPs where anycast DNS sits 2 to 3 hops away, and VPN/PPPoE MTU black holes pass small pings at 100% while hanging large TLS handshakes.
- Vision: Trigger bounded 1-to-6 hop TTL probes on sustained WAN degradation or `.onPath` rejection (identifying modem/ISP hop 2 vs peering issues and auto-calibrating `maxLocalHops`), plus DF-bit MTU probes (1280 B vs 1472 B) when pings work and HTTPS stalls.

### #16. Bufferbloat, roam-handoff drop, VPN split diagnostics, and persistent per-network baselines

- Files: `Sources/Beacon/Monitoring/faultfinder.swift:283-318`, `connectionwatch.swift`, `bandwidth.swift`, `wifimonitor.swift`.
- Opportunity: `DiagnosisTracker.ownLoss` persists across network/router switches (up to 12+ minutes of stale distrust on a new router), and switching Wi-Fi A to B within 30 seconds bleeds diagnostic state. Beacon also cannot yet distinguish self-inflicted upload/download saturation (bufferbloat) or VPN tunnel drops from ISP faults.
- Vision: Correlate `BandwidthTracker` saturation with latency spikes to diagnose bufferbloat, link `RoamEvent` timestamps with short loss bursts to diagnose roam handoff drops, separate VPN tunnel health from underlay reachability, and persist per-network `ownLoss`/protocol/baseline fingerprints.

### #17. Interface-bound local router ICMP and kernel ARP/NDP L2 probe

- Files: `Sources/Beacon/Monitoring/localprobe.swift:175, 247-257, 329-333`, `icmp.swift`, `icmp6.swift`.
- Opportunity: Router `.icmp` delegates to `Latency.ping` without `IP_BOUND_IF`/`IPV6_BOUND_IF` or `TTL=1`, so full-tunnel VPNs can route it off-link; `.dhcp` binds privileged UDP port 68 and cannot succeed unprivileged; `LocalProtocols.tcp` treats `ECONNRESET` as `.unmeasured` instead of `.reply`.
- Vision: Bind router ICMP probes to the physical interface with hop limit 1, replace non-functional port-68 DHCP with kernel ARP/NDP (`RTF_LLINFO`) L2 reachability verification, and treat TCP `ECONNRESET` from the router as a live reply.

### #18. RFC 9097 / Apple Responsiveness (RPM) bufferbloat grading in Speed Tests

- Files: `Sources/Beacon/Monitoring/speedtest.swift:127, 157, 186, 562`, `speedtransport.swift`, `App/speedtestmenu.swift`.
- Opportunity: `confirmUpload` anchors `firstByteAt` to first completion (`end`) instead of transfer start, causing `tryExtend()` on 8-stream uplinks to overshoot budget expansion and blanking live upload rate while peer streams run. Loaded latency reports only one median value.
- Vision: Anchor upload progress and budget extension to true transfer start/completion, stream live byte counters during uploads, and report idle, download-loaded, and upload-loaded p50/p95 RTT plus Apple RPM and an A-to-F bufferbloat grade.

### #19. Low-overhead `ProcessAncestry` caching, PID-reuse-safe `HelperPIDs`, and in-window Apps & Connections inspector

- Files: `Sources/Beacon/Monitoring/processattribution.swift:57-108`, `appbandwidth.swift:204-208, 309-374, 481-489`, `connections.swift`, `UI/overview.swift`, `UI/historywindow.swift`.
- Opportunity: `ProcessAncestry` resets every 10 seconds (running 1,500 to 2,400 syscalls per window), `signatures[pid]` caches before `proc_pidinfo` succeeds, `HelperPIDs` ignores PID reuse for 600 seconds, and `AppBandwidthMonitor` splits `nettop` output twice while discarding `ConnectionDisplay` from the UI.
- Vision: Extract `ppid` and start timestamp directly from `kinfo_proc` (cutting syscalls in half), cache `(pid, startTime)` across windows, record `(pid, startTime)` in `HelperPIDs`, parse `nettop` in one pass, fix `AppBandwidthMonitor.requestTermination` thread safety, and add an on-demand Apps & Connections tab in the main window.

### #20. One-click redacted ISP evidence export and versioned `Codable` telemetry schema

- Files: `Sources/Beacon/Support/statsevents.swift`, `diaglog.swift`, `UI/historywindow.swift`, `UI/overview.swift`.
- Opportunity: Users reporting recurring outages to an ISP or IT team must manually screenshot charts and scrub SSIDs, BSSIDs, and local IPs from JSONL logs. `statsevents.swift` logs 15-second-stale `Identity` Wi-Fi fields with unsorted keys and omits `band`, `standard`, `diagnosis.location`, `activity_level`, and `on_battery`.
- Vision: Add a "Copy/Export Redacted Report" action generating a clean Markdown/PNG/JSONL packet with automatic PII redaction, and migrate stats logs to versioned sorted-key `Codable` structs with live `WiFiMonitor` and power context.

### #21. Native macOS Settings window, `SMAppService` Launch at Login, window menu parity, and notch rescue

- Files: `Sources/Beacon/UI/overview.swift`, `App/appwindow.swift`, `App/appmenu.swift`, `UI/statusbar.swift`.
- Opportunity: When a notched Mac hides the menu bar item, `OverviewPane` still lacks `alertsBlocked`, `reconnects`, speed-budget tooltips, and a one-click action to switch to "Icon only", and its `Menu` button pops up at `NSEvent.mouseLocation` rather than anchored to the button.
- Vision: Anchor the `Menu` button popover, surface alerts-blocked/reconnect status and a one-click "Switch to Icon only" button in the `iconHasNoRoom` banner, refine `MenuBarPlace.hasNoRoom` for non-notched/auto-hidden menu bars, and add a native `Cmd-,` Settings window with `SMAppService.mainApp` Launch at Login and a permission health checklist.

### #22. VoiceOver Audio Graphs and full keyboard timeline scrubbing

- Files: `Sources/Beacon/UI/historywindow.swift:210-232, 360-448`, `UI/historymodel.swift`.
- Opportunity: Each Swift Chart currently exposes up to 1,000 raw `LineMark` VoiceOver elements while `HistoryPointer` overlays the charts, making timeline exploration noisy for assistive technology and unreachable by keyboard.
- Vision: Implement `AXChartDescriptorRepresentable` with macOS Audio Graphs on all three charts, move hover tracking out of assistive hit-testing, replace `8 * maxCount` event time-column estimation with SwiftUI `Grid`, and add arrow-key timeline scrubbing.

### #23. Priority alert queue, incident digests, and monotonic outage durations

- Files: `Sources/Beacon/Monitoring/alertpolicy.swift:68, 256-301, 390-416`, `App/appmenu.swift:210-214`, `Monitoring/connectionwatch.swift:126-132`.
- Opportunity: `dueAlert` returns only one alert, so simultaneous `recovery` permanently drops an `unstable` warning; `failingFor` uses unclamped wall-clock time; `weak.handled` never decays after switching to Ethernet; and `Location == .notDetermined` permanently blocks Notification permission prompts.
- Vision: Introduce a coalesced priority alert queue (including combined recovery + instability messaging), track outage durations on a monotonic clock, decay `weakFor` off Wi-Fi, decouple Notification prompts from disabled Location Services, and add per-network quiet rules.

### #24. Zero-overlap Watchdog handoff, awake-only hang detection, and single-thread `poll()` process runner

- Files: `Sources/Beacon/Support/watchdog.swift:31-132`, `Support/process.swift:71-174`, `Support/historystore.swift`, `Support/diaglog.swift`.
- Opportunity: `Watchdog` uses wall-clock-like `BandwidthClock.now()` (including sleep), risking false hang relaunches across back-to-back short sleeps; relaunch via `open -n` overlaps up to 10 seconds with the dying process without `flock` on logs/history; and `runProcess` spawns two GCD threads per helper, polls `Date()` every 20 ms on termination, and buffers unbounded stdout/stderr before truncating.
- Vision: Measure hang and uptime intervals with `ProcessInfo.processInfo.systemUptime`, coordinate log/history access with `flock` and flush-before-relaunch handoff (plus a low-FD `posix_spawn` fallback), and rewrite `runProcess` pipe draining using single-thread `poll()` with hard byte caps and semaphore-based exit waits.

### #25. HIG-compliant macOS 26 App Icon, WidgetKit, App Intents, and automated release pipeline

- Files: `scripts/generate-icon.swift:9-68`, `.github/workflows/ci.yml`, `Makefile:126-139`.
- Opportunity: `generate-icon.swift` uses deprecated `lockFocus()` (outputting 2048x2048 on 2x Macs) with 2% inset instead of the ~10% macOS Dock squircle padding, making the Dock icon appear oversized. Releases are manual and unsigned/unnotarized.
- Vision: Render 1x explicit `NSBitmapImageRep` icons with HIG squircle margins and macOS 26 dark/tinted layers, add a WidgetKit desktop widget reading `history.jsonl` and App Intents ("Check Connection Health", "Run Speed Test"), and ship a GitHub Actions release workflow with universal signing, notarization, SHA-256 verification, and Homebrew Cask publishing.

### #26. Swift 6 strict concurrency, pure DI config, sub-15s virtual-clock test harness, and strict CI gates

- Files: `Package.swift`, `Sources/Beacon/Support/Configuration.swift`, `Tests/BeaconTests/SpeedTestTests.swift`, `.github/workflows/ci.yml`, `docs/*`.
- Opportunity: `Package.swift` stays on `swift-tools-version:5.9` with 27 `@unchecked Sendable` conformances and 5 `nonisolated(unsafe)` statics; several engines read global `Configuration.*`; `make test` takes ~99 seconds largely because `SpeedEngineTests` sleeps on real wall time (52 seconds); CI skips `push` triggers, universal `make app`, CLT `make test`, and `-warnings-as-errors`.
- Vision: Adopt Swift 6 language mode with `OSAllocatedUnfairLock`/actors and `Sendable` injected configs, virtualize the clock in `SpeedTestTests` and remove fixed sleeps to cut `make test` under 15 seconds, and enable strict CI gates (`-warnings-as-errors`, universal build, CLT test verification, `ruff`/`shellcheck`).
