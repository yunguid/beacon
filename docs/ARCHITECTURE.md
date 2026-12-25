# Architecture

Beacon is one native macOS app in one target. The folders under `Sources/Beacon/` order the code. They are not separate modules.

- [How a measurement travels](#how-a-measurement-travels)
- [Components](#components)
- [Substitution points](#substitution-points)
- Design of single parts: [website checks](#website-checks), [Wi-Fi](#wi-fi), [history](#history), [window](#window), [notifications](#notifications) and [App Nap](#app-nap)
- [Deliberate limits](#deliberate-limits)

## How a measurement travels

1. `WakeClock` is the one timer for all measurements. At each wake it tells `AppDelegate` which jobs are due: probes, the radio, or the byte counters and the menu bar.
2. The work runs on other queues, and its results come back to the main thread.
3. `AppDelegate` gives each result at once to the health trackers and to `ConnectionWatch`.
4. With every tick, `refresh()` computes the reports for the internet and the router once. The menu, the fault finder, the history and the notifications all get these two, so they judge the same moment. A wake, a new network, a change of the radio and the opening of the menu cause a refresh at once. So does a result that is a sign of trouble, because the level changes then.
5. `ConnectionWatch` returns history points, history events and alerts.
6. `HistoryStore` writes the points and events, and `Notifier` shows the alerts.

The decisions are in types that import only Foundation and get the time as a value. Tests can therefore play hours in milliseconds, also on Linux. The files that need AppKit, Network.framework or UserNotifications only translate.

## Components

### App

- `main.swift` starts a command line mode or AppKit. `CLI.swift` owns the flags, the output and the exit codes. It uses the same monitoring types as the menu.
- `AppDelegate` in `beacon.swift` connects the parts and receives the events of macOS. It owns the current network, and decides when results are discarded and when history is written.
- `appmenu.swift` builds the menu and fills its rows. `overview()` there is the one source for the rows that the menu and the window share. `speedtestmenu.swift` runs the speed test from the menu and from the window. `appwindow.swift` decides when the window opens and when Beacon is in the Dock, and has the main menu. All three are extensions of `AppDelegate`.

### Monitoring

- `LiveProbes` runs the probe lanes and gets the interval of the current activity level with every poll. Its `trouble` is the one signal that something is wrong. During trouble it uses the fast interval, whatever it is given. `troubleIsLasting` lets the rest of the app slow down again in a long outage. `TroubleSigns` has the rules.
- `Latency` has the probes themselves: ping targets, website and login page checks, and the HTTPS trace. `ICMPPinger` and `IPv6Pinger` send pings inside the app. `DatagramReceiver` reads the ping socket and closes it when no read can be running any more.
- `HTTPFetch` makes one request on one new connection. See [Website checks](#website-checks).
- `LocalProbeSession` chooses the protocol for the router. `LocalProtocols` exchanges the packets.
- `Health`, `LiveHealthTracker` and `LocalHealthTracker` calculate the scores and keep the measurements for them. `ProbeAge` keeps the scores comparable between probe intervals.
- `ProbeStatsWindow` holds the values for one line of the stats file. They have no weights, on purpose, unlike the score and the menu bar.
- `BandwidthTracker` turns byte counters into rates. `AppBandwidthMonitor` runs `nettop` and compares its counters with the totals of the interfaces. `ProcessAncestry` follows each process to its app.
- `WiFiSource`, `WiFiMonitor`, `RoamDetector` and `WiFiReadout` read and describe the radio. See [Wi-Fi](#wi-fi).
- `RouteCache` keeps the answers of `route`, `netstat` and `ipconfig` while the default routes are unchanged. These helpers then do not run at every check of the network.
- `FaultFinder.find` is the decision table for the [place of a problem](HOW-IT-WORKS.md#where-a-problem-is). It turns one set of measurements into a row, and `FaultFinder.describe` gives the row its place, text and evidence. `DiagnosisTracker` keeps the state between updates and decides when the answer may change. The app uses only the tracker. `FaultFinder.diagnose` answers without waiting and is for tests.
- `AlertPolicy` decides which notifications to send. `BeaconAlert` has the texts, and `AlertSettings` the two choices of the user.
- `ConnectionWatch` joins what the parts measure. It owns the `DiagnosisTracker`, the `HistoryAccumulator`, the `AlertPolicy` and the `OutageLog`, which finds out when an outage began and ended.
- `SpeedTest` measures transfers within a data budget. `SpeedTransport` supplies one connection, and `URLSessionSpeedTransport` implements it.

### Support

- `WakeSchedule` decides which jobs run at a wake and when the next wake is. It is a plain value without a timer. `WakeClock` runs it on one timer of the main queue.
- `PowerMonitor` reports changes between charger, battery and Low Power Mode. macOS sends these events, so nothing is polled. `PowerState` has the rules.
- `HistoryAccumulator` turns readings into points of 15 seconds, and `HistoryMerge` many points into a few. `HistoryStore` keeps points and events in two files and answers queries.
- `StatsLog` appends to a file with one JSON object in each line, repairs it and drops old lines. It does not know the contents. `StatsLogReader` searches such a file without a lock. `statsevents.swift` defines the fields of the stats file.
- `ProbeLog` condenses probe results for the diagnostic log, and `DiagLog` writes and rotates that file.
- `Watchdog` checks resource limits and the main thread, and restarts the app as a last resort.
- `Configuration` has the limits and intervals. Each part gets its section as a value, so tests can replace it. See [Configuration](DEVELOPMENT.md#configuration).
- `constants.swift` has names that several components share, such as hosts, HTTP headers and the columns of `nettop`.

### UI

- `StatusBarRenderer` draws the menu bar item: an icon, or numbers. `MenuBarStyle` is the choice of the user.
- `MenuReadout` has the kind, heading, value, details and score of a row, and its text for VoiceOver. The views decide layout and color from the kind and the score, so a new wording does not change them. The command line modes print the same value.
- `Overview` has the readouts for the upper part of the window, and `OverviewPane` draws them. `HistoryModel` turns points and events into everything that the lower part shows. `HistoryFeed` decides when to read. `HistoryWindowController` owns the window, and `HistoryView` draws it.
- `Notifier` is the only file that uses the UserNotifications framework. It holds no rules.

### Shared

Types that several parts agree on: activity levels, Wi-Fi readings and their rating, history points and events, and the diagnosis. `SampleHistory` is invented data for tests and UI work.

## Substitution points

Network access goes through `LiveProbes.Transport`, `SpeedTransport`, `HTTPConnection` and the probe function of `LocalProbeSession`. The radio goes through `WiFiClient` and `WiFiRadio`. Tests replace these, and need no network and no radio. A replacement must keep the timeouts, the count of bytes, cancellation and cleanup.

The enums for protocols and outcomes are used in exhaustive switches on purpose. A new case then forces a look at every place that names or judges it.

## Website checks

[HOW-IT-WORKS](HOW-IT-WORKS.md#website-checks) has the rules of a check. `httpmessage.swift` holds the request text, the reply parser, the deadline and the meaning of every error. `httpfetch.swift` holds what needs Network.framework or the DNS service of macOS, and decides nothing.

The HTTPS fallback over IPv4 and the speed test use URLSession. These checks do not, because it cannot force IPv4 or IPv6 and may reuse a connection. No entitlement and no `Info.plist` key is needed. App Transport Security does not cover Network.framework, so plain HTTP to `captive.apple.com` is allowed.

- A request is HTTP/1.1 with `Connection: close`, `Cache-Control: no-cache` and `Accept-Encoding: identity`. A random number in the address keeps caches out.
- Website checks send `User-Agent: Mozilla/5.0 (compatible; Beacon)`. The login page check sends `CaptiveNetworkSupport/1.0 wispr`, as macOS does.
- Headers have the same limit of 64 KB as the content.
- Network.framework does not give up when it cannot connect. It waits for the network to change. A check says what is true now, so waiting ends it at once, and it counts as failed.
- Network.framework also says nothing about a DNS server that stays silent. If time runs out before there is a connection, the check asks macOS for the name once, for at most one second. No answer means that the name was not found. A network that works never pays for this. The lookup has a queue of its own, because the DNS service of macOS can hold a caller for a minute when it hangs.
- Before a failure counts, Beacon opens and closes a socket. If that fails, the check is unmeasured, because a lack of descriptors can look like many other errors.
- After its deadline a fetch gets 2 seconds to report its end. Then the check is unmeasured.
- The login page check does not ask how a reply ended. Half a login page is still a login page, and it can have any encoding.

[LOGS](LOGS.md#probe-results) lists every outcome.

`curl` still runs in three cases:

- Every check, while System Settings has a proxy. A proxy that is down could otherwise look like a network that is down.
- One check, when its connection went through a proxy anyway or macOS did not report how it connected. Nothing was sent on that connection.
- The latency fallback over IPv6. It connects to an address and not to a name. It is not confirmed that Network.framework checks a certificate for that.

The first case may be more careful than necessary. To find out, build once with `HTTPFetch.proxyIsConfigured` always false. Then try the two [checks with a proxy](DEVELOPMENT.md#after-a-change-to-one-part). If all website checks stay `ok`, the report of each connection is enough, and the rule can go.

## Wi-Fi

`CoreWLANSource` implements `WiFiSource`. The check of the network and `WiFiMonitor` share one instance, so there is one way to read the radio. `RadioReader` decides which requests a reading needs, and `WiFiMapping` turns CoreWLAN values into the types of Beacon. Both work on small protocols, so tests need no radio.

Each value is a separate request to the Wi-Fi service. A reading takes 5 while the Mac stays on one access point or has not joined a network. It takes 7 without Location access, 9 after a change and once a minute, and 1 while Wi-Fi is off.

`WiFiMonitor` has no timer. Only one reading is under way at a time. A change that macOS reports during a reading causes exactly one more.

CoreWLAN runs on one serial queue and not on the main thread:

- Each value is a synchronous request to another process. A slow answer on the main thread would freeze the menu, and the watchdog would restart the app.
- [`CWWiFiClient` calls its delegate on a background queue](https://developer.apple.com/forums/thread/11307?page=2), and the header tells the delegate to ask for the values there. The headers do not ask for the main thread.
- [Stats](https://github.com/exelban/stats/blob/master/Modules/Net/readers.swift) and [Chromium](https://github.com/chromium/chromium/blob/main/components/wifi/wifi_service_mac.mm) also read away from the main thread.
- Apple does not promise that several threads may ask at the same time. That is why there is only one queue.

| If the Wi-Fi service does not answer | Beacon |
| --- | --- |
| The connection is interrupted | CoreWLAN reconnects. Beacon reads at once, because a change in between was not reported. |
| The connection is closed for good | The next reading makes a new client, at most every 30 seconds. Until then there is no reading, because an empty answer would look like Wi-Fi off. |
| macOS refuses the events | Readings go on as scheduled. Beacon asks for the events again once a minute. |
| A request takes long | Readings that fall due in the meantime are left out. After 10 seconds the diagnostic log gets a warning. After 30 seconds the last signal no longer counts. |

The SDK on the build machine can be older than the Mac that runs Beacon. The CoreWLAN enums are therefore mapped by raw value. Wi-Fi 7 is raw value 7. An unknown channel width is left out. The macOS 26.5 SDK has none for 320 MHz, and [Apple lists no Mac that uses it](https://support.apple.com/guide/deployment/dep268652e6c/web).

## History

[LOGS](LOGS.md#history-files) describes the two files.

### Points

Points start at whole multiples of 15 seconds on the wall clock, so they line up again after a restart. Wi-Fi readings and probe results arrive separately, and one can come just after the other has begun a new point. A time that is up to 15 seconds too early therefore counts in the open point. Any other time outside the point closes it. That covers sleep and a clock that was set forward or back.

### Writing

Points wait in memory until they cover a minute, and one append writes them. If no more points follow, a timer writes the rest a minute after the first one came. While Beacon measures, the next points come before that, so the timer does not wake the Mac.

### Finding a range

Lines are in time order, so a binary search over the file finds the start of a range in about 13 small reads. A clock that was set back breaks this order. A line that is older than one above it therefore also names the newest time above it, in `after`. The search uses the later of the two times and never skips too much.

### Merging

A week has up to 40,320 points, and a chart has room for a few hundred. Equal buckets alone would reach across gaps. An outage of a minute would vanish in an average of half an hour. So `points(in:maxPoints:)` works like this:

1. All merged points get one round length, such as 5 or 30 minutes, and start at multiples of it. They stay in place while the range moves on. If a range begins inside a merged point, that first part can join the next one.
2. A merged point is cut at every gap and at both ends of an outage. An outage here means a health average below 50, or a loss above 0.5 if there is no health. It is also cut where the Wi-Fi values or the probe values stop or start for a minute or more.
3. Cuts need points too. If they do not fit, all merged points get longer.
4. If the cuts alone are too many, the shortest gaps and outages go, all of the same length together. If only some of them went, the days that keep theirs would look worse than the others.

Averages are weighted by time and skip empty values. The weakest signal stays the minimum. Events are never merged or left out, so the window always knows every outage.

The day asks for 400 points and the week for 500. 288 and 336 would be just enough for 5 and 30 minutes a point, without room for gaps and outages. In four simulated weeks, 500 points kept every outage. With 336 points, one week lost 34 of its 160 outages.

### Threads

| Call | File work | Where to call it |
| --- | --- | --- |
| `HistoryAccumulator.add`, `finish` | None | On one thread, for example main |
| `HistoryStore.init` | None | Anywhere |
| `HistoryStore.record` | None. A queue of the store writes later. | Anywhere, also on main |
| `HistoryStore.points`, `events` | Reads, and waits for a write that is under way | Off the main thread |
| `HistoryStore.flush` | Writes, and returns when that is done | Off the main thread, except at quit |

### Size and speed

These values are from a release build in a Linux container that other builds were using. The data is 30 days without sleep.

| What | Result |
| --- | --- |
| Size | 602 kB a day, 18.1 MB for 30 days |
| Kept at the limit of 24 MB | 35 to 40 days without sleep |
| Query for the last hour, day and week | 1 to 5 ms, 27 to 50 ms, and 0.19 to 0.35 s |
| Query for 30 days | 0.8 to 1.4 s |
| Extra memory during the query for a week | 12 to 14 MB, given back afterwards |
| One write of four points | 0.06 ms |
| Dropping old lines | 25 ms, about every four days |

30 days need 18.1 MB, and 90% of 24 MB is 21.6 MB. That leaves room for longer values. The file of events keeps at least 14,000 roams, which is about 400 a day. Plain JSON decoding is fast enough, so there is no parser of our own and no cache.

## Window

macOS hides a menu bar item that has no room, and tells neither the user nor the app. On a Mac with a full menu bar, opening Beacon had no visible effect at all. So opening it always opens the window, also when it runs already, and it has an icon in the Dock. The item starts as an icon, because numbers need more than twice the room.

`MenuBarPlace` finds out whether the item has room, and the window says so if not. An item that has none is hidden and left of the row, for example behind the notch. A menu bar that hides itself hides the item too, but the item keeps its place in the row. In the first ten seconds every item looks hidden, so nothing is said then.

The window, its views, the data and the timer exist only while the window is open. While it is open but hidden, there is no timer either, and the upper part gets no new values. `HistoryFeed` runs one read at a time on its own queue. It drops a result for a range that is no longer selected.

Two cases open no window, because nobody asked for one. macOS marks the event that opens a login item, and the watchdog passes `--no-window` to the copy that it starts.

`LSUIElement` in `Info.plist` starts Beacon without a Dock icon, and `updateDock` then changes the activation policy. Without the choice **Show Beacon in the Dock**, it is `.regular` only while a window is open. This needs some care:

- Beacon is not the active app when its menu closes. `NSApp.activate()` alone may leave the window behind the active app. The controller therefore uses `activate(ignoringOtherApps:)` and `orderFrontRegardless()`.
- The window handles Command-W in `performKeyEquivalent(with:)`, so that it does not depend on the main menu.
- An app stays active without a window, and the keyboard would then go nowhere. When the last window closes, which can also be the About panel, Beacon hides itself. The previous app then becomes active again.
- The window opens on the current desktop, also beside an app in full screen.
- **Menu** in the window opens the menu at the pointer, because the item in the menu bar may have no place on the screen.

The charts have their own rules:

- They hide the axes of Swift Charts. Labels of different width would move the plots, and one time would not stand at the same place in all three.
- The rule of the pointer is drawn above the plots, so a move of the pointer does not draw the charts again.
- Nothing depends on color alone. Each outage also has a solid bar, and roams and changes of network differ in their dashes. VoiceOver reads the numbers, the lines and the events.
- Each point has its own identifier in the whole chart. Swift Charts on macOS 27 can [lose lines](https://developer.apple.com/forums/thread/848280) when points of different lines share one.
- There is no condition inside a `Chart`. Apps built with an early macOS 27 SDK [could crash](https://developer.apple.com/documentation/macos-release-notes/macos-27-release-notes) on them. The model gives an empty list instead.

## Notifications

`AlertPolicy.update` runs with every tick, also while notifications are off. It then knows what is going on, and drops an alert at the moment it is due. Turning notifications on again cannot replay it. All news about the connection has one identifier, so macOS replaces the old notification with the new one. Weak Wi-Fi has its own identifier.

| Topic | What Beacon does |
| --- | --- |
| No app bundle | `UNUserNotificationCenter.current()` [ends the process](https://developer.apple.com/forums/thread/724249) in a command line tool or a test. `Notifier` asks for it only in an `.app` with an identifier. |
| Signature | [Apple's guide](https://developer.apple.com/documentation/usernotifications/asking-permission-to-use-notifications) names no entitlement and no `Info.plist` key for local notifications. An ad hoc signature is enough for other apps. |
| Permission | macOS asks at the first request and [never again](https://developer.apple.com/documentation/usernotifications/unusernotificationcenter/requestauthorization(options:completionhandler:)). It does not report a later change, so the menu asks for the present state when it opens. |
| Click | The [delegate](https://developer.apple.com/documentation/usernotifications/unusernotificationcenter/delegate) must be set before the app has finished launching. macOS keeps only a weak reference to it. |
| Beacon in front | macOS shows nothing unless the delegate asks for it, so `Notifier` does. |
| System Settings | Apple does not document the address of the notification page of an app. If a later macOS changes it, another page opens. |

## App Nap

macOS can slow down an app that is not in front, has drawn nothing visible lately, plays no sound and holds no activity ([Apple's guide](https://developer.apple.com/library/archive/documentation/Performance/Conceptual/power_efficiency_guidelines_osx/AppNap.html)). Its timers then fire late. A visible menu bar item [counts as a window](https://asciiwwdc.com/2013/sessions/209). It is hidden behind an app in full screen, in a menu bar that hides itself, behind the notch and while the display sleeps.

Beacon therefore calls `beginActivity` once at launch, with `.userInitiatedAllowingIdleSystemSleep`, and keeps the result. This [keeps the app out of App Nap](https://developer.apple.com/library/archive/documentation/Performance/Conceptual/power_efficiency_guidelines_osx/PrioritizeWorkAtTheAppLevel.html). The Mac can still sleep, and macOS can still join timers.

| Alternative | Why not |
| --- | --- |
| `.userInitiated` | It keeps the Mac awake. |
| `.background` | It makes App Nap more likely. |
| `.latencyCritical` | It asks for exact timers, which costs energy and which Beacon does not need. |
| `NSAppSleepDisabled` in `Info.plist` | Apple does not document it. |

## Deliberate limits

- `AppDelegate` is a broad point of integration, also after the menu and the speed test got files of their own. A second frontend or a much larger menu would justify separate presenters.
- Some texts stay on result types, such as health labels and descriptions of the speed test.
- The diagnostic log, the probe log, the route cache and the shared ping socket exist once in the process by design. They are not passed to every calculation.
- A history query reads from the start of its range to the end of the file. After a change of the clock, later lines can be older. An hour of last month therefore costs as much as the whole month.
- After the clock was set far ahead and corrected, queries read everything since then, until those lines are dropped. The result is correct and takes one to two seconds in the worst case.
- If the app crashes while it drops old lines, a `.stats-….tmp` file of up to 22 MB for the history can stay in its folder. A later start removes it.
