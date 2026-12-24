# Background cost

Each section names the document it belongs in. The last sections are for integration and list the edits that other files need.

## User guide

**On battery.** On battery or in Low Power Mode, Beacon checks the connection every 10 seconds instead of every 3. As soon as something looks wrong, it goes back to every 3 seconds. An outage can therefore show up to about 8 seconds later on battery. Low Power Mode has this effect on a desktop Mac too.

**Top apps.** Beacon measures the traffic of apps only while the menu is open. The last list stays in the row, marked **(stale)**, until the first new one replaces it about four seconds after you open the menu. After that the list covers the last 10 seconds.

**Peak.** The highest rate since you joined this network. It is an average over one second while the menu is open, and over about six seconds while it is closed. A short burst in the background therefore shows lower than it was.

## How Beacon works, new section "Activity levels"

Beacon does as much work as the situation needs. Every repeated job reads its interval from the current level:

| Level | When | Rates and menu bar text | Probes | Wi-Fi reading | Traffic of apps | Timer wakes a minute |
| --- | --- | --- | --- | --- | --- | --- |
| Menu open | The menu is open | 1 s | 3 s | 2 s | yes | 60 |
| Trouble | Something failed or got worse | 1 s | 3 s | 5 s | no | 60 |
| Normal | None of the others | 5 s | 3 s | 5 s | no | 20 |
| On battery | Battery or Low Power Mode, without trouble | 5 s | 10 s | 5 s | no | 12 |

The first level that applies counts, from top to bottom.

- **One timer.** Waking the Mac costs energy even when little is done. All jobs share one timer, and jobs that are almost due run in the same wake. A job may run early by 15% of the shortest interval, or wait past its time for up to 35% of its own interval. At the normal level, the rates and the Wi-Fi reading therefore run with every second probe, every six seconds instead of every five.
- **Leeway.** macOS may fire the timer later by up to 10% of the wait, to join wakes of other apps. There are then slightly fewer wakes than in the table.
- **Replies** wake Beacon as well. They come right after the wake that started their probes.
- **A change of level takes effect at once.** The time since the last run counts against the new interval, so opening the menu never waits for the old one.
- **Sleep.** After the Mac wakes, every job is due and runs once. Missed runs are not repeated.

### Trouble

Trouble brings probing back to full speed. These are the signs:

