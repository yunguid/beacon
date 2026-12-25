# Beacon Stage 5 post-sprint verification evidence

Date: 2026-12-25
Sprint scope: Roadmap Items #1 through #8 (rebased on `origin/integration` `e2678e0`)

All live local network identifiers (SSID, BSSID, router IP, and host paths) are redacted.

## 1. Build, test, and suppression gate results

| Check | Before (`e2678e0`) | After (Stage 4/5) | Delta |
| --- | --- | --- | --- |
| `make build` (`arm64` + `x86_64`) | Pass (0 warnings) | Pass (0 warnings) | Clean |
| `make app` (`Beacon.app` bundle + codesign) | Pass | Pass | Offline self-sign supported |
| `make test` (`swift test --no-parallel`) | 807 tests / 89 suites / 99.41 s | 853 tests / 91 suites / 95.48 s | +46 tests, +2 suites, -3.93 s |
| `make test-build` (`scripts/tests`) | 8 / 8 pass (5.81 s) | 9 / 9 pass (5.78 s) | +1 orphan-pruning test |
| `bash -n scripts/launch-check.sh` | Untested | Pass | Hardened fail-fast + rotation safety |
| `try! #require` calls in `Tests/` | 12 | 0 | -12 fatal traps |
| Static suppressions (`swiftlint:disable`, `#warning`, `TODO`, `FIXME`) | 0 | 0 | Clean |

## 2. Before vs after micro-benchmarks (`arm64`, `-O`)

| Benchmark | Before | After | Speedup |
| --- | --- | --- | --- |
| `BandwidthCounterReader.routeDump()` (500 iters) | 25.34 us/call | 13.06 us/call | 1.94x faster (-48.5%) |
| `HistoryPlot` `Equatable` comparison (24h model, 2000 iters) | 21.89 us/cmp | 5.20 us/cmp | 4.21x faster (-76.2%) |
| `ConnectionCounts.parse` (2x120-row table, 200 iters) | 302.01 us/parse | 241.71 us/parse | 1.25x faster (-20.0%) |
| Speed test upload 8 x 4 MB buffer prep | 6.95 ms (33.5 MB allocs) | 0.0011 ms (0 B allocs) | >6,300x faster |

## 3. Re-experienced CLI outputs (redacted)

- `./build/Beacon --help` exits `0` with structured usage text.
- `./Beacon.app/Contents/MacOS/Beacon --version` prints `Beacon 0.1.0` and exits `0` (`./build/Beacon --version` prints `Beacon dev`).
- `./build/Beacon --bogus` prints `Unknown option: --bogus` to stderr and exits `2` without opening the GUI.
- `./build/Beacon --sample` now populates live Wi-Fi telemetry in JSON (`"rssi":-44,"noise":-97,"tx_rate_mbps":400,"channel":149`) matching the `wifi:` readout line.
- `./build/Beacon --speedtest --low-data` completed cleanly (`>=166 down / >=130 up Mbps · 17ms, 20ms loaded`, `up to 8.0 of 8 MB (Low Data Mode)`).

## 4. Re-experienced offscreen UI renders

Re-rendering `HistoryView` (light Last hour and dark Last day) and `MenuReadoutView` offscreen via `NSHostingView` confirmed:
- `OverviewPane` Wi-Fi tile text now keeps `40 dB` and `Wi-Fi 6` intact on their lines instead of splitting across `SNR 40` / `dB` and `Wi-` / `Fi 6`.
- All three aligned Swift Charts (`Signal (dBm)`, `Latency (ms)`, `Packet loss (%)`), outage bands, roam rules, summary tiles, and event rows render crisply in both Light Mode and Dark Mode with zero visual regressions.
