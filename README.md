# Beacon

A Mac menu bar app that constantly monitors Wi-Fi performance and network access. It needs macOS 14 or later.

- An icon in the menu bar shows whether the connection works. It can show latency and connection health as numbers instead.
- The menu behind it names the likely place of a problem, such as Wi-Fi, the router or the internet connection.
- It also shows the Wi-Fi signal, the health of the router, the traffic of apps and a speed test.
- A window opens with the app. It shows the connection now, and the last hour, day or week with every outage and every move between access points.
- Notifications tell you about outages and a weak Wi-Fi signal.

Beacon does less work while its menu is closed, and still less on battery. It goes on measuring while its window is closed. It is in early development and has no release yet, so you build it yourself.

## Build

You need the Xcode Command Line Tools with Swift 6 or later.

```bash
git clone https://github.com/yunguid/beacon.git
cd beacon
make test   # run the tests, which takes some minutes
make run    # build and open Beacon.app, with its window
```

[Development](docs/DEVELOPMENT.md) has the other commands. It also has [checks for the first hour on a real Mac](docs/DEVELOPMENT.md#the-first-hour).

### Not notarized

Beacon is not notarized. That means that Apple has not checked it for malicious software.

- An app that you build on your own Mac opens normally. macOS checks only apps that were downloaded.
- If you send the app to another Mac, macOS blocks it there. The user of that Mac can allow it under **System Settings → Privacy & Security → Open Anyway**.
- After a rebuild, macOS can ask for the permissions again. [Code signing](docs/DEVELOPMENT.md#code-signing) explains why, and how to avoid it.

## Permissions

All three are optional. macOS asks for them when Beacon runs for the first time: for Location first, and for Notifications after your answer. The question about the local network can come before or after them.

| Permission | Used for | Without it |
| --- | --- | --- |
| Location | The name and the access point of the Wi-Fi network | The history and the logs can lack the network name, and Beacon cannot see a move to another access point. |
| Local Network (macOS 15 or later) | Checks of your router | The health of the router can be unavailable. Beacon can then say less often where a problem is. |
| Notifications | News about outages and a weak signal | Nothing pops up. The menu and the history still show both. |

Everything that Beacon records stays on your Mac.

## Documentation

- [User guide](docs/USER-GUIDE.md): what you see and what you can do
- [How it works](docs/HOW-IT-WORKS.md): the rules behind each number, and the reasons
- [Logs](docs/LOGS.md): the files that Beacon writes
- [Architecture](docs/ARCHITECTURE.md): which component does what
- [Development](docs/DEVELOPMENT.md): building, testing and configuration

## Credit and license

Beacon is based on [NetMenu](https://github.com/SokolskyNikita/mac-net-monitor-toolbar) by Nikita Sokolsky. Its git history is kept here. Both are under the [MIT License](LICENSE).
