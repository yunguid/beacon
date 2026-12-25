# Working on Beacon

Notes for coding agents. Beacon is a menu bar app for macOS that monitors Wi-Fi and network access. It is one Swift target without dependencies, built with a Makefile. It started from [NetMenu](https://github.com/SokolskyNikita/mac-net-monitor-toolbar) and keeps its history and MIT notice.

Almost everything here is guidance with its reason attached, not law. If a reason no longer holds, or you see a better way, propose the change and say which reason you set aside. The only firm items are in [Ask the owner first](#ask-the-owner-first).

Two goals decide most questions: low cost in the background, and correct behavior for weeks without a restart.

## Commands

| Command | Use |
| --- | --- |
| `make test` | Swift Testing suites. Needs no internet. Takes some minutes. |
| `make test-build` | Tests for the build scripts |
| `make app` | Build and sign `Beacon.app` (universal, ad hoc) |
| `make check` | One real round of probes on the command line. Uses the internet. |
| `make dist` | Release zip |

`make test` after a change under `Sources/` or `Tests/` is the cheapest way to catch a regression. Never set `TEST_FLAGS`, because the Makefile keeps the paths of Swift Testing in it. See [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md#testing) for the rest.

## Where things are

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): which component owns what, and why single parts are built as they are.
- [docs/HOW-IT-WORKS.md](docs/HOW-IT-WORKS.md): what every probe and number means. Read the section before you change a probe.
- [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md#configuration): the types with all limits and intervals, and their files.
- `Sources/Beacon/Shared/`: the types that several parts agree on.
- The header comment of `Monitoring/latency.swift` lists the real hotel and in-flight networks that shaped the probe rules.

| If you change | Start in |
| --- | --- |
| How often something runs | `Shared/ActivityLevel.swift`, `Support/wakeschedule.swift`, `Monitoring/liveprobes.swift` |
| Pings, website checks, login page check | `Monitoring/latency.swift`, `icmp.swift`, `httpmessage.swift` |
| The score | `Monitoring/health.swift`, `livehealth.swift`, `localhealth.swift` |
| Wi-Fi readings and roams | `Monitoring/wifisource.swift`, `wifimonitor.swift`, `wifireadout.swift` |
| The place of a problem | `Monitoring/faultfinder.swift` |
| What becomes an outage, a history point or an alert | `Monitoring/connectionwatch.swift`, `alertpolicy.swift` |
| History files and queries | `Support/historystore.swift`, `historyaccumulator.swift` |
| When the window opens, and the Dock | `App/appwindow.swift` |
| What the window shows | `App/appmenu.swift` and `UI/overview.swift` for the upper part. `UI/historymodel.swift` for the rules and texts of the history, `historywindow.swift` for drawing. |
| Menu rows, and the menu bar item | `App/appmenu.swift`, `UI/menureadout.swift`, and `UI/statusbar.swift` |
| The speed test, and its row | `Monitoring/speedtest.swift`, and `App/speedtestmenu.swift` |
| What happens at launch, sleep, wake and a new network | `App/beacon.swift` |

## Ask the owner first

These affect other people or cannot be undone, so they are the owner's call each time:

- Publishing a release.
- Anything that changes what users must trust. Examples are a change to how releases are signed and a new permission prompt.

## Current design decisions and why

Each of these answers a specific failure. They can change, but a change should answer the reason given.

### What Beacon measures

- Website checks fetch ordinary pages on ordinary hosts, not pages made for connectivity checks such as `generate_204`, `captive.apple.com` or `detectportal.firefox.com`. A network can allow those pages and block everything else, and the app would then report working internet. The test `portalAndAllowlistedConnectivityPagesAreRejected` records this.
- Checks verify the content of the reply and not the connection. Login pages and in-flight proxies answer TCP and TLS handshakes, redirects and bare 200s themselves. A bare connect time is not shown as latency for the same reason.
- A probe that the Mac could not run is `unmeasured`, not lost. A helper that did not start says nothing about the network. In the same way a missing value is nil. It is never shown or stored as zero, and never counts as good or bad.
- Each website check opens a fresh connection without a proxy. A connection that was used before, a cached session or a system proxy can work when a new connection cannot. `httpmessage.swift` keeps these rules for the website and login page checks. `curl` does it for a Mac with a proxy, because Network.framework may use that proxy.
- Probes are spread over operators: one ping address each for Cloudflare, OpenDNS, Google and Quad9, `google.com` by name, and websites on Fastly and Google. Trouble at one operator should cost one target.
- A move to another access point of the same named network is not a new network. Beacon should show what a roam costs, and a reset would hide exactly that.

### What it costs

- Every repeated job takes its interval from `Configuration.activity` and runs from the one `WakeClock`. A second timer would wake the Mac again and undo the saving. Only the watchdog has its own, because it must notice when the main thread hangs.
- `nettop` runs only while the menu is open, because it reads the counters of every socket on the Mac.
- Starting a process for each check was one of the two largest costs in the background. Prefer work inside the app to a helper process.
- Rows of the menu are updated only while it is open, and the window only while it can be seen.

### Where decisions live

- Rules are in files that import only Foundation, so that [tests can play them](docs/ARCHITECTURE.md#how-a-measurement-travels). Files that need AppKit, Network.framework or UserNotifications stay thin, because nothing tests them well.
- `refresh()` in `App/beacon.swift` computes the reports for the internet and the router once for each update. The menu, the history and the alerts then never contradict each other. One rule decides whether the internet is down.
- Notifications say too little rather than too much. People switch off an app that warns too often. A new alert needs a timeline in `AlertPolicyTests` that shows how often it comes on a bad day.
- Limits live in [`Configuration`](docs/DEVELOPMENT.md#configuration) and not at the call sites, so that tests can replace them.

## Known pitfalls

Facts about the platform that have cost time before:

- `system_profiler SPAirPortDataType` can start a Wi-Fi scan. The app uses CoreWLAN and `ipconfig` instead.
- CoreWLAN answers a failed request with an empty value, and with “off” when asked whether Wi-Fi is on. Do not take either as a fact.
- The SDK of the build machine can be older than the Mac. Map CoreWLAN enums by raw value.
- `nettop` spins when its stdin reaches the end. Its stdin pipe therefore stays open for the whole run.
- A lost ping is recorded as lost only after its timeout of 8 seconds. Logic that asks whether pings still answer goes wrong if it looks at the newest result. Look at when the ping was sent.
- Network.framework does not fail when it cannot connect. It waits for the network to change. Treat waiting as the result.
- The main queue runs while a menu is open, but never inside one of its own blocks. If you open a menu or a modal window from a main-queue block or from the handler of `WakeClock`, all monitoring stops until it closes. `RunLoop.main.perform(inModes:block:)` has no such limit.
- macOS hides a menu bar item that has no room, beside a camera notch or at the left end of a full row. It tells neither the user nor the app, so Beacon was once invisible on a Mac with many items. Everything that the menu can do must be possible from the window too, and the item should stay narrow.
- `UNUserNotificationCenter.current()` ends the process if there is no app bundle, as in tests and in the command line modes.
- Swift Charts on macOS 27 loses lines whose points share an identifier, and conditions inside a `Chart` could crash.
- The app runs for weeks. `runProcess` gives a helper a deadline, reaps it and closes its pipes. Long loops are wrapped in `autoreleasepool`, because Foundation objects otherwise pile up on queues that never return.
- `/bin/sh` starts itself again as another shell just after launch, which breaks tests that depend on the identity of a process. `/bin/bash` does not.
- `#expect` of Swift Testing cannot wrap a call to a mutating method. Assign the result first.
- Swift runs tests on one thread for each core. A test that blocks takes one of them. While all of them are blocked, macOS starts nothing on the global queues, and tests that wait for such work wait for ever. The Macs of GitHub have three cores.
- Two mistakes compile on Linux and fail on a Mac. One is a call through `?` that changes a struct while an argument reads the same struct, as in `places[key]?.add(1, config: config)`. Copy the value into a local constant first. The other is a method of `AppDelegate` without `@MainActor` that calls something marked `@MainActor`. Only the methods of the delegate protocols belong to the main actor by themselves.

## Design

SOLID is a useful guide here, in proportion to an app of this size:

- Scoring, scheduling, encoding and file storage can change independently. A new calculation usually belongs in the component that owns it, not in `AppDelegate`.
- Calculations take data. Schedulers take network operations through `LiveProbes.Transport` and `SpeedTransport`, so tests can replace them.
- An exhaustive `switch` over protocols and outcomes makes a new case force a review.
- Add a protocol or a package when a second consumer needs it, not before.

## Tests

- The suite runs without the internet. A test that needs a real network is better as a check by hand in [the list for a real Mac](docs/DEVELOPMENT.md#checks-on-a-real-mac).
- Wait for the event that a test depends on. A fixed sleep tends to pass alone and fail when the whole suite runs in parallel.
- Check that a new test fails when its fix is reverted. A test that passes either way has happened here.

## Keeping the docs true

The docs should match the code line by line, so a change in behavior usually needs a change there. Each thing is said once, in one place, and the others link to it:

- What the user sees and does: [docs/USER-GUIDE.md](docs/USER-GUIDE.md).
- Rules and reasons of probes, scores, history and notifications: [docs/HOW-IT-WORKS.md](docs/HOW-IT-WORKS.md).
- A field or a log line: [docs/LOGS.md](docs/LOGS.md). Old entries stay in the files of users, so say what older ones contained.
- The calibration of the score: `HealthConfig.model` names the model in the stats file, so a new calibration should change it.

The style is short sentences in plain English, with one idea each. There are no em dashes and no semicolons in prose.

## Continuous integration

`.github/workflows/ci.yml` builds and tests pull requests on the Mac runners of GitHub, on two macOS versions. The tests run one at a time there, which takes about eight minutes. The log names each test when it starts, so the last name belongs to a test that hangs. A pull request that changes only documents starts no run.

A Linux session cannot build the app. Say that a change is unbuilt until this check passes. A job that ends with "not acquired by Runner" says nothing about the code, because GitHub had no free Mac.

## The repository is public

Everything that is pushed can be read and copied by anyone, and the full history goes with it. Before each push, check the new commits for:

- keys, tokens and passwords
- the owner's name, email address, home folder path and device names, also in the author and committer fields
- network names, router addresses and hardware addresses of real networks
- log files, stats files and history files from a real Mac

Test data uses invented names and addresses.

## Working in parallel

- `Sources/Beacon/Shared/` holds the types that the parts agree on. Changing one affects every open branch, so propose it before you do it.
- `App/beacon.swift` connects everything, so only one branch at a time should edit it. Put new behavior in its own file, with a small entry point that can be called from there.
- `SampleHistory` is invented data for tests and UI work. The shipped menu must not show it.

## Checking a change in the real app

Tests do not cover the running app. After a change to probes or logging, run the build and read [the files that it writes](docs/LOGS.md). `Beacon.log` has the probe results, a summary line a minute, warnings and errors.

Most failure paths need a network that you do not have, such as a login page, an IPv4-only link or a broken resolver. The [list for a real Mac](docs/DEVELOPMENT.md#checks-on-a-real-mac) imitates several of them. Say plainly what you could not exercise.
