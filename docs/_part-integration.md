# Integration

What the connected app does where the decisions left it open, or differently from them. Each section names the document it belongs in.

## How Beacon works, "Outages" and "History"

- **One answer to "is the internet down".** The notifications decide it (`AlertPolicy.internetWorks`), and the outage log reads the same answer. While the Mac sleeps there is none, so nothing is measured or logged.
- **The first outage needs a website.** A Mac counts as having been online once a website has loaded since launch or wake. An answered ping is not enough.
- **A lost link** becomes an outage after ten seconds and a reading of the radio that is newer than the loss. The reading tells a lost link from Wi-Fi that was switched off. If the Mac comes back to the same network earlier, the short outage is recorded at that moment.
- **A move to another network** within ten seconds is only a change of network. A longer gap is an outage and a change of network.
- **Sleep.** An outage that was confirmed before sleep stays open and ends with the first success after the Mac wakes. A failure that was not confirmed yet is dropped.
- **The HTTPS fallback** counts like one more ping target. Its failure is loss only if it has worked on this network before. While a ping was answered in the last ten seconds, its result is ignored.
- **A ping that was answered from inside the building** counts as lost for a target that has answered before.
- **Speed test.** The diagnosis, the outage log and the notifications stand still until the first result after the test, and not only until its end. Until that result the reports hold only what is older than the test. A failed website check from before the test can be too old by then, and an outage would seem to be over.
- **No history points without a link**, except during a confirmed outage. Then loss is 100% and health is 0.

## How Beacon works, "Activity levels"

- The menu bar changes with each reading of the rates: about every six seconds at the normal level, every second with the menu open or during trouble. A probe that shows trouble changes the level, and that causes a reading at once.
- At the normal level with the menu closed a simulated hour has 19 timer wakes a minute, and 12 on battery. Nothing else in the app repeats, apart from the watchdog once a minute. It has 30 seconds of leeway, so macOS can join it with another wake.
- A new network name is seen within 18 seconds instead of 15, because the check waits for the next reading of the rates.

What happens in those 19 wakes, in one minute:

| Work | Times a minute |
| --- | --- |
| Five pings and a router probe. Their answers come within the same half second. | 19 |
| Rates, reports, menu bar, history and notifications | 10 |
| Wi-Fi reading | 10 |
| Website check, and the check for a login page | 4 |
| Network name and router | 3 |
| Write to the history file and to the stats file | 1 |

In a network that blocks pings, websites are checked with every round, so 19 times a minute. Pings that end without an answer add about 6 wakes.

## Logs

New lines in `Beacon.log`:

| Category | Line |
| --- | --- |
| `diagnosis` | Place, text and evidence, each time the place or the text changes. New numbers in the evidence alone are no change. |
| `outage` | `started at … location=…` and `ended at …` |
| `wifi` | `roam network=… from … to …`, with the signal and the channel of both sides |
| `heartbeat` | `level=…` at the end: `menuOpen`, `trouble`, `normal` or `onBattery` |

A roam no longer causes a `network` line, and no longer resets the measurements.

## User guide

- **Peak** shows a dash until there was traffic.
- The peak no longer resets when the Mac moves to another access point of the same named network.

## Development

GitHub runs the tests one at a time (`make test TEST_FLAGS=--no-parallel`), because its Macs have three cores. A test that blocks its thread takes one of the threads that run tests, and there are only as many as cores. While all of them are blocked, macOS starts nothing on the global queues. Tests that wait for such work then wait for each other for ever. Use the same flag on a Mac with few cores.

Two things compile on Linux and fail on a Mac:

- A call through `?` that changes a property of a struct, with an argument that reads a `let` of the same struct: `places[key]?.add(1, config: config)`. It is an overlapping access as soon as the struct holds a `Date` or another type of Apple's Foundation. Read the constant into a local variable first.
- A method of `AppDelegate` that calls something marked `@MainActor` needs the attribute itself. On a Mac only the methods of the delegate protocols belong to the main actor, and not the whole class. The stand-ins of the Linux check mark the whole protocol, so the check does not find this.
