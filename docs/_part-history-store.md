# History

Each section names the document it belongs in.

## User guide, "Your data"

- **History.** Beacon keeps the average signal, latency, loss and health of every 15 seconds on your Mac, plus every outage, roam and network change. The history window draws from this. It holds at least the last 30 days and takes at most 28 MB.

## Logs

Two more files are in `~/Library/Application Support/Beacon/`. Only your user account can read them.

| File | Size limit | Purpose |
| --- | --- | --- |
| `history.jsonl` | 24 MB | Averages over 15 seconds, for the history window |
| `history-events.jsonl` | 4 MB | Outages, roams and network changes, for the history window |

When a write would exceed the limit, the oldest lines are dropped to keep the newest 90%. To delete the history, quit Beacon and delete both files.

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
| `tx` | Average transmit link rate in Mbps |
| `ms` | Average latency in milliseconds |
| `loss` | Average loss, 0 to 1 |
| `health` | Average health score, 0 to 100 |
| `after` | Only after the clock was set back: the newest time above this line in the file |

Time without any measurement has no line, for example while the Mac sleeps. Points are written once a minute, four at a time. Two lines can have the same `at` after the clock was set back or around a short sleep. Beacon averages them when it reads.

### History events

```json
{"at":1800000012.5,"event":{"outageStarted":{"at":1800000012.5,"location":"router"}}}
```

| `event` | Fields |
| --- | --- |
| `outageStarted` | `at`, and `location`: `wifi`, `router`, `internet`, `dns`, `loginPage`, `offline`, `unknown` or `none` |
| `outageEnded` | `at` |
| `roam` | `_0`, an object with `at`, `ssid`, `fromBSSID` and `toBSSID`. `rssiBefore`, `rssiAfter`, `fromChannel` and `toChannel` are there when they are known. |
| `networkChanged` | `at`, and `name` when macOS shows it |

Events are written at once. Like the stats file, this file contains network names and access point identifiers when macOS exposes them.

## How Beacon works, "Reliability"

- The history is written in one small append a minute. If the disk refuses it, Beacon keeps up to one day in memory and tries again every minute.
- A crash loses at most the last minute of history points. After a power cut macOS can also lose what it had not yet put on the disk.

## Architecture

**Support**

- `HistoryAccumulator` turns Wi-Fi readings and probe results into points of 15 seconds. It is a value type and does no file work.
- `HistoryStore` keeps points and events in two files and answers queries. It implements `HistoryRecording` and `HistoryReading`.
- `HistoryMerge` fits a long range into a limited number of points.
- `StatsLog` still owns appends, repair and compaction. It can now append several lines in one write. `StatsLogReader` reads a log without a lock and searches it by byte offset.

### Points

Buckets start at whole multiples of 15 seconds on the wall clock, so they line up again after a restart. A bucket without a measurement is not stored. A value that was not measured is nil, and an average skips it.

Wi-Fi readings and probe results arrive separately, so one can come just after the other has opened a new bucket. A time up to one bucket length too early therefore counts in the open bucket. Any other time outside the bucket closes it. Sleep, a clock set forward and a clock set back all work this way. No measurement is lost or counted in a bucket far from its time.

### Writing

Points wait in memory until they cover a minute. Then one append writes them. If no more points follow, a timer writes the rest a minute after the first one came. While Beacon measures, the next points always come before that, so the timer does not wake the Mac.

### Finding a range

A query for the last hour must not read 30 days. Lines are in time order, so a binary search over byte offsets finds the start in about 13 small reads.

A clock that was set back breaks this order. A line that is older than one above it therefore also names the newest time above it, in `after`. The larger of its two times is never below the time of any line above. If that time is before the range, the search can skip the line and everything above it, and it never skips too much.

Plain JSON decoding costs about 5 µs a line. The targets were 50 ms for an hour and 1 second for a week, and it meets both. So there is no parser of our own and no cache.

### Merging

A week has up to 40,320 points, and a chart has room for a few hundred. Equal buckets alone would hide what a week view is for. A merged point would reach across a gap, and an outage of one minute would vanish in an average of half an hour. So `points(in:maxPoints:)` works like this:

1. All buckets get one round length, such as 5 or 30 minutes, and start at multiples of it on the clock. Merged points therefore stay in place while the range moves on, and they cover 10:00 to 10:30 and not 10:07 to 10:37. When a range begins inside a bucket, that first part can join the next bucket.
2. A bucket is cut at every gap and at both ends of an outage. An outage here means a health average below 50, or a loss above 0.5 when health is nil. A bucket is also cut where the Wi-Fi values or the probe values stop or start for a minute or more.
3. Cuts need points too. If they do not fit, all buckets get longer.
4. If the breaks alone are too many, the longest stay. Only then can a merged point cover a short gap or a short outage.

Averages are weighted by duration and skip nil. `rssiMin` is the minimum. A value is nil when no bucket had one. Events are never merged or left out, so the window always knows every outage.

This is what is left of four simulated weeks:

