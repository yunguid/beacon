# Beacon Stage 2 baseline experience and audit evidence

Date: 2026-12-25
Base commit: `e2678e0` (`origin/integration`, 121 commits ahead of upstream `origin/main` at `c6a9bd0`)
Environment: macOS 26.5 (arm64), Swift 6.3.3

All live local network identifiers (SSID, BSSID, router IP, and host paths) are redacted to comply with public repository hygiene rules in `AGENTS.md`.

## 1. Build and automated test baseline

| Check | Result | Time | Warnings |
| --- | --- | --- | --- |
| `make build` (universal `arm64` + `x86_64`) | Pass | ~20 s | 0 |
| `make test-build` (`scripts/tests`) | 8 / 8 pass | 5.81 s | 0 |
| `make test` (`swift test --no-parallel`) | 807 / 807 pass (89 suites) | 99.41 s (1m57s total) | 0 |
| Static suppression scan (`swiftlint:disable`, `#warning`, `TODO`, `FIXME`, `HACK`) | 0 matches | <1 s | 0 |

Slowest tests in baseline `make test`:
- `SpeedEngineTests` consumes 51.97 s (~52% of the entire suite) because it waits on real wall-clock timers and sleeps (`slowHighLatencyLinkIsMeasuredWithinTheDeadline` 8.25 s, `uploadDoesNotDependOnWhereItsLastRequestsEnd` 6.27 s, `loadedLatencyIsMeasuredDuringTransfer` 4.84 s, `measuresSteadyLinkAccuratelyAndStopsEarly` 4.69 s, `phaseEndsWhenOnlyAHangingRequestIsLeft` 4.57 s).
- `12` calls in `HealthTests.swift` and `SpeedTestTests.swift` use `try! #require(...)` instead of `try #require(...)` in throwing tests.
- `ProcessTests.swift` uses a real-looking SSID string and router address instead of invented RFC 5737 test values.

## 2. Live CLI experience (`--sample` and `--speedtest --low-data`)

### `--sample` redacted transcript

```text
latency_ms=7.9 down_Bps=136848 up_Bps=5344236 type=wifi network="Wi-Fi"
probe: 1.1.1.1=9.4ms/h5 208.67.222.222=7.9ms/h5 8.8.8.8=11.6ms/h9 9.9.9.9=11.5ms/h7 google.com=9.9ms/h10 www.fastly.com=ok(0.11s) www.google.com=ok(0.24s) portal=internet gateway_method=icmp gw=- gateway=unmeasured(skipped) captive=false published=7.9ms/icmp internet=reachable
wifi: Excellent, -45 dBm, noise -97 dBm, SNR 52 dB, 400 Mbps link rate, Channel 149, 40 MHz, 5 GHz, Wi-Fi 5
{"ts":"2026-12-25T05:21:11Z","event":"sample","if":"en0","type":"wifi","network":"Wi-Fi","router":"<redacted>","lat_ms":7.924,"lat_src":"icmp","loss":0,"internet_reachable":true,"captive":false,"rssi":null,"noise":null,"tx_rate_mbps":null,"channel":null,"bssid":null}
```

Key live findings from `--sample`:
1. The human-readable `wifi:` line reports `-45 dBm`, `noise -97 dBm`, `400 Mbps`, and `Channel 149`, yet the JSON line emitted immediately afterward sets `"rssi":null`, `"noise":null`, `"tx_rate_mbps":null`, and `"channel":null`. `CLI.sample()` builds the JSON before querying CoreWLAN and discards the `WiFiReading` after formatting text.
2. `CLI` has no `--help`, `-h`, or `--version` flags. Passing `--help` or a mistyped flag like `--speed-test` silently launches the macOS GUI app.
3. `Makefile`'s `make check` target writes live unredacted network output to `/tmp/beacon_check.txt` without cleanup.

### `--speedtest --low-data` transcript

```text
measuring latency
download starting
download 164.7 Mbps
download 48.7 Mbps
...
download 10.2 Mbps
download 2.9 Mbps
download 0.0 Mbps
upload starting
upload 112.6 Mbps
upload 130.8 Mbps
upload 61.0 Mbps
Last test: 70↓ / ≥143↑ Mbps · 31ms, 27ms loaded
Download: 70 Mbps over 4 connections, 4.9 MB in 2s, latency 27ms under load
Upload: ≥143 Mbps over 8 connections, 3.0 MB in 1s (data limit reached before the full rate)
Idle latency: 31ms
Data used: up to 8.0 of 8 MB (Low Data Mode) · speed.cloudflare.com
```

Key live findings from `--speedtest --low-data`:
1. Live download progress decays to `2.9 Mbps` and `0.0 Mbps` at the tail of the download phase while waiting for the final stream to settle after budget spend.
2. Each upload request allocates a fresh buffer (up to 8 MB) and fills it with `arc4random_buf` inside the measured request window. Across 8 concurrent upload streams, that creates up to 64 MB of heap churn and CSPRNG CPU work per wave.

## 3. Offscreen visual UI inspection

All UI views were rendered offscreen via `NSHostingView` and `MenuReadoutView` (with `NSApp.setActivationPolicy(.prohibited)` and synthetic `SampleHistory` data, leaving active macOS windows untouched) and inspected visually:

1. `OverviewPane` (light and dark modes, 760x1060):
   - In the narrow adaptive Wi-Fi tile column, lines break mid-token: `SNR 40` / `dB` and `Wi-` / `Fi 6`.
   - Status colors (amber warning on `64%` Internet health and `Internet trouble` diagnosis in both light and dark modes) have strong contrast and clear visual hierarchy.
   - The `iconHasNoRoom` banner renders cleanly below the tiles when the menu bar is full.
2. `HistoryView` Swift Charts (Last hour light mode, Last day dark mode):
   - All three charts (`Signal (dBm)`, `Latency (ms)`, `Packet loss (%)`) align vertically across a shared time axis, with clear red outage bands, top bars, and roam vertical rules.
   - `HistoryPlot` conforms to `Equatable`, yet holds the entire `HistoryModel` (all metrics, buckets, outages, rows). Every hover frame (60 to 120 Hz) and overview tick deep-compares the full model across all three charts.
3. `MenuReadoutView` (light and dark modes, 358 pt wide):
   - Multi-item diagnosis evidence wraps cleanly per clause, with crisp tabular alignment on Health, Router, Wi-Fi, Traffic, Peak, and Speed test rows.
   - `MenuReadout.health` joins `parts` with `", "` and then replaces every `", "` with `" · "`, which corrupts internal commas inside any part.

## 4. Baseline micro-benchmarks (arm64, `-O`)

| Benchmark | Baseline result | Target bottleneck |
| --- | --- | --- |
| `BandwidthCounterReader.routeDump()` (500 iters) | 25.34 us/call (2 syscalls + 11.3 KB alloc/copy) | Persistent scratch buffer reuse |
| `HistoryModel` full equality (2000 iters, 24h day model) | 21.89 us/cmp (x3 charts per hover frame) | Narrow `HistoryPlot` equatable input |
| `ConnectionCounts.parse` (200 iters, 2x120-row table) | 302.01 us/parse | Hoisted header indices + quoted CSV support |
| Upload 8 x 4 MB `arc4random_buf` generation | 6.95 ms + 33.5 MB allocs per wave | Shared pre-filled incompressible upload slab |
