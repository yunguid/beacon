# Logs

Beacon keeps its records in files on your Mac. None of them is sent anywhere.

| File | Contents | Size limit |
| --- | --- | --- |
| `~/Library/Application Support/Beacon/stats.jsonl` | [Stats file](#stats-file): values once a minute, and speed tests | 100 MB |
| `~/Library/Application Support/Beacon/history.jsonl` | [History points](#history-points): averages over 15 seconds | 24 MB |
| `~/Library/Application Support/Beacon/history-events.jsonl` | [History events](#history-events): outages, roams and changes of network | 4 MB |
| `~/Library/Logs/Beacon/Beacon.log` | [Diagnostic log](#diagnostic-log): what Beacon saw and did | 10 MB, and two older files |

**Diagnostics → Open stats file** and **Diagnostics → Open diagnostic log** show the first and the last one in Finder. The window reads the other two.

- The `.jsonl` files have one JSON object in each line. When a write would exceed the limit, the oldest lines are dropped to keep the newest 90%.
- Beacon creates all log files, including `stats.jsonl` and `Beacon.log`, with mode `0o600` so only your user account can read them. All files can contain network names and the identifiers of access points. Remove these before you share a file.
- To delete the records, quit Beacon first and then delete the files.

## Stats file

While the app runs and has measurements, it adds one line a minute. A change of network or a long gap can end a window early.

| Field | Description |
| --- | --- |
| `ts` | Time in UTC (ISO 8601) |
| `event`, `secs` | `sample`, and the length of the window in seconds, which need not be exactly 60. Time asleep is not part of it. |
| `if`, `router` | Interface and gateway of the default route. These may belong to a VPN. |
| `type`, `network` | Kind of connection (`wifi`, `ethernet`, `tether`, `vpn`, `offline`) and network name. Without a name it says `Wi-Fi` or `VPN`. |
| `bssid` | Identifier of the access point, if macOS exposes it |
| `lat_ms`, `lat_min`, `lat_max` | Median, minimum and maximum of the last 120 internet latencies in the window, without weights. With ICMP every trusted reply counts, not only the fastest of a round. A change between ICMP and HTTPS clears the list. |
| `lat_src` | How latency was measured: `icmp` or `http`. Older entries can say `tcp` or `tls`. |
| `gw_ms` | Median of the successful router probes in the window, with any protocol and without weights |
| `local_router`, `local_interface` | Address (IPv4 or scoped IPv6) and interface of the router itself, also behind a VPN |
| `local_method` | Protocol for the router: `icmp`, `dns`, `tcp443`, `tcp80` or `dhcp`. `null` without a calibrated report. |
| `local_health`, `local_loss`, `local_jitter_ms`, `local_latency_ms` | Smoothed health of the router with its loss (0 to 1), jitter and median latency. `null` without enough fresh data, or if the router has never answered. |
| `loss`, `rejected` | Share of pings that timed out or were rejected, without weights, and the number that was rejected as local answers. Pings that could not run are left out. Without a usable latency in the window `loss` is 1. With only HTTPS measurements and no measured ping it is 0. |
| `health` | Health score (0 to 100) at the end of the window. `null` without enough fresh data, and 0 during a confirmed outage. |
| `health_raw`, `health_loss`, `health_jitter_ms`, `health_latency_ms` | The score without smoothing, and its weighted inputs. They can differ from `loss`, from `lat_ms` and from the latency in the menu. |
| `health_internet_reachable`, `health_websites_failing` | Whether the internet is reachable, and whether a website failure still waits for confirmation. `null` during calibration. |
| `health_ipv4_unavailable`, `health_ipv6_reachable` | Whether all IPv4 sites failed in two rounds in a row, and whether the last round reached a site over IPv6. `null` during calibration. |
| `health_dns_failing` | Whether the last website failure was a failure of [DNS](HOW-IT-WORKS.md#when-no-website-loads). `null` during calibration. |
| `transport_health`, `local_health_raw` | Scores without smoothing: for the internet path before website failures lower it, and for the router |
| `health_model`, `health_window_s`, `health_weighting`, `health_weight_half_life_s` | Definition of [the score](HOW-IT-WORKS.md#the-score): `delay_budget_v3`, 60, `exponential_age` and 15. Version 2 added the divisor for IPv6 only, and version 3 the rules for probes that are further apart on battery. Older entries have `inverse_sqrt_age` and `health_weight_min_age_s`. |
| `reconnects_5m`, `reconnect_window_s` | Complete reconnects within the last seconds that `reconnect_window_s` names, normally 300. Counts that the menu hides are here too. |
| `recent_trouble` | [Warnings](HOW-IT-WORKS.md#recent-trouble-and-reconnects) that are active: `network loss`, `network latency`, `network jitter`, the same with `router`, and `web access`. Empty means none. |
| `internet_checks`, `internet_reachable` | Results for `www.fastly.com` and `www.google.com` in the last website round, and whether at least one passed. A site is missing if its check could not run, or if no working address family needed it. |
| `internet_checks_fresh` | Whether a website check is at most 30 seconds old |
| `captive` | Whether the last check found a login page |
| `down_Bps`, `up_Bps` | Average rates in bytes per second |
| `down_peak_Bps`, `up_peak_Bps` | Highest average between two readings in this window, which is not the peak in the menu. It covers about one second while the menu is open or during trouble, and five to seven seconds otherwise. Older entries always hold one-second rates. |
| `rssi`, `noise`, `channel`, `tx_rate_mbps` | Signal and noise in dBm, channel, and link rate in Mbps. `null` if unknown. |
| `connections` | [Snapshot of the open connections](#connection-snapshot), or `null` |

On battery, an entry rests on about 6 rounds of pings instead of 20. A single lost ping is then a larger part of `loss`.

### Connection snapshot

`connections` comes from the last full ten-second measurement of `nettop`. It is `null` if none ended in the last 15 seconds. Beacon measures only while the menu is open, so it is `null` in most entries. Older entries, from before [activity levels](HOW-IT-WORKS.md#activity-levels), nearly always have it.

| Field | Description |
| --- | --- |
| `open` | Established TCP connections, and UDP and QUIC sockets bound to an interface. Only Wi-Fi and wired interfaces count. |
| `receiving`, `sending` | Sockets with incoming or outgoing bytes in the window. One socket can count in both. |
| `packets_received`, `packets_sent` | Packets within `window_s`, which is 10 seconds |
| `apps` | One object for each app name, with `name`, `open`, `packets_received` and `packets_sent`. Processes that share a name are added up. Entries from NetMenu 1.8.1 and earlier have one object for each process. |
| `ranking_basis` | `packets`. **Top apps** in the menu ranks by bytes. |

A snapshot is not a complete history of connections. It holds no remote addresses and no content.

### Speed tests

Each speed test from the menu adds a line, also if it failed or was cancelled. The command line modes add none.

| Field | Description |
| --- | --- |
| `ts`, `event` | Time of the end (UTC), and `speedtest` |
| `type`, `network` | The connection at the start of the test |
| `status` | `ok`, `partial`, `failed` or `cancelled` |
| `down_mbps`, `up_mbps` | Results. `null` if a direction has none. |
| `down_lower_bound`, `up_lower_bound` | `true` if the result is a lower limit, shown with `≥` |
| `down_stable`, `up_stable` | Whether throughput settled before the test stopped |
| `idle_latency_ms`, `down_loaded_latency_ms`, `up_loaded_latency_ms` | Latency before the test and under load |
| `down_bytes`, `up_bytes`, `down_streams`, `up_streams` | Payload and connections of each direction |
| `bytes_reserved`, `budget_bytes`, `low_data` | Data reserved by all requests, the budget, and whether the limits of Low Data Mode applied |
| `errors`, `duration_s`, `server` | Errors of each direction, total time and test server |

If the network changed, `status` is `failed` and `errors` contains `network`. The other values of such a line are no valid result for the first network. If a direction had a usable result before a test was cancelled, `status` can be `partial`.

## History files

All times are Unix seconds. A value that was not measured has no field. It is never written as zero.

### History points

```json
{"at":1800000000,"health":98,"loss":0.125,"min":-64,"ms":20.4,"noise":-92,"rssi":-60.5,"s":15,"tx":780.3}
```

| Field | Description |
| --- | --- |
| `at`, `s` | Start and length in seconds. The start is a whole multiple of 15. |
| `rssi`, `noise` | Average signal and noise in dBm |
| `min` | Weakest signal in dBm |
| `tx` | Average link rate in Mbps |
| `ms` | Average latency in milliseconds |
| `loss` | Average loss, 0 to 1 |
| `health` | Average health score, 0 to 100 |
| `after` | Only after the clock was set back: the newest time above this line in the file |

Points are written once a minute, four at a time. Time without any measurement has no line, for example while the Mac sleeps. After the clock was set back or around a short sleep, two lines can have the same `at`. Beacon averages them when it reads.

### History events

```json
{"at":1800000012.5,"event":{"outageStarted":{"at":1800000012.5,"location":"router"}}}
```

| `event` | Fields |
| --- | --- |
| `outageStarted` | `at`, and `location`: `wifi`, `router`, `internet`, `dns`, `loginPage`, `offline`, `unknown` or `none` |
| `outageEnded` | `at` |
| `roam` | `_0`, an object with `at`, `ssid`, `fromBSSID` and `toBSSID`. If they are known, it also has `rssiBefore`, `rssiAfter`, `fromChannel` and `toChannel`. |
| `networkChanged` | `at`, and `name` if macOS shows it |

Events are written at once. The start of an outage is written when it is confirmed, so it can stand below later events.

## Diagnostic log

If Beacon shows something unexpected, `Beacon.log` has the details. It is plain text, with the time in UTC, a level, a category in brackets and a message in each line. Console.app also lists it under Log Reports. It records:

- [outages, places of a problem, roams and notifications](#events)
- [probe results](#probe-results)
- each change of the health score to another band, with loss, jitter and latency. The bands are 95 to 100%, and then each ten points below.
- changes of the network and of the Location permission, sleep and wake, and helpers that failed
- each speed test, with connections, data used, timing and errors of both directions
- a [`heartbeat`](#heartbeat) every 5 minutes

The log rotates at 10 MB and keeps two older files (`Beacon.1.log` and `Beacon.2.log`), so it takes about 30 MB. Beacon creates `Beacon.log` with mode `0o600` to match `stats.jsonl`. The summaries alone take a little over 1 MB a day. On a steady network that is about three weeks of history. Each change adds a minute or two of full detail.

Warnings and errors also go to the unified log of macOS:

```bash
log show --last 1d --predicate 'subsystem == "io.github.yunguid.beacon"'
```

### Events

| Category | Line | Meaning |
| --- | --- | --- |
| `diagnosis` | `wifi \| The Wi-Fi signal is weak. … \| Internet loss 12% \| …` | Place, text and evidence of the [first row of the menu](USER-GUIDE.md#where-a-problem-is), each time the place or the text changes. New numbers alone are no change. |
| `outage` | `started at 2026-12-24T05:00:00Z location=internet` | An outage was confirmed. The time in the text is its real start, which is earlier than the line. |
| `outage` | `ended at 2026-12-24T05:12:00Z` | The internet works again since that time. |
| `wifi` | `roam network=Example Network from 02:00:00:00:00:01 rssi=-78 channel=1 to 02:00:00:00:00:02 rssi=-55 channel=149` | A move to another access point. It is no change of network, so there is no `network` line and nothing starts again. |
| `network` | `identity iface=en0 type=wifi network=Example Network …` | The Mac is on another network, and the measurements start again. |
| `power` | `sleep`, `wake` | The Mac sleeps or wakes. |
| `alert` | `notification permission: allowed` | The answer of macOS at launch, and each change that Beacon sees. Also `notAsked` and `blocked`. |
| `alert` | `outage: The router does not answer. …` | A notification was handed to macOS. The other kinds are `recovery`, `unstable` and `weakWiFi`. |
| `alert` | `outage not shown: …` | macOS refused it, for example because the user blocks notifications. |
| `alert` | `notification permission not given: …` | The request for permission failed. The reason is from macOS. |

### Heartbeat

```text
uptime=8.25h fds=24 threads=9 footprint=31.2MB last_probe=2s ago cpu=61.3s(0.21%) helpers_cpu=18.7s(0.06%) … network=Example Network type=wifi level=normal menu_bar=[x=1212 width=37 visible]
```

| Field | Meaning |
| --- | --- |
| `fds`, `threads`, `footprint` | Open files, threads and memory. They should stay level for weeks. |
| `last_probe` | Time since the last probe result. It is short unless the Mac just woke. |
| `cpu`, `helpers_cpu` | Processor time of Beacon and of its helper programs since the start, and its share of that time |
| `launch_failures`, `proc_timeouts` | Helpers that did not start or took too long |
| `wan_results`, `discarded_cycles` | Ping results, and results that were dropped because they belonged to an earlier network or a speed test |
| `suppressed_log_lines` | Repeated warnings that were left out |
| `network`, `type` | Current network name (or `-` when unknown) and connection kind (`wifi`, `ethernet`, `tether`, `vpn` or `offline`) |
| `level` | The [activity level](HOW-IT-WORKS.md#activity-levels): `menuOpen`, `trouble`, `normal` or `onBattery` |
| `menu_bar` | Place and width of the menu bar item on the screen in points, and whether it can be seen, such as `[x=1212 width=37 visible]`. macOS hides an item that has no room. It also counts as hidden while the menu bar hides itself, as behind an app in full screen. The first heartbeat says `not known yet`, because macOS needs a moment to place the item. |

The numbers are only an example.

### Probe results

A result that differs from the last one of its kind gets a line at once. Examples are a lost ping after replies, a failed website and a new health band. The results of the 30 seconds before it are written just above, marked `(recalled)` and with their own times. For the next 30 seconds every result gets a line.

All results are also counted into one `summary` line a minute. `1.1.1.1 reply ×19 8.1/9.4/21.0ms` means 19 replies, with the lowest, the median and the highest time. Results from an earlier network or from the time of a speed test are discarded.

A website or login page check says how it ended:

| In the log | What happened | Counts as |
| --- | --- | --- |
| `ok` | The expected page arrived whole. | ok |
| `HTTP 302 unexpected body` | Another status or another page | failed |
| `Connection refused`, `No route to host`, `Connection reset by peer`, `Network is down` | The connection could not be made, or it broke. | failed |
| `no IPv6 route` | The Mac has no route to the IPv6 internet. | failed |
| `timed out` | The name was found, but there was no complete reply before the deadline. | failed |
| `TLS -9807` | Wrong certificate or another TLS error, with its number | failed |
| `unresolved DNS -65554` | The lookup of the name failed. The number is from macOS. | failed, because of DNS |
| `no DNS answer` | There was no connection before the deadline, and no address for the name within one more second. | failed, because of DNS |
| `not HTTP`, `bad header`, `bad chunk` and similar | Not a correct HTTP reply | failed |
| `no reply`, `reply cut short` | The connection ended too early. | failed |
| `reply too large` | More than 64 KB. For the login page check, a page this large with status 200 is a login page. | failed |
| `Too many open files`, `cannot open a socket` and similar | The Mac had no resources for a connection, or did not allow it. | unmeasured |
| `this Mac stalled` | The check did not end 2 seconds after its deadline. | unmeasured |
| `cannot force IP version`, `no connection report` | macOS did not do or say what the check needs. | unmeasured |

If [`curl` runs a check](ARCHITECTURE.md#website-checks), the log has its exit code instead. `curl 28` is a timeout, and `unresolved` behind a code means that the lookup of the name failed. Both count as failed. `curl hung` and a code with the word `local` count as unmeasured.