| Sign | It counts for |
| --- | --- |
| A new network, a wake, the end of a speed test, or a switch between IPv4 and IPv6 pings | 17 seconds, enough for the first score |
| The last IPv4 website round failed | Until a round succeeds, or 30 seconds without a new result |
| A login page | Until the check finds the internet, or 15 seconds without a new result |
| A ping, router probe or HTTPS reading failed, and the same target had answered within the last minute | 15 seconds |
| A reply so slow or uneven that it causes a [warning](#recent-trouble-and-reconnects) | 15 seconds |

A failed ping is one that was lost, answered by equipment nearby, or could not be run.

- **How a network is, is not trouble.** The last two signs count for one minute at most, and again after a minute without them. A satellite link is slow all day, and full speed would only drain the battery. The warning itself stays.
- **Two targets that fail within 15 seconds always count.** Then the link itself loses packets.
- **A target that does not answer is no sign of trouble**, once it has been silent for a minute or if it never answered. Many networks block pings.
- **Without a network there is no trouble**, because there is nothing to measure. Its return starts a new network.

### How soon an outage shows

These are the longest times from the start of a fault until the menu shows it. They come from the simulation in `ProbeRhythmTests`, with each fault started at 88 different moments and with three amounts of timer delay. The test in the repository uses ten moments, to stay fast. The first column uses the old intervals. The old code itself gave the same times within a second.

| Fault | Before activity levels | Normal | On battery |
| --- | --- | --- | --- |
| All packets vanish | 26 s | 26 s | 33 s |
| Connections fail at once | 8 s | 8 s | 15 s |
| A login page appears | 11 s | 11 s | 18 s |
| Names no longer resolve | 19 s | 20 s | 24 s |
| Packets vanish on a network that blocks pings | 18 s | 18 s | 25 s |
| Connections fail on a network that blocks pings | 3 s | 3 s | 10 s |

Slow probing adds less than one slow interval, because the first failure returns to full speed and the rules that confirm an outage did not change.

## How Beacon works, "Probes"

Replace the sentence about the three-second interval and the paragraph “While everything answers”:

Router and WAN probes start every three seconds, or every ten seconds [on battery](#activity-levels). A round can start a little earlier or later to share a wake with other work.

While everything answers, the captive check and website fetches run every 15 seconds, or every 20 seconds on battery. They run with every round again while websites fail, a login page is found, or targets that worked fail. Slow replies alone do not bring extra website checks. On a network that blocks pings, the website checks stay in every round, because they are the first to notice an outage.

Replace the first sentence about the HTTPS latency fallback:

The HTTPS latency fallback starts when no usable WAN ping has arrived within the initial eight-second ping deadline. Later it starts when the last usable reply is more than ten seconds old and pings have gone unanswered for at least seven seconds. The second condition matters on battery, where replies are ten seconds apart on a healthy network.

Add to the paragraph about the ICMP socket:

The socket is read only when macOS reports a packet, so nothing wakes while none arrives. If the socket fails, the next ping opens a new one. Pings that were waiting for a reply then count as unmeasured and not as lost.

## How Beacon works, "Latency"

In the first row of the table, replace “when the router has answered a ping in the last ten seconds” with “when the last router ping was answered”, and add below the table:

A router reply is used for seven seconds plus one probe interval. That is until just after the next one is due.

## How Beacon works, "Local connection health"

- **Trials:** replace “retain their three-second cadence” with “keep their interval”.
- **Promotion:** replace “two confirmations one second apart” with “two confirmations at the next wakes, at least one second apart”, and “During the next 15 seconds” with “During the next 15 seconds, or 50 seconds on battery, where the measurements are further apart”.

## How Beacon works, "Connection health"

Add after the paragraph about weights:

The score is tuned for a probe every three seconds. On battery the seven extra seconds between two probes do not age a good result, so a score rests on about the same number of probes at every pace. A good result then counts for up to about 200 seconds. A failed one keeps its real age and leaves the score after 60 seconds. Without this rule, one lost ping would weigh as much on battery as three lost pings on power. At three seconds nothing changes, so the model is still `delay_budget_v2`.

In "Recent trouble and reconnects", replace “expire ten seconds after the last event” with “expire ten seconds after the last event, or 17 seconds while probes are ten seconds apart, so that a warning does not go out before the next reply can renew it”.

## How Beacon works, "Throughput and peaks"

Replace the section:

Download and upload rates come from the byte counters of the Mac's physical `en*` interfaces, read through a routing `sysctl`. Beacon reads them once a second while the menu is open or during trouble, and every five to seven seconds otherwise. A rate is always the number of bytes since the last reading divided by the time that really passed, so the time between readings does not change it. Only `en*` interfaces are counted. That includes local network traffic and leaves out loopback and VPN tunnel interfaces. A tunnel's bytes already cross a physical interface, so counting both would double them.

**Traffic** shows an average over about five seconds. In the background that is the time between two readings.

**Peak** is the highest average between two readings since joining the network. That is about one second while the menu is open or during trouble, and five to seven seconds otherwise. A burst of one second that falls into a six-second reading shows as a sixth of its rate. Readings less than 0.75 seconds apart count toward averages but not peaks. Peaks reset when Beacon detects a network change, including a switch to another Wi‑Fi network or access point. A switch between access points of the same network is only visible with Location access, which is what exposes the access-point identifier.

A long gap between two readings means that the Mac slept. The bytes of that time are left out and measuring starts again. The limit is three planned readings, and at least five seconds. That is 5 seconds while Beacon reads once a second and 15 seconds in the background.

## How Beacon works, "Top apps"

Add at the start:

Beacon runs `nettop` only while the menu is open, because it reads the counters of every socket on the Mac. It starts a quarter of a second after the menu opens, so a menu that closes again at once starts nothing. The first measurement takes three seconds and the next ones ten. When the menu closes, `nettop` is stopped at once. A new one starts only when the last one has ended.

When the menu opens, the last list stays in the row until the first new measurement. It is marked **(stale)** if it is more than 15 seconds old. If no new measurement comes within a minute, the row says **unavailable**.

In the last paragraph, replace “over the 10-second window” with “over a full 10-second window. The short first measurement is not logged”.

## Logs

- `connections`: “Socket snapshot of the last full ten-second measurement, or `null` if none ended in the last 15 seconds. Beacon measures only while the menu is open, so this is `null` in most entries. Entries from before activity levels nearly always have it.”
- `down_peak_Bps`, `up_peak_Bps`: “Highest average between two readings in this log window, rather than the menu's peak since connecting. It covers about one second while the menu is open or during trouble, and five to seven seconds otherwise. Older entries always hold one-second rates.”
- `recent_trouble`: “active in the last ten seconds, or 17 while probes are ten seconds apart”.
- `loss`, `lat_ms`, `gw_ms`: “On battery an entry rests on about 6 rounds of pings instead of 20, so a single lost ping is a larger part of `loss`.”
- `health_window_s`, `health_weighting`: “On battery the age of a good result leaves out the extra wait between probes. See [Connection health](HOW-IT-WORKS.md#connection-health).”

## Architecture

- `WakeSchedule` decides which jobs run at a wake and when the next wake is. It is a plain value without a timer, so tests can run hours of it at once. `WakeClock` runs it on one main-queue timer.
- `LiveProbes` gets the probe interval of the current level with every poll. Its `trouble` is the one signal that something is wrong, and it feeds the activity level. While there is trouble, `LiveProbes` uses the fast interval whatever it is given.
- `ProbeAge` keeps the health scores comparable between probe intervals.
- `PowerMonitor` reports a change between charger, battery and Low Power Mode. macOS sends both events, so nothing is polled. `PowerState` holds the rules: Low Power Mode counts as battery on every Mac, because the person asked to save energy. A UPS and a Mac without a battery do not count as battery.
- `DatagramReceiver` reads the ping socket and closes it when no read can be running any more.

In "Deliberate limits", the point about `AppBandwidthMonitor` can go. `AppSamplingTests` now run its whole life cycle against a small script in place of `nettop`.

## `AGENTS.md`, "Known pitfalls"

- The main queue runs while a menu is open, but never inside one of its own blocks. A menu or a modal window that is opened from a main-queue block, or from the handler of `WakeClock`, stops all monitoring until it closes. `RunLoop.main.perform(inModes:block:)` has no such limit.

## Development, "Testing"

`ProbeRhythmTests` run the real scheduler, router session, health trackers and wake schedule on a simulated clock and network. `PowerMonitorTests` run only on a Mac.

### Checks by hand on a Mac

No part of this has run on a Mac yet.

1. **The goal.** Run the first build of this repository and then this one for an hour each on the same network, with the menu closed. Compare `cpu` and `helpers_cpu` in the last heartbeat line of `Beacon.log`. Their sum must be at most half.
2. **App Nap.** Put another app in full screen for ten minutes, so that the menu bar is hidden. In Activity Monitor, tab Energy, the column App Nap must say No for Beacon. The one-minute `summary` lines in `Beacon.log` must keep coming with the usual number of pings.
3. **Battery.** Unplug the charger. After about 20 seconds without trouble, the `summary` lines must count about 6 pings a minute for each target instead of 20. Plug the charger in again, then try the same with Low Power Mode.
4. **Top apps.** Open and close the menu quickly 20 times while `while sleep 0.2; do pgrep -x nettop | wc -l; done` runs. It must never print more than 1, and it must print 0 within a second after the menu closed for good. Then open the menu and wait. A new list must come after about four seconds.
5. **Open menu.** Leave the menu open for a minute. The rates must change once a second.
6. **Ping socket.** Turn Wi-Fi off and on, and let the Mac sleep and wake. The latency must come back, and `Beacon.log` must not repeat warnings from `icmp`.

## Notes for integration

All of this runs on the main thread.

```swift
let clock = WakeClock(level: .normal)   // Does nothing before start().

// applicationDidFinishLaunching, before anything that repeats
napGuard = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                 reason: "Monitoring the network")
power = PowerMonitor()
power.changed = { [weak self] _ in self?.updateLevel() }
liveProbes.troubleChanged = { [weak self] _ in self?.updateLevel() }
updateLevel()
clock.start { [weak self] jobs in self?.wake(jobs) }

func updateLevel() {
    clock.change(to: .current(menuOpen: menuIsOpen, trouble: liveProbes.trouble, onBattery: power.onBattery))
    health.probeInterval = clock.intervals.probe
    localHealth.probeInterval = clock.intervals.probe
    appBandwidthMonitor.setSampling(clock.intervals.sampleApps)
}

func wake(_ jobs: Set<WakeJob>) {
    let now = BandwidthClock.now()
    // At every wake, whatever the jobs: router trials and the HTTPS fallback have their own times.
    liveProbes.poll(identity: identity, epoch: epoch, paused: speedTestRunning, interval: clock.intervals.probe, now: now)
    if jobs.contains(.wifi) { /* read the radio */ }
    if jobs.contains(.tick) { tick(at: now) }   // bandwidth.record(readCounters(), at: now, interval: clock.intervals.tick)
}
```

- **Menu.** In `menuWillOpen`: set `menuIsOpen`, call `appBandwidthDisplay.menuOpened(at:)`, refresh all rows, then `updateLevel()`. In `menuDidClose`: clear `menuIsOpen` and call `updateLevel()`. `appBandwidthMonitor.start` only sets the receiver. Without `setSampling(true)` the row says “measuring…” for ever.
- **New network.** Poll once right after every `bumpEpoch()`. Otherwise the first probes wait for the next wake, up to 5.5 seconds on battery.
- **Wake from sleep.** Call `clock.resync()`. The timer pauses during sleep.
- **Warnings.** Pass `interval: clock.intervals.probe` in the three calls of `recentTrouble.record`.
- **`PowerMonitor`** registers with macOS when it is created. Create it at launch and not as a default value of a property, so that tests that make an `AppDelegate` do not.

### Limits that assumed a probe every three seconds

| Limit | At ten seconds |
| --- | --- |
| `wanFreshFor`, 10 s | Unchanged. The HTTPS fallback now also needs seven seconds of unanswered pings. An outage verdict needs a failed website round, and that has already brought back full speed. |
| `gatewayFreshFor`, 10 s | Grows with the interval, to 17 s. |
| `healthyWebsiteInterval`, 15 s | Rounded up to whole rounds, so 20 s. |
| `websiteFreshFor`, 30 s | Unchanged. Healthy website rounds start 20 to 21 seconds apart. |
| `fallbackFailureFreshFor`, 20 s | Unchanged. It only matters while websites fail, which is at full speed. |
| `troubleProbeDuration`, 15 s | Unchanged. It counts from the last sign, and during trouble the next chance for one is three seconds away. |
| Router measurements, 3 s | The session gets the interval with every poll. Trials keep their own times and run at the next wake. |
| Three failures before other router protocols are tried | Unchanged. The first failure already brings back full speed. |
| `localProbationInterval`, 15 s | Grows with the interval, to 50 s, so that it covers the same number of measurements. |
| Health window, 60 s, and `minCycles` | A good result does not age during the extra wait. A new network starts with 17 seconds at full speed, enough for the first score. |
| `ProbeLane.expedite` | Gone. The interval is passed at every start and counts from the last one, so a shorter interval takes effect at once. |
| `recentTroubleDuration`, 10 s | Grows with the interval, to 17 s. |
| `latencyStaleAfter`, 60 s | Unchanged. The oldest of the five readings behind the menu bar latency is at most 53 seconds old. |
| `bandwidthMaxSampleInterval`, 5 s | Grows to three planned readings, so 15 s. |

### App Nap

macOS can put a menu bar app to sleep. Then its timers fire late, by seconds or more. An app is a candidate when it is not in front, has drawn nothing visible lately, plays no sound and holds no activity ([Apple's guide](https://developer.apple.com/library/archive/documentation/Performance/Conceptual/power_efficiency_guidelines_osx/AppNap.html)). A visible status item [counts as a window](https://asciiwwdc.com/2013/sessions/209). It is hidden behind a full-screen app, in a menu bar that hides itself, behind the notch, and while the display sleeps. That is when Beacon would be slowed down.

The remedy is the one call to `beginActivity` above, with the result kept in a property for the life of the app. Apple says that this option [keeps the app out of App Nap](https://developer.apple.com/library/archive/documentation/Performance/Conceptual/power_efficiency_guidelines_osx/PrioritizeWorkAtTheAppLevel.html). The activity ends when the returned object is released. It lets the Mac sleep and still allows leeway for timers.

| Alternative | Why not |
| --- | --- |
| `.userInitiated` | It keeps the Mac awake. |
| `.background` | It makes App Nap more likely. |
| `.latencyCritical` | It asks for exact timers, which costs energy and which Beacon does not need. |
| `NSAppSleepDisabled` in `Info.plist` | Apple does not document it. |

## Edits for other files

- `App/beacon.swift`: one report for each event and one drawing for each round. `updateTitle()` runs up to three times in a tick and again after each probe result. Every time it computes both health reports and builds all rows. Compute the reports once for each event and pass them on, set the rows only while the menu is open, and draw the status item once after a round.
- `App/beacon.swift`: run the timers for identity, stats and heartbeat from `.tick` when they are due. With the watchdog they add about six wakes a minute to the 20.
- `App/beacon.swift`: keep `lastLatAt` on `BandwidthClock`, like every other age. It is a `Date`, so setting the Mac's clock back makes an old latency look fresh. `speedTestCooldownUntil` has the same weakness.
- `Support/Configuration.swift`:
  - `watchdogLeeway`: 30 instead of 5, so that this wake can join others. That is safe, because the watchdog takes only a gap of more than two minutes for sleep.
  - `appMaxSampleSeconds` is no longer used and can go.
  - `probeInterval`: “Spacing of router, WAN and fallback probes at full speed. `ActivityConfig` can make it longer.”
  - `healthyWebsiteInterval`: add “Rounded up to a whole number of rounds when probes are slower.”
  - `troubleProbeDuration`: “How long one sign of trouble keeps probing at full speed. See `TroubleConfig`.”
  - `gatewayFreshFor` and `recentTroubleDuration`: add “Slower probing adds the extra wait.”
  - `bandwidthSampleInterval`: “Time between two readings of the byte counters while the menu is open. `ActivityConfig` can make it longer.”
  - `bandwidthMaxSampleInterval`: “A longer gap counts as sleep, unless three planned readings take longer.”
  - `appSampleInterval`: add “`AppSamplingConfig` has the shorter first one.”
- `docs/DEVELOPMENT.md`, configuration table: remove “Defined, but not connected yet” from `ActivityConfig`, and add `WakeConfig` (in `Support/wakeschedule.swift`, tolerances for running jobs together), `TroubleConfig` (in `Monitoring/liveprobes.swift`, which signs bring back full speed) and `AppSamplingConfig` (in `Monitoring/appbandwidth.swift`, the first window and the delay after the menu opens).
