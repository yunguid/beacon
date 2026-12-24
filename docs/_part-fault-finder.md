# Fault finder

Each section names the document it belongs in.

## User guide

The first line of the menu says whether there is a problem and where it probably is. The second line shows the measurements behind it.

| Line | What it means |
| --- | --- |
| No problem found. | Websites load, and little is lost or delayed. |
| The Wi-Fi signal is weak. | Much of the loss or delay is on the way to the router, and the signal is Weak. |
| The Wi-Fi signal is good, but the router responds badly. | The same, but the signal is Good or Excellent. The router or a busy channel can be the cause. |
| The problem is between this Mac and the router. | The same, but the signal does not show which of the two it is. |
| The internet connection is poor. | The way to the router is fine. The trouble is beyond it, in the modem, the line or at the provider. |
| The internet connection is down. | No website loads, and the router answers. |
| DNS is not working, so websites do not open. | Servers answer, but their names cannot be looked up. |
| This network needs a login. | The network shows its login page instead of websites. |
| The connection has problems. The cause is not clear yet. | Beacon sees loss or delay and cannot say where. |
| Checking the connection. | There are not enough measurements yet. |

Beacon would rather say "not clear yet" than name the wrong place. An outage gets its place after about 20 seconds. A connection that loses many packets needs longer, because a few lost packets can be chance:

| Packets lost | Usual time until the place is named |
| --- | --- |
| 40% | about 1 minute |
| 20% | 1.5 to 2.5 minutes |
| 10% | 2.5 to 6 minutes |
| 5% or less | usually "not clear yet" |

## How Beacon works

### Finding the place of a problem

Every internet probe also crosses the link to the router. So Beacon compares the two paths:

- The internet path is fine: there is no fault. It does not matter how badly the router answers its own probes.
- At least half of the loss or delay is on the link to the router: the fault is there.
- Less than half is on the link: the fault is beyond the router.

The first row that fits gives the answer:

| Row | When | Place |
| --- | --- | --- |
| Wi-Fi is off | The radio is off, and no other link is in use | offline |
| Wi-Fi is not connected | The radio has joined no network, and the internet does not answer | offline |
| No access | Wi-Fi has joined, but there is no route | offline |
| No connection | There is no route, and Wi-Fi cannot explain it | offline |
| Login needed | A login page was seen, and nothing beyond it answers | login page |
| Checking | There is no report about the internet yet | unknown |
| Only IPv6 | Websites load over IPv6 and not over IPv4 | internet |
| DNS fails | No website loads, names cannot be looked up, and pings lose less than 3% | DNS |
| Internet down | No website loads, and the router loses less than 3%, or pings still come back | internet |
| Down, not clear | No website loads, and the router loses less than half, or is not usable as evidence. If the link was already named, that row fits | unknown |
| Checking again | The latest website check failed, and no other check confirms it | unknown |
| Not measurable | Websites load, but neither pings nor HTTPS probes get an answer | unknown |
| Healthy | Less than 3% is lost, and delay costs less than a tenth of the health score | none |
| Weak signal | The link has at least half of the loss or delay, and the signal is Weak | Wi-Fi |
| Router | The same, with a Good or Excellent signal, a cable or a phone | router |
| Link, not clear | The same, with a Fair or unknown signal, or a VPN over an unknown link | unknown |
| Internet poor | The link has less than half of it | internet |
| Not clear | The router is not usable as evidence, or the loss is not clear enough yet | unknown |

Two kinds of networks hide loss. HTTPS and some VPNs send lost packets again, so the loss shows as delay or not at all. With HTTPS probes alone Beacon does not blame the link for loss. With delay beyond the router and loss on the way to it, the answer is "not clear".

### How the line stays steady

**One number for loss.** Beacon sends one probe to the router for every five to the internet, so chance matters. It adds up the new loss of the router and takes off half of the new loss of the internet. Clearly above zero, the packets get lost on the link. Clearly below zero, they get lost beyond it. In between, the line says that the cause is not clear yet. The number stops at both limits, so Beacon also notices when the fault moves. It starts again from zero when the loss has been over for 10 seconds.

