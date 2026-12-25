# Using Beacon

Beacon measures your connection all the time. You see the result in its window and in its menu, which belongs to an icon in the menu bar. The [README](../README.md) explains how to build the app and which permissions it asks for.

## The window

The window opens when you open Beacon. If Beacon is running already, open it again, click its icon in the Dock or choose **History…** in its menu.

- The upper part shows the connection now, in the words of [the menu](#the-menu). It says where a problem is, and has the health of the internet connection and of the router, the Wi-Fi signal and the traffic.
- **Run speed test** starts a [speed test](#speed-test).
- **Menu** opens the whole menu at the pointer.
- The lower part is [the history](#history).

Close the window with Command-W. Beacon goes on measuring, and the app that you used before gets the keyboard back. To stop Beacon, use **Quit Beacon**. Beacon remembers the size and place of the window.

If you turn off **Options → Show Beacon in the Dock**, the icon is in the Dock only while the window is open. If you add Beacon to the login items of macOS, it starts without its window.

## The menu bar

The icon in the menu bar shows whether the connection works. Click it to open [the menu](#the-menu). Hold the pointer over it to read latency and health.

| Icon | Meaning |
| --- | --- |
| Radio waves | The connection works. |
| Pale radio waves | Beacon is still measuring. This takes about ten seconds on a network and after a wake. |
| Triangle with an exclamation mark | Something went wrong in the last seconds, such as lost replies, a jump in latency or websites that did not load. It stays while the first row of the menu names [a problem](#where-a-problem-is). |
| Crossed-out network | There is no network, or no website loads. |

### If the icon is missing

macOS hides icons when the menu bar has no room for them, for example beside a camera notch. [The window](#the-window) then says so. Beacon works without the icon, and the button **Menu** in the window opens the same menu.

To make room, quit another app that has an icon there. macOS hides the icons at the left end first, so you can also hold Command and drag the icon of Beacon to the right.

### Numbers instead of the icon

By default, Beacon uses **Options → Icon only**. **Options → Latency and health** shows both as numbers, for example `9ms │ 100%`. **Options → Latency, health and throughput** adds the download and upload rate. Numbers need more than twice the room of the icon.

| Latency | Meaning |
| --- | --- |
| `24ms` | The time that a small test packet, a ping, takes to the internet and back. It is the median of the last five rounds. |
| `~180ms` | The network blocks pings, so this is the time to load a small web page instead. |
| `✕` | There is no latency that Beacon trusts, or the last one is over a minute old. |

Some hotel and in-flight networks answer pings themselves. Beacon ignores such answers.

**Connection health** estimates how well calls and other live work run on this connection. It covers the last minute, and newer measurements count more. A connection with 20ms latency, 50ms jitter and no loss scores 100%. With 5% loss the same connection scores 50%. The score is not a measured call quality.

- A spinner takes the place of the score while Beacon is still measuring.
- A `⚠` means that something went wrong in the last seconds, like the triangle above. During an outage it stays.

## The menu

The rows from top to bottom:

| Row | What it shows |
| --- | --- |
| First row, without a name | [Where a problem is](#where-a-problem-is) |
| **Internet health** | [The score, with loss, jitter and round-trip time](#internet-health-and-local-router) of the internet connection |
| **N reconnects in past 5 mins** | Only after at least three reconnects in that time |
| **Local router** | [The same values](#internet-health-and-local-router) for the way to your router |
| **Wi-Fi** | [Signal and link](#wi-fi). A Mac without Wi-Fi does not have this row. |
| **Traffic** | Download and upload rate, as an average over about five seconds |
| **Top apps** | [The apps that use the most bandwidth](#top-apps-and-peak) |
| **Peak** | [The highest rates on this network](#top-apps-and-peak) |
| **Speed test**, then **Last test** | [The result](#speed-test), until five minutes after the end of a test |
| **Run speed test** | Starts a test |
| **Notifications are blocked in System Settings…** | Only while macOS blocks the [notifications](#notifications) of Beacon. A click opens the right page. |
| **History…** | Opens [the window](#the-window) with the last hour, day or week |
| **Diagnostics** | **Open stats file** and **Open diagnostic log** show [these files](#your-data) in Finder |
| **Options** | What [the menu bar](#the-menu-bar) shows, **Show Beacon in the Dock**, the two switches for [notifications](#notifications) and **About Beacon** |
| **Quit Beacon** | Nothing is measured until you open Beacon again |

### Where a problem is

The first row says whether there is a problem, where it probably is and what you can try. The small print below it shows the measurements behind the answer. It names the noise of the radio only when noise makes the [rating of the signal](#wi-fi) Fair or Weak:

```text
The Wi-Fi signal is weak. Move closer to the router.
Internet loss 12% · Router loss 10% · Signal -80 dBm
```

| The row begins with | What it means |
| --- | --- |
| **No problem found.** | Websites load, and little is lost or delayed. |
| **The Wi-Fi signal is weak.** | Much is lost or delayed on the way to the router, and the signal is Weak. |
| **The Wi-Fi signal is good, but the router responds badly.** | The same, but the signal is Good or Excellent. The router or a busy radio channel can be the cause. |
| **The problem is between this Mac and the router.** | The same, but the signal does not show which of the two it is. |
| **The connection to the router is unstable.** | The same over a cable. |
| **The internet connection is poor.** | The way to the router is fine. The trouble is behind it, in the modem, the line or at the provider. |
| **The internet connection is down.** | No website loads, and the router answers. |
| **The router or the internet connection is down.** | No website loads, and there is no answer from the router either. |
| **DNS is not working, so websites do not open.** | Servers answer, but the names of websites cannot be looked up. |
| **Only IPv6 works, so many websites do not open.** | Only websites with the newer kind of internet address load. |
| **This network needs a login.** | The network shows its login page instead of websites. |
| **The connection has problems. The cause is not clear yet.** | Something is lost or delayed, and Beacon cannot say where. |
| **Websites did not load. Checking again.** | One round of checks failed. The next one shows whether it was chance. |
| **The quality of this connection cannot be measured.** | Websites load, but nothing answers the tests for loss and delay. |
| **Checking the connection.** | There are not enough measurements yet. |

Without a network, the row says so and names Wi-Fi or the cable. If the Mac goes online through a phone by USB or Bluetooth, the texts speak of the phone instead of the router. With a VPN they can advise you to try without it.

Beacon would rather say “not clear yet” than name the wrong place, because a few lost packets can be chance. The more is lost, the sooner it knows:

| Packets lost | Usual time until the place is named |
| --- | --- |
| All, so the internet is down | about 20 seconds |
| 40% | about 1 minute |
| 20% | 1.5 to 2.5 minutes |
| 10% | 2.5 to 6 minutes |
| 5% or less | usually “not clear yet” |

### Internet health and Local router

Both rows show a score, and below it the measurements of the last minute:

```text
ICMP · loss 0% · jitter 1ms · RTT 14ms
```

| Part | Meaning |
| --- | --- |
| ICMP | The kind of test. ICMP is an ordinary ping. HTTPS means that the network blocks pings. |
| loss 0% | The share of tests that got no answer |
| jitter 1ms | How much the time differs from one answer to the next. Much jitter makes calls choppy. |
| RTT 14ms | Round-trip time: how long a test takes to the other side and back |

If your router does not answer pings, Beacon tries DNS, TCP and DHCP INFORM, and the row names what worked. If the router answers none of them, the row says **unavailable**. Many routers do that, and it is no fault.

### When websites do not load

**Internet health** then says why:

| Message | Meaning | Score |
| --- | --- | --- |
| **no network connection** | The Mac has no network. The first row says why. | None at first, then 0% |
| **internet sites unreachable** or **IPv4 internet unavailable** | No website loads, even if pings still work. | 0% |
| **DNS not resolving names; pings still answer** | The names of websites cannot be looked up, but pings still answer. | 0% |
| **IPv4 unavailable; IPv6 is working** | Websites load only over IPv6. Latency and health now describe that path. | A third, but at least 1% |
| **websites failed · rechecking** or **DNS lookups failed · rechecking** | One round of checks failed. Beacon checks again before it counts as an outage. | Unchanged |

A network without IPv6 is normal and gives no message.

### Wi-Fi

The row rates the signal as Excellent, Good, Fair or Weak. Noise can lower the rating, so a strong signal in a noisy place can still be Weak. Without a rating the row shows the state:

| Text | Meaning |
| --- | --- |
| **Connected** | There is a link, but macOS gives no signal value for it. |
| **Not connected** | Wi-Fi is on and has not joined a network. |
| **Off** | Wi-Fi is switched off. |

The details look like this:

```text
-61 dBm, noise -92 dBm, SNR 31 dB, 780 Mbps link rate
Channel 149, 80 MHz, 5 GHz, Wi-Fi 6
```

| Value | Meaning |
| --- | --- |
| -61 dBm | Signal strength. A value closer to 0 is stronger. |
| noise -92 dBm | Background noise. A value further from 0 is quieter. |
| SNR 31 dB | How far the signal is above the noise |
| 780 Mbps link rate | The rate at which the Mac now sends to the access point. Real transfers are slower. |
| Channel 149, 80 MHz, 5 GHz, Wi-Fi 6 | The channel, its width, the band and the Wi-Fi generation in use |

A value that macOS does not supply is left out.

### Top apps and Peak

**Top apps** names up to three apps with their share of all traffic, such as `Top apps (~81%): Firefox`. Beacon measures this only while the menu is open. The last list stays there, marked **(stale)**, until a new one replaces it about four seconds after you open the menu. From then on the list covers the last ten seconds.

**Peak** is the highest rate since you joined this network, or a dash until there was traffic. It is an average over one second while the menu is open, and over about six seconds while it is closed. A short burst in the background therefore shows lower than it was.

## Speed test

Click **Run speed test** to start, and **Cancel speed test** to stop. Both are in the menu and in the window. The menu stays open, so that you can watch. Click outside it or press Escape to close it. The test uses Cloudflare. It takes about 5 seconds on a fast connection and about 30 on a slow one.

A result looks like **Last test: 268↓ / 41↑ Mbps · 9ms, 38ms loaded**. It shows download, upload, latency before the test and latency during it. If the last value is much higher, calls and games lag while the connection is busy.

| Network | Data used |
| --- | --- |
| Most connections | Up to 32 MB |
| Connections from about 100 Mbps | Up to 64 MB |
| Low Data Mode, or a metered network such as an iPhone hotspot | Up to 8 MB |

A result with `≥`, such as **≥480↓**, is a lower limit. The data was used up before the connection showed its full rate.

If the menu says **too many tests, try again later**, Cloudflare refuses more tests from your address for now. This can take an hour.

## History

The lower part of [the window](#the-window) shows the last hour, day or week.

| Number | Meaning |
| --- | --- |
| **Online** | Share of the measured time without an outage. It is rounded down, so 100% means that there was none. |
| **Outages** | How many there were, and how long they lasted together |
| **Median latency** | Half of the time the latency was lower, half of the time it was higher. |
| **Weakest signal** | The lowest reading and its rating |
| **Roams** | How often the Mac moved to another access point of the same network |

The line below says how much of the time was measured. Beacon cannot measure while the Mac sleeps or while the app is closed. That time counts as neither online nor offline.

Three charts show signal, latency and packet loss on one time axis:

- A line breaks where nothing was measured.
- The light band below the signal ends at the weakest reading. The dashed lines are the lower limits for Excellent, Good and Fair.
- An outage is shaded and has a red bar on top. A very short one is drawn wider than it was, so that you can see it.
- A thin upright line is a roam. A dotted one is a change of network.
- Move the pointer over the charts to read all values of one moment.

Below the charts are the 20 newest events. When a VPN starts, the list says **Network changed to VPN**. **End not recorded** means that Beacon was not running when the outage ended. Then only the measured time counts.

## Notifications

Beacon tells you when something about your connection is worth knowing. Notifications make no sound.

| Notification | When it comes |
| --- | --- |
| **No internet connection** | No website has loaded for 30 to 60 seconds. The text names the likely cause. |
| **No network connection** | The Mac lost its network and has not found another one. |
| **Login needed** | The network has asked for a login for two minutes. |
| **Back online** | The internet has worked again for 20 seconds after one of the three above. The text says how long it was down. |
| **Connection keeps dropping** | The connection was lost four times within two hours. |
| **Weak Wi-Fi signal** | Wi-Fi carries your traffic, and the signal was Weak for five minutes. |

News about the connection replaces the news before it. Click a notification to open the window with the history.

Beacon would rather say too little than too much:

- Switching Wi-Fi off, closing the lid and changing networks are not outages. Neither is a slow connection.
- After a drop, the next outage must last longer before you hear about it. The time grows from 3 to 24 minutes with the number of drops in the last two hours.
- A weak spot gives one notification, even if you sit there all day.
- There are at most four notifications an hour. Only **Back online** can come on top of that.

To turn all of them off, use **Options → Show notifications**. To turn off only the last kind, use **Options → Show weak Wi-Fi notifications**. What happens while they are off is not reported later.

macOS asks once whether Beacon may send notifications, and it blocks them until you say yes. The question comes as a notification itself, so it is easy to miss. While macOS blocks them, the menu has the row **Notifications are blocked in System Settings…** Click it to open the right page. If you want no notifications, turn off **Options → Show notifications**, and the row disappears.

## On battery

On battery and in Low Power Mode, Beacon checks the connection every 10 seconds instead of every 3. As soon as something looks wrong, it goes back to every 3 seconds. An outage can therefore show up to about 7 seconds later. Low Power Mode has this effect on a desktop Mac too.

## What Beacon costs

| State | Share of one processor core | Memory |
| --- | --- | --- |
| The window is closed or behind other windows | 0.4 to 0.5% | 27 to 47 MB |
| You can see the window | 0.7 to 1.2% | 27 to 37 MB, or up to 62 MB with the charts of a full week |

This was measured in December 2026 on GitHub's Macs with macOS 15, 26 and 27. A MacBook on battery, with the window behind other windows, needed 0.2% of one core and 59 MB. Helper programs add less than 0.1% while the menu is closed.

NetMenu, on which Beacon is based, took 2.4 times as much processor time in the background on macOS 26, and 3.5 times as much on macOS 15.

[The heartbeat in the diagnostic log](LOGS.md#heartbeat) shows what Beacon takes on your Mac.

## Your data

There is no account and no analytics. Beacon uses the network only for its checks, the name lookups that they need, and the speed tests that you start. It keeps these records on your Mac:

| Record | Contents | Limit |
| --- | --- | --- |
| History | Averages over 15 seconds, and every outage, roam and change of network | At least the last 30 days, at most 28 MB |
| Stats file | Latency, health, rates and Wi-Fi values once a minute, and each speed test | 100 MB |
| Diagnostic log | What Beacon saw and did. If the menu shows something that looks wrong, look here. | About 30 MB |

[Logs](LOGS.md) describes the files and how to delete them.
