# Wi-Fi readings

Each section names the document it belongs in.

## User guide

The **Wi-Fi** row rates the signal as Excellent, Good, Fair or Weak. Noise can lower the rating, so a strong signal in a noisy place can still be Weak. Without a rating the row shows the state:

| Text | Meaning |
| --- | --- |
| Off | Wi-Fi is switched off. |
| Not connected | Wi-Fi is on and has not joined a network. |
| No adapter | macOS reports no Wi-Fi hardware. |
| Connected | There is a link, but macOS gives no signal value for it. |

The details look like this:

```
-61 dBm, noise -92 dBm, SNR 31 dB, 780 Mbps link rate
Channel 149, 80 MHz, 5 GHz, Wi-Fi 6
```

| Value | Meaning |
| --- | --- |
| -61 dBm | Signal strength. A value closer to 0 is stronger. |
| noise -92 dBm | Background noise. A value further from 0 is quieter. |
| SNR 31 dB | How far the signal is above the noise. |
| 780 Mbps link rate | The rate at which the Mac now sends to the access point. This is not a speed test. Real transfers are slower, and the internet connection can be much slower. |
| Channel 149, 80 MHz, 5 GHz, Wi-Fi 6 | The channel, its width, the band and the Wi-Fi generation in use. |

A value that macOS does not supply is left out.

The signal needs no permission. The network name and the access point need Location access. Without it Beacon cannot see roams.

## How Beacon works

### Reading the radio

Beacon reads the radio on the schedule in `Configuration.activity`. When macOS reports a change of power, link, network or access point, Beacon reads at once. It never starts a Wi-Fi scan.

Each value is a separate request to the Wi-Fi service of macOS. The network name and the Wi-Fi standard belong to the access point, so Beacon asks for them again only when the access point changes, after a reported change, and once a minute. It then also looks up the interface again.

| State | Requests for one reading |
| --- | --- |
| Joined, same access point | 5 |
| Joined, without Location access | 7 |
| Joined, after a change and once a minute | 9 |
| On and not joined | 5 |
| Off | 1 |

macOS answers a failed request with an empty value, and with “off” when the question is whether Wi-Fi is on. Beacon therefore asks twice before it reports that Wi-Fi went off. It never shows an empty value as zero.

### Roams

A roam is a move to another access point of the same named network.

| What happens | Roam |
| --- | --- |
| The access point changes and the network name stays the same | Yes |
| The link is lost on the way, and the next access point is found within 15 seconds of the last reading | Yes |
| The same, after more than 15 seconds | No |
| The Mac joins another network | No |
| Wi-Fi is switched off and on again | No |
| The Mac sleeps in between, even for a few seconds | No |
| Beacon has no Location access | Not visible |

A short loss of the link counts because a Mac that loses one access point before it finds the next goes through exactly that. Those are the roams that people notice. A reading can also fall into the gap of any roam, so counting only unbroken moves would leave the answer to chance.

A router with a radio for each band has one identifier for each radio. A move between its bands is therefore a roam too.

The signal before a roam is the last one measured on the old access point, if it is at most 15 seconds old. The signal after it is the first one measured on the new access point. macOS can answer without a signal just after a roam. The event then waits for the first real value for up to 15 seconds, and keeps the time at which the new access point was first seen.

## Architecture

- `WiFiSource` reads the radio and reports changes. `CoreWLANSource` implements it. The identity poll and `WiFiMonitor` share one instance, so there is one way to read the radio.
- `RadioReader` decides which requests a reading needs. `WiFiMapping` turns CoreWLAN values into Beacon's types. Both work on the small protocols `WiFiRadio` and `WiFiClient`, so tests run without a radio.
- `WiFiMonitor` keeps the latest reading and calls back on the main thread. It has no timer. Only one reading is under way at a time. A change that is reported during a reading causes exactly one more.
- `RoamDetector` holds the rules in the table above. It is a value type and knows nothing about CoreWLAN.
- `WiFiReadout` turns a reading into menu text.

### Why CoreWLAN runs on its own queue

Beacon used to call CoreWLAN on the main thread, because of a note that it was “touchy” elsewhere. No failure was recorded with that note. The evidence points the other way:

- Each getter is a synchronous request to another process. A slow answer on the main thread freezes the menu, and the watchdog restarts the app when the main thread hangs for long.
- An Apple engineer writes that [`CWWiFiClient` calls its delegate on a background queue](https://developer.apple.com/forums/thread/11307?page=2). The CoreWLAN header tells the delegate to call the getters in response.
- The CoreWLAN headers of the macOS 14.5, 15.5 and 26.5 SDKs do not ask for the main thread.
- [Stats](https://github.com/exelban/stats/blob/master/Modules/Net/readers.swift) and [Chromium](https://github.com/chromium/chromium/blob/main/components/wifi/wifi_service_mac.mm) read `CWInterface` away from the main thread.

Apple does not document the getters as safe for several threads at the same time, so all calls share one serial queue.

### When the Wi-Fi service does not answer

| Event | What Beacon does |
| --- | --- |
| The connection is interrupted | CoreWLAN reconnects and registers the events again. Beacon reads at once, because a change in between was not reported. |
| The connection is closed for good | The next reading makes a new client and registers the events again. New clients are at least 30 seconds apart. If the new connection closes sooner, there is no reading until that time is over. An empty answer would look like Wi-Fi off. |
| macOS refuses the events | Readings go on as scheduled. Beacon asks for the events again once a minute. |
| A request takes long | Readings that fall due in the meantime are left out, so they do not pile up. After 10 seconds the diagnostic log gets a warning. The main thread is not affected. The identity poll waits on its own queue. |

### Values that the SDK does not name

The SDK on the build machine can be older than the Mac that runs Beacon, so the CoreWLAN enums are mapped by raw value. Wi-Fi 7 is raw value 7 and has a name only in newer SDKs. The macOS 26.5 SDK has no channel width of 320 MHz, and [Apple lists no Mac that uses it](https://support.apple.com/guide/deployment/dep268652e6c/web). An unknown width is left out.

## Development

Row for the configuration table:

| Type | Contents |
| --- | --- |
| `WiFiSamplerConfig` (in `Monitoring/wifisource.swift`) | Time limit for a roam, reuse of names, spacing of new connections to the Wi-Fi service and the limit for a slow reading. |

These need a real Mac with Wi-Fi:

1. Run `sudo killall airportd` while Beacon runs. Wi-Fi can drop for a moment. `Beacon.log` should have a `[wifi]` line about the connection, and readings should go on.
2. Switch Wi-Fi off and on. The row should follow at once, without waiting for the next reading.
3. Walk between two access points of one network. There should be one roam for each move.
