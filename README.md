# Beacon

A Mac menu bar app that constantly monitors Wi-Fi performance and network access, at low background cost. It needs macOS 14 or later.

**Status: early development.** The app currently has the features of NetMenu, which it is based on: latency, packet loss, jitter, website checks, login page detection, traffic by app and speed tests.

Planned for the first version:

- Live Wi-Fi signal, noise, link rate, channel and standard
- A fault finder that points to Wi-Fi, the router or the internet connection
- History charts, a roaming log and alerts
- Lower CPU use than NetMenu

## Build

```bash
make test   # run the tests
make run    # build and open Beacon.app
```

You need the Xcode Command Line Tools with Swift 6 or later. See [Development](docs/DEVELOPMENT.md).

macOS asks for two optional permissions:

| Permission | Used for | If denied |
| --- | --- | --- |
| Location | The Wi-Fi network name and access point | The network shows as "Wi-Fi", and roaming cannot be detected |
| Local Network (macOS 15 or later) | Router checks | Router health may be unavailable |

## Documentation

[User guide](docs/USER-GUIDE.md) · [How it works](docs/HOW-IT-WORKS.md) · [Logs](docs/LOGS.md) · [Architecture](docs/ARCHITECTURE.md)

Monitoring history stays on your Mac.

## Credit and license

Beacon is based on [NetMenu](https://github.com/SokolskyNikita/mac-net-monitor-toolbar) by Nikita Sokolsky. Its git history is kept here. Both are under the [MIT License](LICENSE).
