# Development

- [Building from source](#building-from-source) and [command-line modes](#command-line-modes)
- [Project layout](#project-layout) and [configuration](#configuration)
- [Testing](#testing) and [checks on a real Mac](#checks-on-a-real-mac)
- [Code signing](#code-signing)

## Building from source

You need macOS 14 or later, Python 3 for the build scripts, and the Xcode Command Line Tools (`xcode-select --install`). The full Xcode app is not needed. The tests use Swift Testing, which comes with Swift 6 or later.

In the SDK of macOS 27, some parts of SwiftUI are macros that only Xcode can expand, for example `@State`. Do not use them. GitHub builds the app with the Command Line Tools alone, so such a macro fails there.

```bash
git clone https://github.com/yunguid/beacon.git
cd beacon
make run
```

| Command | What it does |
| --- | --- |
| `make build` | Builds the optimized universal binary `build/Beacon` |
| `make app` | Builds and updates `Beacon.app`. It is signed ad hoc unless `SIGN_ID` is set. |
| `make run` | `make app`, and then opens the app. If Beacon already runs, quit it first. Otherwise the old copy stays. |
| `make test` | Runs the Swift Testing suites, which need no internet. See [Testing](#testing). |
| `make test-build` | Tests the build scripts with a tiny Swift program |
| `make check` | Builds, runs `./build/Beacon --sample` and checks that its last line is valid JSON. It uses the internet. |
| `make launch-check` | Builds the app, opens it, waits until it has measured the connection, and quits it. Quit your own Beacon first. |
| `make dist` | Builds and signs the app, packs `dist/Beacon-<version>.zip` and prints its SHA-256 |
| `make notarize` | Packs the app, sends it to Apple for notarization, staples it and packs it again. It needs a signing identity and stored credentials. |
| `make icon` | Makes `Resources/AppIcon.icns` from the icon script when needed |
| `make clean` | Removes `build/`, `.build/`, `Beacon.app/` and `dist/` |

The default build is for `arm64` and `x86_64`, with macOS 14.0 as the oldest version. You can set `ARCHS`, `MIN_OS`, `SWIFT_FLAGS`, `SWIFT_TEST_FLAGS`, `SWIFTC`, `SWIFT_JOBS`, `MACOS_SDK`, `SIGN_ID` and `CODESIGN_TIMESTAMP` on the command line of `make`.

### Incremental builds

`make app` compiles only what has changed. An unchanged build does nothing, and an edit in one file compiles that file for each architecture. [The Swift driver](https://github.com/swiftlang/swift/blob/main/docs/Driver.md#incremental-builds) decides what to compile again. The objects are in `build/objects/<architecture>/`.

- Another compiler, SDK, deployment target or set of flags drops the old objects. A source file that is added, removed or renamed starts a rebuild. So does a deleted output.
- A new binary is moved into place in one step, so a running copy can finish with the old one.
- `scripts/run-if-stale.py` compares times in nanoseconds. The `make` 3.81 of macOS compares whole seconds and can miss quick edits.

For a local build, `make app ARCHS=arm64` or `make app ARCHS=x86_64` builds one architecture. Keep both for `make dist` and releases. `make clean` is not needed for ordinary edits.

## Command-line modes

The binary in the app has command-line options without a menu. They print their result and add nothing to the files of Beacon.

| Option | What it does |
| --- | --- |
| `--sample` | Runs one round of probes. It prints a summary, a `probe:` line with the details, a `wifi:` line and a JSON object. The JSON is always the last line. It skips the router and asks for no permission, so names can be missing. |
| `--speedtest` | Runs the speed test of the menu and prints progress and the full result. `--low-data` uses the budget of 8 MB. This mode does not detect a metered network and has no pause between tests. |
| `--local-sample` | Finds the router and sends twenty probes, three seconds apart. It prints the protocol, score, loss, jitter and median latency. It needs Local Network access. If the router changes during the run, the result is discarded. |
| `--local-probe` | Tries ICMP, DNS, TCP 443, TCP 80 and DHCP INFORM once each, even if ICMP works. It prints times, timeouts and reasons. No lease is renewed and no setting applied. |
| `--version`, `-v` | Prints the Beacon version and exits. |
| `--help`, `-h` | Prints the list of command-line options and exits. |

```bash
Beacon.app/Contents/MacOS/Beacon --sample
```

If you pass several options, the first one counts in the order `--help`, `--version`, `--sample`, `--local-probe`, `--local-sample`, `--speedtest`. An unknown `--` option prints an error to stderr and exits with status 2 instead of starting the app. Without a command-line option, the app starts. `--no-window` keeps its window closed.

## Project layout

```text
Sources/Beacon/
  App/          App lifecycle, menu, window, Dock and command line
  Monitoring/   Probes, router protocols, health, Wi-Fi, fault finder, alert rules,
                traffic by app and speed tests
  Shared/       Types that several parts agree on
  Support/      Configuration, timer, power source, history store, logs, helpers and watchdog
  UI/           Menu bar item, menu rows, content of the window and notifications
Resources/      App metadata, entitlement and icon
Tests/          Swift Testing suites
docs/           Documentation
scripts/        Build scripts with their tests, and the icon script
```

The Makefile and the Swift package find every Swift file under `Sources/Beacon/` by themselves. [Architecture](ARCHITECTURE.md) says which component does what.

## Configuration

All limits and intervals are values in the types below. Each has one instance in `Configuration`, such as `Configuration.alerts`. They are compiled in, so edit the file and build again. There is no settings file. The choices of the user are in `UserDefaults`.

| Type | File | Contents |
| --- | --- | --- |
| `MonitoringConfig` | `Support/Configuration.swift` | Probe intervals at full speed and timeouts, freshness of results, router protocols, rates, caches, warnings and reconnects |
| `HealthConfig` | `Support/Configuration.swift` | Name of the model, calibration of delay and loss, weights, outliers, window, start and smoothing |
| `SpeedTestConfig` | `Support/Configuration.swift` | Data budgets, connections, request sizes, ramp-up, stability, timeouts and pauses |
| `LoggingConfig` | `Support/Configuration.swift` | Intervals and sizes of the stats file and the diagnostic log, and the heartbeat |
| `ReliabilityConfig` | `Support/Configuration.swift` | Limits of the watchdog, restart, deadlines for helpers and cleanup of old files |
| `ActivityConfig` | `Shared/ActivityLevel.swift` | Intervals of each [activity level](HOW-IT-WORKS.md#activity-levels), and whether it measures the traffic of apps |
| `WakeConfig` | `Support/wakeschedule.swift` | How early or late a job may run to share a wake |
| `TroubleConfig` | `Monitoring/liveprobes.swift` | Which signs bring back full speed and for how long, and when trouble counts as lasting |
| `AppSamplingConfig` | `Monitoring/appbandwidth.swift` | Length of the first measurement and the delay after the menu opens |
| `HTTPFetchConfig` | `Monitoring/httpmessage.swift` | Size limits for replies, the wait for a missing DNS answer, and the `User-Agent` of the website checks |
| `SignalQualityConfig` | `Shared/WiFiTypes.swift` | Limits of signal and noise for each rating |
| `WiFiSamplerConfig` | `Monitoring/wifisource.swift` | Time limit for a roam, reuse of names, spacing of new connections to the Wi-Fi service, and the limit for a slow reading |
| `FaultFinderConfig` | `Monitoring/faultfinder.swift` | Limits of loss and delay for naming a place, and how long a problem must last |
| `AlertConfig` | `Monitoring/alertpolicy.swift` | Waiting times, repeat times and the hourly limit for notifications |
| `ConnectionWatchConfig` | `Monitoring/connectionwatch.swift` | How soon a lost link must be back on another network to count as a move and not as an outage |
| `HistoryStoreConfig` | `Support/historystore.swift` | Length of a history point, write interval, size limits, memory limit while the disk refuses writes, and what merging keeps apart |
| `HistoryWindowConfig` | `UI/historymodel.swift` | Points and refresh interval of each range, and the limits for gaps, outages and small marks |

`SpeedTestConfig` has two instances, `.standard` and `.lowData`. Some values are calculated from others, such as the interval of healthy website checks. Constants such as `Health.window` only repeat a value from here.

Types take their configuration as a parameter, so a test can change it:

```swift
var config = Configuration.health
config.window = 30
var tracker = LocalHealthTracker(config: config)
```

A reset of a tracker keeps its configuration. If you change the calibration of the score, also change `HealthConfig.model` and [the explanation](HOW-IT-WORKS.md#the-score). Layout, fonts and formats stay beside the code that uses them.

## Testing

`make test` runs every suite, one test at a time. On the Macs of GitHub it takes about four minutes, with the build.

Do not run the whole suite in parallel. Some tests block a thread, and others measure real time. Swift runs tests on one thread for each core, so in parallel the tests hold each other up. On a Mac with few cores they can wait for each other for ever.

`make test SWIFT_TEST_FLAGS="--filter FaultFinderTests"` runs a part of the tests. Never set `TEST_FLAGS`. The Makefile keeps the paths of Swift Testing in it.

The tests need local sockets and processes, so run them outside a strict sandbox. No test needs the internet or runs a real speed test. Some use the real system:

- The ICMP tests ping `127.0.0.1` and the documentation address `192.0.2.1`, which never answers. That ping may leave the Mac.
- The router protocol tests use sockets on the same Mac for DNS, TCP and DHCP replies.
- `SystemConnectionTests` make real connections to small servers on the same Mac. They cover silence, a closed connection, an endless page, an unknown name and a certificate that nobody trusts.
- The process tests start small helpers and look for leaks with `heap(1)`. If you use `leaks Beacon` yourself: on a GitHub Mac with macOS 26 it found 19 KB that App Intents, a part of macOS, leaves behind at the start. The number did not grow.
- `HistoryWindowTests` open the real window of Beacon for a moment.

`ProbeRhythmTests` run the real scheduler, router session, health trackers and timer rules on a simulated clock and network. `ConnectionWatchTests` and `AlertPolicyTests` play written timelines and compare the full list of outages and alerts. When you change a rule for notifications, add the timeline that shows why. `AppSamplingTests` run the whole life of `nettop` against a small script.

Newer Command Line Tools keep a plugin of Swift Testing where the compiler does not look for it. `make test` passes that folder itself. If the compiler still misses `TestingMacros`, try `make test SWIFT_TEST_FLAGS="--no-parallel --build-system native"`.

### Changing the fault finder

`FaultFinderTests` follow [the table of places](HOW-IT-WORKS.md#where-a-problem-is) row by row, so change the table, the test and the code together. A second test goes through all combinations of inputs and checks each answer against what the evidence supports. The simulations at the end use random loss. In ten runs of each fault, no run may name a wrong place, and nine must name the right one in time.

A change can look right and still make the answers worse, because loss is random. These are results of 100 simulated runs for each fault, on mains power. “Right” and “wrong” are shares of the time that the fault lasted.

| Fault | Right | Wrong | Named after (half of the runs, nine of ten) |
| --- | --- | --- | --- |
| Link loses 10% | 73% | 0% | 144 s, 276 s |
| Link loses 20% | 90% | 0.1% | 81 s, 144 s |
| Link loses 40% | 90% | 0% | 42 s, 75 s |
| Internet loses 10% | 65% | 0% | 226 s, 367 s |
| Internet loses 20% | 87% | 0% | 121 s, 155 s |
| Internet loses 20%, link 2% | 84% | 0.1% | 118 s, 213 s |
| Internet delay of 300 ms | 88% | 0% | 62 s, 158 s |
| Outage of 90 s, link or internet | 75 to 77% | 0% | 21 s, 24 s |
| Internet loses 20%, router known to drop 10% to 40% | 0%, always “not clear” | 0 to 0.5% | |
| Internet loses 20%, router drops 30% from the start | 0% | 90% | |

On battery the probes are further apart until there is trouble, so loss of about 10% is named less often.

These limits in `FaultFinderConfig` come from the same simulations:

| Limit | Value | Reason |
| --- | --- | --- |
| `loss` | 3% | One lost internet ping reads as just under 3%. |
| `delayPenalty` | 10% of the score | That is about 380 ms of delay, or 100 ms with 140 ms of jitter. Normal connections stay far below. |
| `endShare` | 0.6 | With one limit for start and end, the row changed five times as often at 300 ms. It then named the place only half of the time. |
| `margin` | 0.35 | About three lost router probes. With 0.25, chance named a wrong place more often. With 0.45, naming took about a quarter longer. |
| `ownLossHalfLife` | 3 minutes | With 10 minutes Beacon learned too slowly how much a router usually drops. With 1 minute, normal loss made good routers look unreliable. |
| `holdFor` | 10 seconds | With 5 seconds the row changed two to three times as often under heavy loss. |

## Checks on a real Mac

Tests cannot show whether macOS behaves as expected. This list can. [The first hour](#the-first-hour) has the checks that could show a serious mistake, and half of it is waiting. [The comparison with NetMenu](#compare-with-netmenu) takes another hour and needs nobody. Then there is [a list for the next days](#over-the-next-days), and one for later, [after a change to one part](#after-a-change-to-one-part).

You need a MacBook with macOS 14 or later, Wi-Fi, and a router whose internet cable you can unplug. On another Mac, skip the checks with a lid and a battery.

If something differs from the text, write down the number of the check, the time, and the lines of the log around it. The times in the log are in UTC. The log contains network names and identifiers of access points. Remove them before you publish anything.

### The first hour

1. **The tests pass.** Get the code and run them. That takes a few minutes, and a window of Beacon may appear for a moment.

   ```bash
   git clone https://github.com/yunguid/beacon.git
   cd beacon
   make test
   ```

2. **The website checks work.** Run `make check`. The `probe:` line has `www.fastly.com=ok`, `www.google.com=ok` and `portal=internet`. The `wifi:` line has a rating and the values of your Wi-Fi.

3. **Beacon starts.** Open a second Terminal window for the log and leave it open. The file does not exist yet, so the command waits for it.

   ```bash
   tail -F ~/Library/Logs/Beacon/Beacon.log
   ```

   Run `make run` in the first window. The window of Beacon opens, and its icon is in the Dock. macOS asks for Location, and after your answer for Notifications. From macOS 15 it also asks for access to the local network, before or after one of these. Allow all three. The question about Notifications comes as a notification. Until you answer it, the log can say `notification permission: blocked`. Within about 15 seconds the window shows **No problem found.** and two scores. The log says `location access: granted` and `notification permission: allowed`.

4. **The menu is right.** Click the icon in the menu bar. If macOS hides it, the window says so, and its button **Menu** opens the same menu. On a good connection the first row says **No problem found.** and both scores are near 100%. The Wi-Fi row has a rating and two lines of values. If **Local router** is unavailable, look in **System Settings → Privacy & Security → Local Network** whether Beacon is allowed. Then start a large download in a browser and leave the menu open. After about four seconds **Top apps** names the browser.

5. **An outage is found.** Unplug the cable that brings the internet into your router, so that Wi-Fi stays connected. Note the time. Within about 30 seconds the score is 0%, and the first row says that the internet connection is down. **Local router** stays good. Within about a minute one **No internet connection** comes. If the first row asks for a login instead, your router shows a page of its own while it is offline. Write that down.

6. **The history has the same outage.** Click the notification. The window comes to the front and shows the outage from the moment when you unplugged the cable, not from the notification on. Its row says **Still going**. Plug the cable in. About 20 seconds after the internet works, one **Back online** comes, and the outage gets its end.

7. **A silent DNS server is named.** The first command shows your present DNS servers, so write them down if there are any. The second one names a server that never answers. The third one makes macOS forget the names that it knows, and asks for your password.

   ```bash
   networksetup -getdnsservers Wi-Fi
   networksetup -setdnsservers Wi-Fi 192.0.2.1
   sudo killall -HUP mDNSResponder
   ```

   Within about a minute the first row says that DNS is not working, and the log has `no DNS answer` for the websites. No notification comes in the first three minutes, because Beacon waits longer when an outage follows another one. Now put the setting back. If you had servers of your own, name them instead of `Empty`. The score is back within a minute.

   ```bash
   networksetup -setdnsservers Wi-Fi Empty
   ```

   If macOS does not know the service `Wi-Fi`, look for its name with `networksetup -listallnetworkservices`. If it wants administrator rights, put `sudo` in front.

8. **Wi-Fi off is no outage.** Switch Wi-Fi off for a minute. The Wi-Fi row says **Off** at once, and the first row says that Wi-Fi is off. No notification comes. Switch it on again. Within seconds the latency is back.

9. **Sleep is no outage.** Close the lid for ten minutes and open it. The latency is back within seconds, and no notification comes. The history shows a gap for that time and no outage.

10. **Beacon goes on while it is hidden.** Put another app in full screen for ten minutes, such as a video. Then run this command. It prints one line for every minute, with about 20 replies in each.

    ```bash
    grep summary ~/Library/Logs/Beacon/Beacon.log | tail -n 10 | sed -E 's/ .*(1\.1\.1\.1 reply ×[0-9]+).*/ \1/'
    ```

11. **On battery it does less.** Unplug the charger, close the menu and wait three minutes. The same command now shows about 6 replies in the last lines.

12. **The closed menu starts no helpers.** Run this command and leave the menu closed for a minute. No number stands behind the two names, unless another program uses `curl`. Open and close the menu quickly 20 times. There is never more than one number behind `nettop`, and it is gone within a second after the menu closed. Stop the command with Control-C.

    ```bash
    while sleep 0.2; do echo nettop: $(pgrep -x nettop) curl: $(pgrep -x curl); done
    ```

13. **The window comes back and gives the keyboard back.** Close the window and run `open Beacon.app`. The window opens in front of the Terminal. Press Command-W. The window closes, and what you type goes into the Terminal again. The same works in any other app, with a click on the icon in the Dock and with **History…** in the menu.

14. **The speed test is plausible.** Click **Run speed test**. The menu stays open, and the result comes after 5 to 30 seconds. It is close to what `speed.cloudflare.com` shows in a browser.

### Compare with NetMenu

15. **Beacon needs at most half of the processor time.** The last commit of NetMenu is part of this repository.

    ```bash
    git worktree add ../netmenu c6a9bd0
    make -C ../netmenu app ARCHS=$(uname -m)
    ```

    Quit Beacon, connect the charger and leave the menu closed. Run one app at a time, each for half an hour on the same network, while the Mac does the same work or none. NetMenu asks for its own permissions. Allow them too.

    ```bash
    open ../netmenu/NetMenu.app && caffeinate -i -t 1900
    grep heartbeat ~/Library/Logs/NetMenu/NetMenu.log | tail -n 1
    ```

    Quit NetMenu, and do the same with Beacon.

    ```bash
    open Beacon.app && caffeinate -i -t 1900
    grep heartbeat ~/Library/Logs/Beacon/Beacon.log | tail -n 1
    ```

    In both lines, add the percentages behind `cpu` and `helpers_cpu`. The sum for Beacon is at most half of the sum for NetMenu. On GitHub Macs, which have no Wi-Fi, it was 42% of it with macOS 26 and 29% with macOS 15. Then remove the copy. The records of NetMenu are in `~/Library/Logs/NetMenu` and `~/Library/Application Support/NetMenu`.

    ```bash
    git worktree remove --force ../netmenu
    ```

### Over the next days

Leave Beacon running, and look at these when they happen:

| When | What should happen |
| --- | --- |
| After a night, and again after a week | In the [`heartbeat` lines](LOGS.md#heartbeat) of the log, `fds`, `threads` and `footprint` stay level. |
| After a day in which the Mac slept many times | No **Connection keeps dropping** came, and the history shows no outage just after a wake. |
| In a hotel or a cafe | Before you sign in, the first row asks for a login, and after two minutes one **Login needed** comes. After you sign in, **Back online** follows. |
| When you walk from one access point to another | The log has one `roam` line for each move. The score and the peak go on. |
| When you sit far from the router | After five minutes with a Weak signal, one **Weak Wi-Fi signal** comes. |
| When you change to a cable, a phone or a VPN | The latency is back within seconds. The history shows a change of network and no outage. |
| When the internet really fails | One notification comes, and the history has the right times and place. |
| After you have built a new version | Write down which permissions macOS asks for again. [Code signing](#code-signing) has the remedy. |
| Always | Each notification was worth it. If not, write down which one. |

### After a change to one part

These checks matter only when that part has changed. Some change settings of macOS, and the text says how to put them back.

| Part | What to do | What to expect |
| --- | --- | --- |
| Proxy | Name a proxy that does not work: `networksetup -setwebproxy Wi-Fi 127.0.0.1 9` and `networksetup -setsecurewebproxy Wi-Fi 127.0.0.1 9`. At the end run `networksetup -setwebproxystate Wi-Fi off` and `networksetup -setsecurewebproxystate Wi-Fi off`. | Browsers fail, but all website checks in the log stay `ok`. The command from check 12 shows `curl`, and no longer after the end. |
| Proxy script | `networksetup -setautoproxyurl Wi-Fi http://127.0.0.1:9/proxy.pac`, and at the end `networksetup -setautoproxystate Wi-Fi off` | The same |
| iCloud Private Relay | Switch it on. | All checks stay `ok`. If `curl` shows every 15 seconds, the results are right, but each check costs a process. |
| IPv6 | `networksetup -setv6off Wi-Fi`, and at the end `networksetup -setv6automatic Wi-Fi` | The IPv6 checks say `FAIL(no IPv6 route,0.00s)`, the IPv4 checks stay `ok`, and the menu shows no warning. |
| Login page | [Imitate one](#imitate-a-login-page) | The log says `portal portal` within half a minute. The score stays, because websites still load. |
| Reading Wi-Fi | `sudo killall airportd`. Wi-Fi can drop for a moment. | The log has a `[wifi]` line about the service, and the Wi-Fi row goes on. |
| Pings | Switch Wi-Fi off and on, and let the Mac sleep. | The latency comes back, and the log does not repeat warnings with `[icmp]`. |
| Window | Try light and dark mode and a small and a large window, and move the pointer over the charts. | No text is cut off. The upright line stands at the same time in all three charts. |
| Permission for notifications | Block Beacon under **System Settings → Notifications** and open the menu. | Above **History…** is the row **Notifications are blocked in System Settings…**, and a click opens that page. |
| Click on a notification | Quit Beacon, then click an old notification of it. | Beacon starts and opens its window. |
| Icon in the menu bar | Open **Options** and try each choice under the **Menu bar** section header. Then open so many apps with an icon there that macOS hides the one of Beacon. | The icon and the numbers change at once. The window then says that the menu bar has no room, and **Menu** opens the menu at the pointer. |
| Dock and login | Turn off **Show Beacon in the Dock** and close the window. Then add Beacon to the login items of macOS and log in again. | The icon in the Dock goes with the window and comes back with it. After the login no window opens. |

#### Imitate a login page

```bash
mkdir -p /tmp/portal && echo "Please sign in" > /tmp/portal/hotspot-detect.html
printf '127.0.0.1 captive.apple.com\n::1 captive.apple.com\n' | sudo tee -a /etc/hosts
sudo python3 -m http.server 80 --bind 127.0.0.1 --directory /tmp/portal
```

Stop the server with Control-C and remove both lines. The log says `portal internet` again.

```bash
sudo sed -i '' '/captive.apple.com/d' /etc/hosts
```

## Code signing

macOS ties the permissions of an app to its signature. Builds are signed ad hoc by default (`SIGN_ID=-`), and such a signature changes with every build. macOS can therefore ask for the permissions again. An identity of your own keeps the signature stable:

1. Open **Keychain Access → Certificate Assistant → Create a Certificate**.
2. Name it `beacon-selfsign` and set the type to **Code Signing**.
3. Build with `make run SIGN_ID=beacon-selfsign`.

Local builds with `SIGN_ID=beacon-selfsign` work offline because the Makefile omits `--timestamp` for non-Developer ID certificates. Developer ID builds still include `--timestamp`, and you can set `CODESIGN_TIMESTAMP` to override this default.

With `SIGN_ID` the app gets the [hardened runtime](https://developer.apple.com/documentation/security/hardened-runtime), which Apple requires for notarization. It closes access to Location, and macOS then refuses it without a question. `Resources/Beacon.entitlements` opens it again.