| Week | `maxPoints` 336 | `maxPoints` 500 |
| --- | --- | --- |
| Laptop, 101 gaps, 11 outages | Everything, 30 minutes a point | Everything, 30 minutes |
| Laptop, 122 gaps, 77 outages | Everything, 2 hours | Everything, 30 minutes |
| Desktop, no gap, 7 outages | Everything, 1 hour | Everything, 30 minutes |
| Desktop, no gap, 160 outages | 126 outages, 2 hours | Everything, 1 hour |

### Threads

| Call | File work | Where to call it |
| --- | --- | --- |
| `HistoryAccumulator.add`, `finish` | None | On one thread, for example main |
| `HistoryStore.init` | None | Anywhere |
| `HistoryStore.record` | None. It adds the value to a list, and the store's own queue writes later. | Anywhere, also on main |
| `HistoryStore.points`, `events` | Reads. Waits for a write that is under way. | Off the main thread |
| `HistoryStore.flush` | Writes, and returns when that is done | Off the main thread, except at quit |

`record` takes a lock that is never held during file work, so it never waits for the disk.

### Deliberate limits

- A query reads from the start of its range to the end of the file, because later lines can be older after a clock change. An hour of last month costs as much as the whole month.
- After the clock was set far ahead and corrected, queries read everything since then, until compaction drops those lines. The result is still correct, and takes one to two seconds in the worst case.
- A crash during compaction can leave a `.stats-….tmp` file of up to 22 MB in the folder. This is how `StatsLog` already works for the stats file.

### Measurements

Release build in a Linux container on four cores that other builds were using. The data is 30 days without sleep, with a Wi-Fi reading every 5 seconds and a probe result every 3 seconds.

| What | Result |
| --- | --- |
| Size | 602 kB a day, 104.5 bytes a point, 18.1 MB for 30 days |
| Kept at the 24 MB limit | 35 to 40 days without sleep, more with sleep |
| Query for the last hour | 1 to 5 ms |
| Query for the last day | 27 to 50 ms |
| Query for the last week | 0.19 to 0.35 s |
| Query for 30 days | 0.8 to 1.4 s |
| Extra memory during the week query | 12 to 14 MB, given back afterwards |
| One write of four points | 0.06 ms, and 99.9% take less than 0.25 ms |
| One compaction | 25 ms, about every four days |

The limit follows from the size. 30 days need 18.1 MB. Compaction keeps 90% of the limit, so 24 MB always leaves at least 21.6 MB, with room for longer values. The event file keeps at least 14,000 roams, which is about 400 a day for as long as the points last.

## Architecture, rules for the history window

- A point covers the time from `at` to `at + seconds`. If the next point starts later than that, draw a gap.
- A nil value breaks only the line of that value.
- Draw outages from the events. Their times are exact, and merging never hides them. An end without a start began before the range. A start without an end lasts until the next gap, or until now.
- An outage longer than the whole range has no event in it. Ask for events from before the range to find its start. The file is small, so this is cheap.
- Draw `rssiMin` as well as `rssi`. It is the only sign of a short dip in a wide bucket.
- Ask for about 400 points for a day and 500 for a week. 288 and 336 are just enough for 5 and 30 minutes a point. They leave no room for gaps and outages, so the first outage would double the length of all points. The result is often shorter than `maxPoints`.
- Points of one result can have different lengths. Place each one by its own `at` and `seconds`.
- Only complete buckets are stored, so the newest point ends up to 15 seconds ago or a little more.
- The hour can be read again every 15 seconds. The week costs about 0.2 seconds of processor time, so read it when the window opens, and then every few minutes.

## Architecture, connecting it

Create one store and one accumulator, and keep both for the life of the app.

```swift
// In AppDelegate. `lazy`, because `statsURL` belongs to the same object. Use it first on main.
lazy var history = HistoryStore(directory: statsURL.deletingLastPathComponent())
var historyBuckets = HistoryAccumulator()

// On main, for every Wi-Fi reading and for every finished probe round:
if let point = historyBuckets.add(reading) { history.record(point) }
if let point = historyBuckets.add(latencyMs: latency, loss: loss, health: health, at: time) { history.record(point) }

// On any thread, when it happens:
history.record(.roam(event))

// On main, before sleep:
if let point = historyBuckets.finish() { history.record(point) }
DispatchQueue.global(qos: .userInitiated).async { [history] in history.flush() }

// On main, at quit. This one waits, so that nothing is lost:
if let point = historyBuckets.finish() { history.record(point) }
history.flush()
```

- Pass the loss of this one round, not a rolling loss. A rolling value would smear a short outage over a minute.
- Pass nil for latency when no reply came. Pass nil for everything that could not be measured. Do not repeat an older value.
- Pass nil for health while Beacon is still calibrating.
- Date `outageStarted` to the first failure, even if it was confirmed later. The order of the calls does not matter.

## Development, table of configuration types

| Type | Contents |
| --- | --- |
| `HistoryStoreConfig` (in `Support/historystore.swift`) | Length of a history point, write interval, size limits, memory limit while the disk refuses writes, and what merging keeps apart |