**Ten seconds.** Any other answer must be the same for 10 seconds before the line changes. Four things show at once: Wi-Fi off or not connected, a missing cable, an outage, and a failed website check. After an outage has begun, a change of its place must last 10 seconds too.

**A lower limit for the end.** A problem starts at 3% loss and ends below 1.8%. Delay has the same rule.

**Old loss.** A report covers one minute, so it still shows the loss of an outage that is over. Beacon counts only loss from after the outage. The same holds when the signal changes between Weak and Good, for example because you moved closer.

**Routers that drop probes.** Some routers forward everything but ignore many probes that are sent to them. While the internet is fine, Beacon notes how much the router usually loses. From 3% on it no longer uses the router as evidence, and the answer is "not clear" instead of "router".

### Limits

All limits are in `FaultFinderConfig`.

| Limit | Value | Reason |
| --- | --- | --- |
| `loss` | 3% | One lost internet ping reads as just under 3% |
| `delayPenalty` | 10% of the health score | That is about 380 ms of delay, or 100 ms with 140 ms of jitter. Normal lines stay far below |
| `endShare` | 0.6 | With one limit for start and end, a 300 ms connection was named only half of the time and the line changed five times as often |
| `share` | half | The place with the larger part of the loss or delay is the one to repair |
| `margin` | 0.35 | About three lost router probes. With 0.25, chance named a wrong place more often. With 0.45, naming took about a quarter longer |
| `ownLossHalfLife` | 3 minutes | With 10 minutes it learned too slowly. With 1 minute, normal loss made good routers look unreliable |
| `holdFor` | 10 seconds | With 5 seconds the line changed two to three times as often under heavy loss |
| `maxAge` | 30 seconds | After a longer gap the Mac was asleep |

### What Beacon cannot tell apart

- **A router fault and a busy channel.** With a good signal both look the same.
- **The modem, the line and the provider.** All are beyond the router. Behind a VPN, the VPN server is too.
- **A router that drops its own probes, if the trouble was there from the start.** Beacon learns this only while the internet is fine. If it starts during a problem, it can blame such a router wrongly.
- **Two faults at once.** The line names the place with at least half of the loss.
- **A fault that has just moved.** The old place can stay for one to two minutes.
- **Outages of less than about 20 seconds.** They end before their place is clear.
- **Little loss.** Below 5% the place is usually not clear.

## Architecture

`faultfinder.swift` has three parts and imports only Foundation:

- `FaultFinder.find` is the decision table. It turns one set of measurements into a `Row`.
- `FaultFinder.describe` turns a row into the `Diagnosis` with its place, text and evidence.
- `DiagnosisTracker` holds the state between updates and decides when the line may change.

`ConnectionWatch` owns the tracker and calls `update(_:at:)` with every tick. The menu, the history and the notifications all use its answer. `FaultFinder.diagnose` gives the answer for one set of measurements without waiting. The app does not need it, and the tests do.

## Development

### Changing the fault finder

`FaultFinderTests` follows the decision table row by row, so change the table in the docs, the test and the code together. A second test goes through all combinations of inputs and checks each answer against what the evidence supports. The simulations at the end feed the real health trackers with random loss. They check ten runs of each fault: no run may name a wrong place, and nine of ten must name the right one in time.

A change can look right and still make the line worse, because loss is random. These are results of 100 simulated runs for each fault, on mains power. Most runs lasted 10 to 16 minutes. "Right" is the part of the time of the fault in which the line named the right place.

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
| Internet loses 20%, router known to drop 10% to 40% | 0%, always "not clear" | 0 to 0.5% | |
| Internet loses 20%, router drops 30%, from the start | 0% | 90% | |

On battery the probes are further apart until there is trouble. Loss of 20% or more is named about as fast. Loss of 10% is named in only a quarter of the time or less.
