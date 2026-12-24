# Development

- [Building from source](#building-from-source) and [command-line modes](#command-line-modes)
- [Project layout](#project-layout) and [configuration](#configuration)
- [Testing](#testing) and [checks on a real Mac](#checks-on-a-real-mac)
- [Code signing](#code-signing)

## Building from source

You need macOS 14 or later, Python 3 for the build scripts, and the Xcode Command Line Tools (`xcode-select --install`). The full Xcode app is not needed. The tests use Swift Testing, which comes with Swift 6 or later.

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
| `make test` | Runs the Swift Testing suites, which need no internet |
| `make test-build` | Tests the build scripts with a tiny Swift program |
| `make check` | Builds, runs `./build/Beacon --sample` and checks that its last line is valid JSON. It uses the internet. |
| `make dist` | Builds and signs the app, packs `dist/Beacon-<version>.zip` and prints its SHA-256 |
| `make notarize` | Packs the app, sends it to Apple for notarization, staples it and packs it again. It needs a signing identity and stored credentials. |
| `make icon` | Makes `Resources/AppIcon.icns` from the icon script when needed |
| `make clean` | Removes `build/`, `.build/`, `Beacon.app/` and `dist/` |

The default build is for `arm64` and `x86_64`, with macOS 14.0 as the oldest version. You can set `ARCHS`, `MIN_OS`, `SWIFT_FLAGS`, `SWIFT_TEST_FLAGS`, `SWIFTC`, `SWIFT_JOBS`, `MACOS_SDK` and `SIGN_ID` on the command line of `make`.

### Incremental builds

`make app` keeps object files and dependency records under `build/objects/<architecture>/`. It gives all source files to the [incremental mode of the Swift driver](https://github.com/swiftlang/swift/blob/main/docs/Driver.md#incremental-builds), which decides what to compile again. Four jobs run in parallel (`SWIFT_JOBS=4`). An unchanged build compiles, copies and signs nothing. An edit in one file compiles only that file for each architecture. The first import of an SDK and edits to widely used types take longer.

- Another compiler, SDK, deployment target or set of flags makes the old objects unusable, and they are dropped. A source file that is added, removed or renamed starts a rebuild. So does a deleted output.
- Another `ARCHS` rebuilds the combined binary, and another `SIGN_ID` signs again. A change in the resources updates and signs the app without compiling.
- A new binary is moved into place in one step, so a running copy can finish with the old one.
- The scripts compare times in nanoseconds with `scripts/run-if-stale.py`. The `make` 3.81 of macOS compares whole seconds and can miss quick edits.

For a local build, `make app ARCHS=arm64` or `make app ARCHS=x86_64` builds one architecture. Keep both for `make dist` and releases. `make clean` is not needed for ordinary edits.

## Command-line modes

The binary in the app has four modes without a menu. They print their result and add nothing to the files of Beacon.

| Option | What it does |
| --- | --- |
| `--sample` | Runs one round of probes. It prints a summary, a `probe:` line with the details, a `wifi:` line and a JSON object. The JSON is always the last line. It skips the router and asks for no permission, so names can be missing. |
| `--speedtest` | Runs the speed test of the menu and prints progress and the full result. `--low-data` uses the budget of 8 MB. This mode does not detect a metered network and has no pause between tests. |
| `--local-sample` | Finds the router and sends twenty probes, three seconds apart. It prints the protocol, score, loss, jitter and median latency. It needs Local Network access. If the router changes during the run, the result is discarded. |
| `--local-probe` | Tries ICMP, DNS, TCP 443, TCP 80 and DHCP INFORM once each, even if ICMP works. It prints times, timeouts and reasons. No lease is renewed and no setting applied. |

```bash
Beacon.app/Contents/MacOS/Beacon --sample
```

If you give several, the first one counts in the order `--sample`, `--local-probe`, `--local-sample`, `--speedtest`. Unknown options are ignored. Without a known option the menu bar app starts.

## Project layout

```text
Sources/Beacon/
  App/          App lifecycle, menu and command line
  Monitoring/   Probes, router protocols, health, Wi-Fi, fault finder, alert rules,
                traffic by app and speed tests
  Shared/       Types that several parts agree on
  Support/      Configuration, timer, power source, history store, logs, helpers and watchdog
  UI/           Menu bar item, menu rows, history window and notifications
Resources/      App metadata and icon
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
| `TroubleConfig` | `Monitoring/liveprobes.swift` | Which signs bring back full speed, and for how long |
| `AppSamplingConfig` | `Monitoring/appbandwidth.swift` | Length of the first measurement and the delay after the menu opens |
| `HTTPFetchConfig` | `Monitoring/httpmessage.swift` | Size limits for replies and the `User-Agent` of the website checks |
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

`make test` runs every suite. It needs local sockets and processes, so run it outside a strict sandbox. No test needs the internet or runs a real speed test. Some use the real system:

- The ICMP tests ping `127.0.0.1` and the documentation address `192.0.2.1`, which never answers. That ping may leave the Mac.
- The router protocol tests use sockets on the same Mac for DNS, TCP and DHCP replies.
- `SystemConnectionTests` make real connections to small servers on the same Mac. They cover silence, a closed connection, an endless page, an unknown name and a certificate that nobody trusts.
- The process tests start small helpers and look for leaks with `heap(1)`.
- `HistoryWindowTests` open the real history window for a moment.

`ProbeRhythmTests` run the real scheduler, router session, health trackers and timer rules on a simulated clock and network. `AppSamplingTests` run the whole life of `nettop` against a small script. `AlertPolicyTests` play written timelines and compare the full list of alerts. When you change a rule for notifications, add the timeline that shows why.

Newer Command Line Tools keep a plugin of Swift Testing where the compiler does not look for it. `make test` passes that folder itself. If the compiler still misses `TestingMacros`, try `make test SWIFT_TEST_FLAGS="--build-system native"`.

## Checks on a real Mac

Tests cannot show whether macOS behaves as expected. This list can. It is written for one person, one sitting and the first look at the app. Follow the order, because later checks use what earlier ones set up. The last one measures for two hours and needs nobody.

You need a MacBook with macOS 14 or later, Wi-Fi, and a router whose internet cable you can unplug. On another Mac, skip the steps with a battery and a lid.

If something differs from the text, write down the number of the check, the time, and the lines of the log around it. The times in the log are in UTC. The log contains network names and identifiers of access points. Remove them before you publish anything.

### Build and start

1. Open Terminal and get the code. If the tools are missing, run `xcode-select --install` first.

   ```bash
   git clone https://github.com/yunguid/beacon.git
   cd beacon
   make test
   ```

   Every suite passes. A history window may appear for a moment.

2. Run `make check`. The `probe:` line has `www.fastly.com=ok`, `www.google.com=ok` and `portal=internet`. The `wifi:` line shows a rating and the values of your Wi-Fi. No error follows the JSON in the last line.

3. Run `make app`. It ends without an error, and `Beacon.app` is in the folder.

4. Open a second Terminal window for the log and leave it open. The file does not exist yet, so the command waits for it.

   ```bash
   tail -F ~/Library/Logs/Beacon/Beacon.log
   ```

5. Run `make run` in the first window. The menu bar shows `…`. After a few seconds it shows a latency with a spinner, and soon after that something like `9ms │ 100%`.

6. macOS asks for Location, for Notifications and, from macOS 15, for access to the local network. Allow all three. The log says `location access: granted` and `notification permission: allowed`.

### Read the menu

7. Click the menu bar item. Compare the rows with [the table in the user guide](USER-GUIDE.md#the-menu). On a good connection the first row says that no problem was found, and both health rows show a score near 100%. The Wi-Fi row has a rating and two lines of values.

8. Start a large download in a browser. Then open the menu and leave it open for a minute. **Traffic** changes about every five seconds. **Top apps** has a first list after about four seconds and then changes at most every ten seconds.

9. Click **Run speed test**. The menu stays open and shows the progress. The result comes after 5 to 30 seconds, and then the row counts down from 60.

10. Turn on **Options → Show throughput in menu bar**. The rates appear in the menu bar. Turn off **Show notifications**. Now you cannot choose **Show weak Wi-Fi notifications**. Turn notifications on again.

11. Run this command in the first window. Open and close the menu quickly 20 times. The number is never above 1. Close the menu for good, and it is 0 within a second. Stop the command with Control-C.

    ```bash
    while sleep 0.2; do pgrep -x nettop | wc -l; done
    ```

12. Run this command for a minute with the menu closed. It prints nothing, because the website checks need no helper. Another program that uses `curl` would show here too.

    ```bash
    while sleep 0.2; do pgrep -lx curl; done
    ```

### Wi-Fi

13. Switch Wi-Fi off. The Wi-Fi row says **Off** at once, and the first row says that Wi-Fi is off. Wait a minute. No notification comes. Switch Wi-Fi on again. Within a few seconds the rating and the latency are back. The log does not repeat warnings with `[icmp]`.

14. Walk from one access point of your network to another. If there is only one, walk away until the Wi-Fi row shows another band. The log has one line for each roam. The score and the peak do not start again.

15. Run `sudo killall airportd`. Wi-Fi can drop for a moment. The log has a line with `[wifi]` about the connection to the service, and the Wi-Fi row goes on.

### Settings of the network

These checks change settings of macOS. Each one ends with the command that puts the setting back. The service may have another name than `Wi-Fi`. `networksetup -listallnetworkservices` shows it. If a command asks for an administrator, put `sudo` in front of it.

16. Look at your present settings and write them down. If you use IPv6, DNS or proxy settings of your own, put back those and not the ones below.

    ```bash
    networksetup -getinfo Wi-Fi
    networksetup -getdnsservers Wi-Fi
    networksetup -getwebproxy Wi-Fi
    networksetup -getsecurewebproxy Wi-Fi
    networksetup -getautoproxyurl Wi-Fi
    ```

17. Run `networksetup -setv6off Wi-Fi`. In the log, the IPv6 checks say `FAIL(no IPv6 route,0.00s)`, and the IPv4 checks stay `ok`. The menu shows no warning. Then run `networksetup -setv6automatic Wi-Fi`.

18. Run `networksetup -setdnsservers Wi-Fi 192.0.2.1`. That server never answers. The website checks fail within 8 seconds with `unresolved DNS` or `timed out`. If both sites say `unresolved DNS`, the menu names DNS as the fault within about 20 seconds. Then run `networksetup -setdnsservers Wi-Fi Empty`. The score comes back within half a minute.

19. Set a proxy that does not work, and run the loop from check 12 again for a minute. Browsers now fail. All checks in the log stay `ok`, and the loop shows `curl`.

    ```bash
    networksetup -setwebproxy Wi-Fi 127.0.0.1 9
    networksetup -setsecurewebproxy Wi-Fi 127.0.0.1 9
    ```

    Switch both off. The checks stay `ok`, and `curl` is gone.

    ```bash
    networksetup -setwebproxystate Wi-Fi off
    networksetup -setsecurewebproxystate Wi-Fi off
    ```

20. Repeat this with a proxy script, which you set with `networksetup -setautoproxyurl Wi-Fi http://127.0.0.1:9/proxy.pac`. The result is the same. Then run `networksetup -setautoproxystate Wi-Fi off`.

21. If you have iCloud Private Relay, switch it on. All checks stay `ok`. If the loop shows `curl` every 15 seconds, write that down. The result is right, but each of these checks costs a process.

22. Imitate a login page. The log says `portal portal` within half a minute. The score stays, because websites still load.

    ```bash
    mkdir -p /tmp/portal && echo "Please sign in" > /tmp/portal/hotspot-detect.html
    printf '127.0.0.1 captive.apple.com\n::1 captive.apple.com\n' | sudo tee -a /etc/hosts
    sudo python3 -m http.server 80 --bind 127.0.0.1 --directory /tmp/portal
    ```

    Stop the server with Control-C and remove both lines. The log says `portal internet` again.

    ```bash
    sudo sed -i '' '/captive.apple.com/d' /etc/hosts
    ```

    A hotel or a cafe shows the real case. Join its network and do not sign in. No website line says `ok`, the first row asks you to sign in, and after two minutes one **Login needed** comes. After you sign in, **Back online** follows.

### An outage

23. Quit Beacon, run `make run` and wait a minute. Beacon then forgets the outages of the earlier checks, which would delay the next notification.

24. Unplug the internet side of the router, so that Wi-Fi stays connected. Note the time. Within about 30 seconds the score is 0%, and the first row says that the internet connection is down. The row of the router stays good. Within a minute one **No internet connection** comes.

25. Plug the cable in again. About 20 seconds after the internet works, **Back online** takes the place of the first notification. The log has the start and the end of the outage.

26. Click the notification. The history window opens in front. The last hour shows a shaded outage that starts when you unplugged the cable, not when the notification came.

27. Quit Beacon from its menu, and click the notification in Notification Center again. Beacon starts and opens the history window. If the notification is gone, repeat checks 23 to 25 first.

28. Open **System Settings → Notifications** and block Beacon. Open the menu. **Options** has the row **Notifications are blocked in System Settings…**, and a click opens that page. Allow Beacon again. When you open the menu the next time, the row is gone.

### The history window

29. Make another app active, and choose **History…** in the menu. The window is in front, and Command-W closes it. Open it again.

30. Move the pointer over the charts. The upright line stands at the same time in all three, on a bend of the lines.

31. Compare light and dark mode, and a small and a large window. No text is cut off.

32. Close the window. In Activity Monitor, Beacon uses no more processor time than before.

### Battery, sleep and App Nap

33. Unplug the charger and close the menu. After about 20 seconds without trouble, Beacon probes more slowly. The next full `summary` line counts about 6 replies for each ping target instead of 20. Plug the charger in and switch on Low Power Mode. The result is the same. Switch it off again.

34. Switch Wi-Fi off for a minute, and close the lid for ten. No notification comes, also not after you open the lid and switch Wi-Fi on. The latency comes back within seconds. The history shows a gap and no outage.

35. Put another app in full screen for ten minutes. In Activity Monitor, tab **Energy**, the column **App Nap** says No for Beacon. The log has a `summary` line for every minute, with the usual number of replies.

### After a rebuild

36. Quit Beacon and run `make run ARCHS=$(uname -m)`. This makes an app with another ad hoc signature. Write down which permissions macOS asks for again, and whether notifications still come. [Code signing](#code-signing) has the remedy.

### Processor time

37. Compare Beacon with the original NetMenu. The goal is at most half of its processor time. The last commit of NetMenu is part of this repository.

    ```bash
    git worktree add ../netmenu c6a9bd0
    make -C ../netmenu app ARCHS=$(uname -m)
    ```

    Quit Beacon, keep the charger connected and leave the menu closed. Run one app at a time, because each ping socket also receives the replies of the other app. Let each run for an hour on the same network, while the Mac does the same work or none. NetMenu asks for its own permissions. Allow them too.

    ```bash
    open ../netmenu/NetMenu.app && caffeinate -i -t 3700
    grep heartbeat ~/Library/Logs/NetMenu/NetMenu.log | tail -n 1
    ```

    Quit NetMenu, and do the same with Beacon.

    ```bash
    open Beacon.app && caffeinate -i -t 3700
    grep heartbeat ~/Library/Logs/Beacon/Beacon.log | tail -n 1
    ```

    In both lines, add the percentages after `cpu` and `helpers_cpu`. The sum for Beacon is at most half of the sum for NetMenu. If you can, let Beacon run overnight. The values of `fds`, `threads` and `footprint` in its heartbeat lines then stay level.

    Remove the copy of NetMenu when you are done. Its records are in `~/Library/Logs/NetMenu` and `~/Library/Application Support/NetMenu`.

    ```bash
    git worktree remove --force ../netmenu
    ```

## Code signing

Builds are signed ad hoc by default (`SIGN_ID=-`). macOS ties the permissions of an app to its signature, and an ad hoc signature changes with every build. macOS can therefore ask for Location, Local Network or Notifications again. An identity of your own keeps the signature stable:

1. Open **Keychain Access → Certificate Assistant → Create a Certificate**.
2. Name it `beacon-selfsign` and set the type to **Code Signing**.
3. Build with `make run SIGN_ID=beacon-selfsign`.
