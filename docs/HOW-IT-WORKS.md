# How Beacon works

This page gives the rules behind each number and the reasons for them. The [user guide](USER-GUIDE.md) says what the numbers mean day to day.

One rule holds everywhere. A value that was not measured stays empty. It never counts as zero, as good or as bad.

- [Activity levels](#activity-levels): how often Beacon measures
- [Probes](#probes) and [latency](#latency): what it sends, and which answers it trusts
- [Connection health](#connection-health), [local connection health](#local-connection-health) and [recent trouble](#recent-trouble-and-reconnects): how it scores the answers
- [Where a problem is](#where-a-problem-is)
- [Wi-Fi](#wi-fi), [throughput](#throughput-and-peaks), [top apps](#top-apps) and the [speed test](#speed-test)
- [History](#history), [notifications](#notifications) and [reliability](#reliability)

## Terms

| Term | Meaning |
| --- | --- |
| Packet | A small piece of data. A network cuts everything it carries into packets. |
| Ping, ICMP | A test packet that asks for an answer. ICMP is the protocol behind it. |
| Latency, round-trip time (RTT) | How long it takes until the answer is back |
| Loss | The share of packets that got no answer |
| Jitter | How much the latency changes from one packet to the next |
| Router | The device that connects your network to the internet |
| Access point | The radio that your Mac talks to over Wi-Fi. It is often in the same box as the router. |
| DNS | The service that finds the address for a name such as `google.com` |
| DHCP | The service that gives your Mac its address in a network. Usually the router does it. |
| TCP, TLS, HTTPS | The usual way to fetch a web page. TCP makes the connection, TLS proves who answers and encrypts it, and HTTPS asks for the page. |
| Hop | One of the devices that pass a packet on, on its way through the internet |
| IPv4, IPv6 | The older and the newer kind of internet address. Many websites work only over IPv4. |
| Login page | The page of a hotel or cafe network that you must fill in first, also called a captive portal |
| Probe | Any of the small tests that Beacon runs |

## Activity levels

Beacon does as much work as the situation needs. Every repeated job takes its interval from the current level. The first level that applies counts, from top to bottom:

| Level | When | Rates | Probes | Wi-Fi reading | Traffic of apps | Timer wakes a minute |
| --- | --- | --- | --- | --- | --- | --- |
| Menu open | The menu is open | 1 s | 3 s | 2 s | yes | 60 |
| Trouble | Something failed or got worse | 1 s | 3 s | 5 s | no | 60 |
| Normal | None of the others | 5 s | 3 s | 5 s | no | 19 |
| On battery | Battery or Low Power Mode, without trouble | 5 s | 10 s | 5 s | no | 12 |

Low Power Mode counts as battery on every Mac, because the user asked to save energy. Power from a UPS does not count.

- The jobs in the table share one timer, because each wake costs energy even when little is done. Jobs that are almost due run in the same wake.
- A job may run early by 15% of the shortest interval. It may also wait past its time for up to 35% of its own interval. At the normal level, the rates and the Wi-Fi reading therefore run with every second probe, which is every six seconds.
- macOS may fire the timer later by up to 10% of the wait, to join the wakes of other apps. The last column therefore differs a little from minute to minute.
- A change of level takes effect at once. The time since the last run counts against the new interval.
- Trouble that has gone on for ten minutes uses the normal level, also on battery. The probes stay at three seconds then. Only the rates and the menu bar slow down, because an outage can last all night.
- After sleep, every job is due and runs once. Missed runs are not repeated.

This is what happens in one minute at the normal level:

| Work | Times a minute |
| --- | --- |
| Five pings and a router probe. Their answers come within the same half second. | 19 |
| Rates, menu bar, history and notifications | 10 |
| Wi-Fi reading | 10 |
| Website check, and the check for a login page | 4 |
| Network name and router | 3 |
| Write to the history file and to the stats file | 1 |

On a network that blocks pings, websites are checked 19 times a minute, and pings that end without an answer add about 6 wakes. Nothing else in the app repeats, apart from the [watchdog](#reliability) once a minute. It can wait up to 30 seconds, so that macOS can join it with another wake.

### Trouble

Trouble brings probing back to full speed. These are the signs:

| Sign | It counts for |
| --- | --- |
| A new network, a wake, the end of a speed test, or a switch between IPv4 and IPv6 pings | 17 seconds, enough for the first score |
| No website loaded in the last round | Until one loads, or 30 seconds without a new result |
| No website loaded, or three pings of one round were lost | 60 seconds from the last such moment, so that it leaves the score as soon as on power |
| A login page, or websites that load only over IPv6 | 15 seconds |
| A ping, router probe or HTTPS reading failed, and the same target had answered within the last minute | 15 seconds |
| A reply so slow or uneven that it causes a [warning](#recent-trouble-and-reconnects) | 15 seconds |
| Slow replies ended after more than a minute | 30 seconds, at most once in ten minutes |

A failed ping is one that was lost, answered by equipment nearby, or could not be run.

- A failed probe and a slow reply count for one minute at most, and again after a minute without them. A satellite link is slow all day, and full speed would only drain the battery. The warning itself stays.
- The same limit holds for a login page while websites load, and for a failure of IPv4 while IPv6 works. Some networks block the login page check of Apple or have no IPv4, and work well.
- Two targets that fail within 15 seconds always count, because then the link itself loses packets.
- A target that has been silent for a minute, or that never answered, is no sign of trouble. Many networks block pings.
- Without a network there is no trouble, because there is nothing to measure.

### How soon an outage shows

This is the longest time from the start of a fault until the menu shows it:

| Fault | Normal | On battery |
| --- | --- | --- |
| All packets vanish | 26 s | 33 s |
| Connections fail at once | 8 s | 15 s |
| A login page appears | 11 s | 18 s |
| The DNS server refuses every name | 20 s | 24 s |
| The DNS server stays silent | 38 s | 43 s |
| Packets vanish on a network that blocks pings | 18 s | 25 s |
| Connections fail on a network that blocks pings | 3 s | 10 s |

The numbers come from a simulation. `ProbeRhythmTests` repeat it for every row but the silent DNS server. Slow probing adds less than one slow interval, because the first failure brings back full speed.

## Probes

At launch the health rows say “identifying network…” until Beacon knows the network. Probes and rates start then. A later change of network discards the old measurements.

Beacon runs these checks:

- ICMP pings to `1.1.1.1` (Cloudflare), `208.67.222.222` (OpenDNS), `8.8.8.8` (Google), `9.9.9.9` (Quad9) and `google.com`. The four addresses belong to four operators, so trouble at one of them costs one address. Only `google.com` also needs DNS. The logs call these pings WAN probes.
- A probe to your router, with ICMP or one of the [other protocols](#local-connection-health). It needs Local Network access.
- A fetch of `captive.apple.com`, the page that macOS uses to detect a login page.
- The website fetches for [connection health](#connection-health).

Router probes and pings start every three seconds, or every ten seconds [on battery](#activity-levels). A round can start a little earlier or later to share a wake with other work.

While everything answers, the login page check and the website fetches run every 15 seconds, or every 20 seconds on battery. They run with every round while IPv4 websites fail, in the first minute of a login page, and while targets that worked fail. Slow replies alone bring no extra website checks. On a network that blocks pings, the website checks stay in every round, because they are the first to notice an outage.

- Each ping target, the router, the website checks, the login page check and the HTTPS fallback has its own lane. A slow request holds up only its own lane, and each lane runs one request at a time.
- The ping targets start together as a round. A target that still waits for its timeout misses rounds and joins the next one after it finishes.
- Each reply and each timeout counts as soon as it arrives. A round that is not complete is updated in place, so five replies of one round are not five samples. Open requests do not count as lost.
- Results that belong to an earlier network or overlap a speed test are discarded.

### How a ping is measured

Beacon sends pings itself and does not start `/sbin/ping`. It needs no administrator access for that. Its socket also sees replies to the pings of other apps. A reply counts only if its identifier, sequence number, source address and random payload match a request. The time of arrival comes from the kernel, as with `ping`. A change of the clock in between cannot distort the result.

The socket is read only when macOS reports a packet, so nothing wakes while none arrives. If the socket fails, the next ping opens a new one. If macOS allows no such socket, Beacon uses `/sbin/ping` for IPv4. IPv6 pings are then unmeasured.

A probe that Beacon could not run is *unmeasured*. Examples are a target whose name did not resolve, a helper that did not start and a ping whose socket failed. It never counts as lost, so a problem on the Mac cannot look like a bad network.

### IPv6

If a website round finds that IPv4 fails and IPv6 works, the pings switch to ICMPv6. The targets are then `2606:4700:4700::1111`, `2620:119:35::35`, `2001:4860:4860::8888` and `2620:fe::fe`.

- Latency, loss, jitter and the displayed values start again, so that broken IPv4 pings cannot spoil the values of the working path. Replies from before the switch are discarded.
- Website checks continue for both kinds of address. An IPv4 site that works switches the pings back.
- The IPv4 warning and the lower score still rest on the website checks.

### HTTPS fallback

Where pings are blocked, Beacon measures latency with an HTTPS request instead. The fallback starts when no usable ping has arrived within the first eight seconds, which is the timeout of a ping. Later it starts when two things are true:

- The last usable reply is more than ten seconds old.
- Pings have gone unanswered for at least seven seconds. This matters on battery, where replies are ten seconds apart on a healthy network.

The fallback tries two addresses of Cloudflare one after the other, each for up to 15 seconds. It never delays ping results. While the pings use IPv6, the fallback uses IPv6 too. A login page on IPv4 stops only the IPv4 fallback.

## Latency

| Display | Meaning |
| --- | --- |
| `24ms` | The median of the last five successful ping rounds, with the fastest trusted reply of each round |
| `~180ms` | Pings are blocked, so this is the time to fetch a Cloudflare trace page over HTTPS. Beacon verifies the content, so that a proxy cannot fake the answer. While a login page is found on IPv4, no new fetch starts. |
| `✕` | No trusted latency has arrived yet, or the last one is over 60 seconds old. |

Beacon never shows the time of a bare TCP or TLS connection. Hotel and in-flight proxies can answer those locally in a few milliseconds.

The menu bar and the RTT of **Internet health** share this median, so a single spike has less influence. Rounds without a trusted reply are left out. The HTTPS fallback uses up to five readings of its own, and the two kinds are never mixed. The score does not use this median. It has its own [weighted history](#the-score).

### Local answers

Hotel and in-flight networks often answer popular addresses such as `1.1.1.1` from equipment one to three hops away, in 1 to 80ms. The real round trip can take 700ms or more. Beacon therefore rejects a reply as local in two cases:

- It comes from at most three hops away.
- It comes from at most six hops away and is at most 15ms slower than the last reply of the router to a ping. A router reply is used for seven seconds plus one probe interval, which is until just after the next one is due.

The number of hops comes from the TTL of the reply, a counter that each hop lowers by one.

## Connection health

The percentage next to the latency first asks whether ordinary websites load. Only then does it rate how good the connection is.

### Website checks

Beacon fetches `https://www.fastly.com/robots.txt` and `https://www.google.com/humans.txt`, past all caches and with a timeout of 8 seconds each. At least one must return a successful HTTPS response with the expected content. Redirects, login pages, name lookups and TCP or TLS handshakes do not count. The login page check of Apple and the Cloudflare trace do not count either, because a network can allow those and block everything else.

Each check opens one new connection, because an old one can keep working when new ones cannot be made:

- Nothing is reused. There is no open connection, TLS session, early data, cookie or cached page from an earlier check. An expired answer from the DNS cache is not accepted.
- The certificate is checked against the authorities that macOS trusts and against the name of the site. A login page that answers in place of the site fails here.
- The whole reply must arrive, with at most 64 KB of content. Redirects are not followed.
- One deadline covers everything, from the name lookup to the last byte.
- No proxy is used, because a proxy can hide a broken connection. Beacon makes the requests itself, but the network framework of macOS follows the proxies in System Settings. While a proxy is set there, Beacon therefore runs `curl`, which ignores that setting. It also does this for a check whose connection went through a proxy anyway, which can happen with iCloud Private Relay. A network where only a proxy reaches the internet therefore looks like an outage.

The login page check works in the same way. It uses plain HTTP, either address family and a deadline of 4 seconds.

IPv4 and IPv6 are checked separately:

- Each round starts one site for each family. The two families start with different sites, and the first site alternates from round to round. The other site is fetched as soon as the first fails, or beside it if the first has not answered within 2 seconds.
- A healthy round therefore makes two fetches, and a failing one four. A family counts as unreachable only after both sites have failed. If both hang, that takes up to 10 seconds, or 11 if the DNS server stays silent.
- If the Mac has no route to the public IPv6 internet, the IPv6 fetches count as failed without being started. The result is the same, and a healthy round makes one fetch.

### When IPv4 fails

A failure of IPv4 is critical. A failure of IPv6 alone is normal. It neither lowers the score nor gives a warning.

- Beacon confirms the failure after two rounds in a row in which both IPv4 sites fail. If IPv6 works, the score is then divided by **3** and rounded, with a minimum of 1%. Before the first score, verified IPv6 access starts at 33%. Without working IPv6 the score is **0%**.
- The change takes effect without calibration or smoothing. A working HTTPS fallback cannot hide it.
- The warning in the menu bar stays while the failure is confirmed.
- One successful IPv4 site clears the failure at once. A round in which an IPv4 check could not run neither confirms nor clears it. The evidence expires after 30 seconds, and a change of network clears it.
- Only a successful IPv4 site allows the slower rhythm of healthy website checks.

### When no website loads

If no site loads in a round, the score drops to **0%** as soon as there is a second sign, whatever the latency shows. One of these is enough:

- The HTTPS fallback failed recently, and there is no recent usable ping.
- A login page is found.
- The next round of website checks fails too.

Checks that could not run are left out, and a round without any result is no failure. No round counts twice. The evidence expires after 30 seconds without a new result. While Beacon waits for the second sign, the row says **websites failed · rechecking**. After that it says **internet sites unreachable**, or **IPv4 internet unavailable** once a failure of IPv4 is confirmed without working IPv6.

Beacon names DNS as the fault if all of these are true:

- Every IPv4 check failed because the name of the site was not found.
- No IPv6 check got as far as connecting.
- A ping that was sent within the last ten seconds, and after the lookups began to fail, was answered.
- The pings lose less than 10%. A lookup is sent again after some seconds, so a few lost packets cannot make all of them fail.

A DNS server that never answers looks at first like a slow website. So if a check runs out of time before it has a connection, Beacon asks for the name once more, for at most one second. No answer means that the name was not found.

The row then says **DNS not resolving names; pings still answer**. Before the failure is confirmed, it says **DNS lookups failed · rechecking**. The score is the same as for any other failure, because websites still do not load. With more loss, or without an answered ping, it is an ordinary outage.

### The score

When websites load, the score rests on the probes of the last 60 seconds. A probe has the weight `2^(-max(0, age in seconds) / 15)`. That is 1 for a new one, 0.5 after 15 seconds, 0.25 after 30 seconds and 0.0625 after 60 seconds. Older ones are left out.

```text
T = recency-weighted median RTT in milliseconds
J = recency-weighted mean absolute consecutive RTT change to the same target, in milliseconds
P = recency-weighted packet loss in percentage points (3 means 3%)

D = 40 + T/2 + J
lossCost = max(0, P - 1) / 4
delayCost = (max(0, D - 150) / 200)^2
health = round(100 * 2^(-lossCost - delayCost))
```

| RTT | Jitter | Loss | Health |
| --- | --- | --- | --- |
| 20ms | 50ms | 0% | 100% |
| 100ms | 50ms | 0% | 100% |
| 300ms | 50ms | 0% | 87% |
| 600ms | 50ms | 0% | 37% |
| 20ms | 50ms | 3% | 71% |
| 300ms | 50ms | 5% | 43% |

- `T/2` is the time in one direction. `40 + J` allows for processing and buffering in a call app.
- A delay budget `D` up to 150ms and loss up to 1% are free. Each further four percentage points of loss halve the score. The delay penalty has no upper limit.
- Jitter counts in full and not in relation to the latency. A connection with low latency can therefore take more of it before its score falls.

The structure follows [ITU-T P.940, §7.1](https://www.itu.int/epublications/publication/itu-t-p-940-2025-03-computational-model-used-for-the-monitoring-and-quality-assessment-of-videotelephony-services), which describes how jitter adds to the delay or the loss of a call. The constants are our own and not from that standard. The score is an estimate and not a validated prediction of call quality.

Loss counts only targets that answered at least once in the window. Rejected local answers and unmeasured probes are left out. So is a target whose loss is more than 10 percentage points above that of the others and less than 1% likely at their rate. A majority of the answering targets always stays. One server that limits pings can then not look like a bad connection. If no target has a trusted reply, loss is the share of rounds without a usable result. With the HTTPS fallback, a failed attempt counts as lost.

Jitter compares each reply with the one before it from the same target. If no target answered twice, it compares the results of neighboring rounds. The score never mixes pings with the HTTPS fallback. It uses the kind that answered last.

On battery the score follows two more rules, so that it means the same as on power:

- The seven extra seconds between two probes do not age a result. A score then rests on about the same number of probes at every pace, and a result counts for up to about 200 seconds. Without this rule, one lost ping would weigh as much on battery as three lost pings on power.
- Two neighboring pings are further apart, so a latency that drifts slowly would look like jitter. Beacon therefore reduces each change by the square root of 3 seconds divided by the interval. At ten seconds, that is by almost half. If the latency jumps at random with every ping, the score shows only about 60% of that jitter.

The displayed score is an average over 10 seconds and changes at most once every 10 seconds. Until three rounds of probes are complete there is no score. The icon in the menu bar is pale then, and a spinner stands in for the number. While there is no latency yet, the numbers in the menu bar are `✕` and no score. A confirmed outage shows at once. After it, the 0% does not enter the average.

After a wake or a change of network, failures are ignored until something answers, for at most 30 seconds. The moments that Wi-Fi needs to reconnect can then not lower the score for the next minute.

## Local connection health

The **Local router** row uses the same window, weights, formula and smoothing as internet health. The menu rounds latency and jitter to whole milliseconds, and the score uses the full values.

Beacon finds the router from the routes of macOS, also behind a VPN. The score does not depend on website checks. During a speed test nothing is sent to the router. A change of network and a wake clear the history. For up to 30 seconds after launch, wake or a change of path, missed replies are ignored until the router answers.

If the router does not answer ICMP, Beacon tries DNS, TCP 443, TCP 80 and then IPv4 DHCP INFORM. It keeps the first one that works, and tries the better ones again from time to time. A wake, a change of network and each speed test start again with ICMP.

- Each protocol has its own pause between trials: 30 seconds, 60 seconds, two minutes, then five minutes, each ±20%.
- A successful trial leads to two confirmations at the next wakes, at least one second apart. Three successes choose the protocol. If it then fails twice in a row within 15 seconds, or 50 seconds on battery, the previous one comes back.
- Trials do not enter the health values, and the normal measurements keep their interval.
- Once a protocol is chosen, missing replies count as loss. After three failures Beacon tries the others, at most once every 30 seconds. The failures still count when that succeeds. Before any protocol is chosen, the others are tried after the first ICMP failure. That failure does not count if one of them answers.
- A change of protocol keeps the loss history. Latency and jitter have a history for each protocol, and the smoothing starts again. Different response times can then not look like jitter.

A router that has never answered is unavailable, and the row says why. One that answered and then falls silent shows as loss. Probes that the Mac cannot send are left out, unless the network itself cannot be reached. That counts as loss.

- DNS asks the router itself a small question, a [nonrecursive root SOA query](https://www.rfc-editor.org/rfc/rfc1035.html). Any matching reply shows that the router is there, whatever it says.
- TCP measures how long it takes to open a connection or to get a refusal. It sends no data.
- [DHCP INFORM](https://www.rfc-editor.org/rfc/rfc2131.html#section-4.4.3) asks the router for the network settings. The reply is never applied, and the address of the Mac stays as it is.
- DHCP is skipped if the router has an IPv6 address, if the Mac has no real IPv4 address, or if macOS denies the socket.

Each of these probes has a deadline of one second and cannot leave the local network. Their times include the work of the router or of the Mac, so they cannot be compared with a ping. The menu and the stats file name the protocol. These times are never used to detect [local answers](#local-answers).

## Recent trouble and reconnects

The menu bar warns at once for one of these, with a triangle as its icon or with a `⚠` beside the score:

- a missed reply from a target that answered before
- a penalty above 5% for latency, or for additional jitter
- a website round in which no site loaded over either address family

Router probes and HTTPS readings follow the same rules as pings. Latency warnings use the delay cost without jitter. Jitter warnings use only the extra cost of the latest change in RTT. On battery this change counts for three tenths, because the two pings are ten seconds apart instead of three. All warnings skip the calibration and the smoothing of the score.

A warning ends ten seconds after the last event. While probes are ten seconds apart, it ends after 17 seconds, so that it does not go out before the next reply can renew it. A warning about websites always ends after ten seconds.

A target gives no loss warning if it has not answered since the last change of network, wake or switch between IPv4 and IPv6. Unmeasured probes never give one.

The icon is also a triangle while the menu names [the place of a problem](#where-a-problem-is). Without a network, or while no website loads, it is a crossed-out network instead.

**N reconnects in past 5 mins** appears after at least three complete reconnects within five minutes. It counts changes of the network path from connected to disconnected and back. The start of the app, a wake, repeated messages and changes of details do not count. Old reconnects leave the count even if nothing new happens.

## Where a problem is

Every internet probe also crosses the link to the router. So Beacon compares the two paths:

- The internet path is fine: there is no problem. It does not matter how badly the router answers its own probes.
- At least half of the loss or delay is on the link to the router: the problem is there.
- Less than half is on the link: the problem is behind the router.

The first row that fits gives the answer. “Unknown” means that Beacon names no place.

| What Beacon sees | Place |
| --- | --- |
| Wi-Fi is off, and no other link is in use | No network |
| Wi-Fi has joined no network, and the internet does not answer | No network |
| Wi-Fi has joined, but macOS has no route to the internet | No network |
| No route, and Wi-Fi cannot explain it | No network |
| A login page, and nothing behind it answers | Login page |
| No report about the internet yet | Unknown |
| Websites load over IPv6 and not over IPv4 | Internet |
| No website loads, names are not found, and [few pings get lost](#when-no-website-loads) | DNS |
| No website loads, and the router loses less than 3%, or pings still come back | Internet |
| No website loads, and the router cannot be used as evidence or loses less than half | Unknown |
| The latest website check failed, and no other check confirms it | Unknown |
| Websites load, but neither pings nor HTTPS probes get an answer | Unknown |
| Less than 3% is lost, and delay costs less than a tenth of the score | No problem |
| At least half of the loss or delay is on the link, and the signal is Weak | Wi-Fi |
| The same with a Good or Excellent signal, a cable or a phone | Router |
| The same with a Fair or unknown signal | Unknown |
| Less than half of the loss or delay is on the link | Internet |
| The router cannot be used as evidence, or the loss is not clear enough yet | Unknown |

HTTPS and some VPNs send lost packets again, so loss shows as delay or not at all. With HTTPS probes alone, Beacon therefore does not blame the link for loss.

### How the answer stays steady

- **Loss must be clear.** The router gets one probe where the internet gets five, so chance matters. Beacon adds up the new loss of the router and takes off half of the new loss of the internet. Clearly above zero, the packets get lost on the link. Clearly below zero, they get lost behind it. In between, the cause is not clear yet.
- **Ten seconds.** Any other answer must stay the same for ten seconds before the row changes. What macOS reports, an outage and a failed website check show at once. When Wi-Fi comes back, the row says “Checking the connection.” until something is known.
- **A lower limit for the end.** A problem starts at 3% loss and ends below 1.8%. Delay has the same rule. With one limit for both, the row would switch back and forth.
- **Old loss does not count.** A report covers one minute, so it still shows the loss of an outage that is over. Beacon counts only loss from after the outage. The same holds when the signal changes between Weak and Good, for example because you moved closer.
- **Routers that drop probes.** Some routers forward everything but ignore many probes that are sent to them. While the internet is fine, Beacon notes how much the router usually loses. From 3% on it no longer uses the router as evidence, and the answer is “not clear” instead of “router”.

### What Beacon cannot tell apart

- **A router fault and a busy radio channel.** With a good signal both look the same.
- **The modem, the line and the provider.** All are behind the router. With a VPN, the VPN server is too.
- **A router that drops probes, if the trouble was there from the start.** Beacon learns this only while the internet is fine. Before that, it can blame such a router wrongly.
- **Two faults at once.** The row names the place with at least half of the loss.
- **A fault that has just moved.** The old place can stay for one to two minutes.
- **Short or small faults.** An outage of less than about 20 seconds ends before its place is clear. Below 5% loss the place is usually not clear.

[Development](DEVELOPMENT.md#changing-the-fault-finder) has the limits and shows how to test a change.

## Wi-Fi

### Rating

| Rating | Signal at least | Signal above noise at least |
| --- | --- | --- |
| Excellent | -55 dBm | 35 dB |
| Good | -67 dBm | 25 dB |
| Fair | -75 dBm | 15 dB |
| Weak | any lower value | any lower value |

The lower of the two ratings counts. A strong signal in a noisy place still performs badly. If there is no noise value, only the signal counts. The menu, the charts, the fault finder and the notifications share this rating, so they never disagree.

### Reading the radio

Beacon reads the radio as often as the [activity level](#activity-levels) says. When macOS reports a change of power, link, network or access point, Beacon reads at once. It never starts a Wi-Fi scan.

The network name and the Wi-Fi standard belong to the access point. Beacon asks for them only after a change and once a minute.

A reading counts for 30 seconds. If macOS stops answering, the signal is unknown after that, in the menu and in all rules.

macOS answers a failed request with an empty value. To the question whether Wi-Fi is on, it then answers “off”. Beacon therefore asks twice before it reports that Wi-Fi went off.

The network name comes from CoreWLAN or from `ipconfig getsummary`. If neither gives a name, Beacon says “Wi-Fi” or “VPN” instead.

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

A short loss of the link counts, because a Mac often loses one access point before it finds the next. Those are the roams that people notice. A router with a radio for each band has one identifier for each radio, so a move between its bands is a roam too.

The signal before a roam is the last one from the old access point, if it is at most 15 seconds old. The signal after it is the first one from the new access point. If macOS gives no signal just after a roam, the event waits up to 15 seconds for the first real value. It keeps the time at which the new access point was first seen.

### What counts as a new network

A change of interface, connection type, router or network name starts a new network, and the measurements start again. A roam does not. Beacon should show what a roam costs, and a new start would hide exactly that.

Beacon notices a wake and a change of the network path at once. It finds a new name or router on the same path within 18 seconds.

Without Location access Beacon does not know the name. When it learns the name of the present link, for example just after launch, that is not a change.

## Throughput and peaks

Download and upload rates come from the byte counters of the physical `en*` interfaces of the Mac. That includes traffic in the local network. It leaves out loopback and VPN tunnels, because the bytes of a tunnel already cross a physical interface.

Beacon reads the counters once a second while the menu is open or during trouble, and every five to seven seconds otherwise. A rate is the number of bytes since the last reading, divided by the time that really passed. The time between readings therefore does not change it.

- **Traffic** is an average over about five seconds.
- **Peak** is the highest average between two readings since joining the network. A burst of one second that falls into a six-second reading shows as a sixth of its rate. Readings less than 0.75 seconds apart do not count for peaks. A [new network](#what-counts-as-a-new-network) resets the peaks.
- A long gap between two readings means that the Mac slept. Its bytes are left out, and measuring starts again. The limit is three planned readings and at least five seconds. That is 5 seconds while Beacon reads once a second, and 15 seconds in the background.

## Top apps

Beacon runs `nettop` only while the menu is open, because `nettop` reads the counters of every socket on the Mac. It starts a quarter of a second after the menu opens, so a menu that closes again at once starts nothing. The first measurement takes three seconds and the next ones ten. When the menu closes, `nettop` is stopped at once. A new one starts only when the last one has ended.

The row lists the apps with the most bytes, down and up together, until they reach 80% of all traffic. It lists at most three. `Top apps (~64%): Firefox, Dropbox, Spotify` means that three apps did not reach 80%. The row changes at most every 10 seconds, except for the first new list after the menu opens.

| The row says | When |
| --- | --- |
| **(stale)** in place of the share | The list is over 15 seconds old, the last measurement failed, or the network has just changed. |
| **measuring…** | There is no list yet. |
| **unavailable** | There was no valid measurement for a minute, or the first three failed. |
| **no traffic** | The interfaces moved no bytes. |

A measurement in which the interfaces moved bytes but no app did counts as failed.

The traffic of a process counts for the app that started it. Beacon follows the chain of parents, so `ChatGPT → shell → curl` counts for ChatGPT. Helpers inside an app count for the outermost app.

- The chain is read once a second and kept only for the current measurement, also for parents that have ended. If a process ID is used again, nothing is attributed through it.
- A process without an app is known by the path of its executable. If the path is unknown or the process ID was used again, name and ID stand for it. Each such process is then an entry of its own.
- Apps are added up by their path and never by their name.
- Beacon can miss a process that lives for a very short time. A VPN, a proxy or a shared service can appear as the owner of traffic.
- The helpers that Beacon runs count for Beacon, such as `curl` for some of its checks.

`nettop` covers TCP, UDP and QUIC on Wi-Fi and wired interfaces, with local traffic and without loopback. It needs no administrator access and no permission. The shares are approximate, because the counters of sockets and of interfaces differ. Traffic without an app stays in the total. If the apps add up to more than the interfaces, their sum is the total. The same is true if the interface counters are missing.

A full ten-second measurement also gives the stats file a [snapshot of the open connections](LOGS.md#connection-snapshot). The short first measurement does not.

## Speed test

The speed test measures download and upload against Cloudflare (`speed.cloudflare.com`). It should be accurate from a satellite link to gigabit fiber and use as little data as it can.

- Four connections run at once, because a single one often cannot fill a fast or lossy link. An upload uses eight if the download reached 50 Mbps. Its 12 MB are gone in half a second on a line of 200 Mbps, and four requests at a time do not fill the line that soon. On a slow line, eight first requests would take too long.
- Requests start at 64 KB and grow or shrink between 16 KB and 8 MB. Each should take about 0.75 seconds for download and 0.4 seconds for upload, or longer on a link with high latency.
- Downloads skip the sizes between 1 and 2 MB. Cloudflare serves about 30 downloads of 1.1 to 2 MB to one address, and then refuses more of this size for an hour. One speed test could use up to 8 of them.
- Throughput is the number of bytes that all connections moved per second, without the ramp-up. The ramp-up is one second, or four idle round trips if that is longer, and at most three seconds. At least the last half of the bytes always counts. When the data is used up, the tail in which connections finish one by one does not count.
- A fast link uses up its data in less than a second. Only its fastest half counts then: the stretch with half of the bytes that took the least time. Real connections sometimes lose the end of a request and send it again up to some seconds later. With this pause, a link of 100 Mbps could read less than 10.
- Upload bytes count only when the server has confirmed them. Bytes that enter the send buffer would give about twice the real rate on a fast link. The bytes of a request then count evenly over its time. If they all counted at its end, the result would depend on where the last large requests end, and could read 25 to 40% low.
- A direction stops when throughput stays within 10% for two seconds after the ramp-up, and the last requests took at least five times as long as the quickest one. It also stops after 12 seconds, when its data is used up, or after 8 seconds without data. When its data is used up, it does not wait for a last request that hangs.
- Idle latency is measured before the test, and latency under load during each direction. It uses a separate connection. The value is the HTTP round trip minus the server time that Cloudflare reports.

| Data use | Budget |
| --- | --- |
| Normal | 32 MB: up to 20 MB download, the rest (at least 12 MB) upload |
| Fast links (at least 150 Mbps when a direction reaches its limit, or less than a second until then) | Grows once for each direction, to 40 MB download and 64 MB in total |
| Low Data Mode or a metered network such as an iPhone hotspot | 8 MB, never grows |

Every request reserves its full size before it starts, and nothing is given back. The payload can therefore never exceed the budget. HTTP and TLS add about 1 to 3%.

A direction can use up its data before the link shows its full rate. The result is then a lower limit and shows with `≥`. This is the case when the second half of the measured bytes moved more than 30% faster than the first half. It is also the case while the last requests take less than five times as long as the quickest one. Each request waits for a round trip and for the server, and between short requests these waits hide the real rate.

- If one direction fails, the result of the other stays as a **Partial test**, and the menu names the failure, such as **upload: timed out**.
- A [change of network](#what-counts-as-a-new-network) stops the test and marks it as failed. The stats file still gets the event. Its rates must not be read as results for the first network.
- Internet and router health ignore probes during the test, because it fills the link on purpose.
- After a complete test, the next one is possible after 60 seconds, and after a failed or partial one after 15 seconds. After a cancellation without a usable result there is no wait. If one direction had a result, it stays as a partial test, with its 15 seconds.

## History

### What is stored

A history point covers 15 seconds. It holds averages of signal, noise, link rate, latency, loss and health, and the weakest signal.

- Each ping result is one measurement: a latency for a reply, and a loss of 0% or 100%. Results count from the first ping on, also while there is no score yet.
- A target that has not answered since the Mac joined this network or woke does not count, because the network may block pings. For a target that did answer, a [local answer](#local-answers) counts as lost.
- If only the HTTPS fallback answers, it gives the latency and no loss. Its failure is loss only if it has worked on this network before. While a ping was answered in the last ten seconds, its result is ignored.
- Health is the score without smoothing. It is empty until there is a score, and 0 during a confirmed outage.
- Without a network nothing is stored, except during a confirmed outage. Loss is then 100% and health is 0.
- During a speed test only the Wi-Fi values count. What was not measured is not stored, and the chart shows a gap.

### What counts as an outage

The history and the notifications share one answer to the question whether the [internet is down](#is-the-internet-down).

- An outage starts at the first failure after the last success, although Beacon confirms it later. The failure can be a ping, a website check, the HTTPS fallback or the loss of the link. A failed ping or website check counts from the moment it began. If names are not found, pings still answer. Then the first failed website check counts.
- It ends at the first success after the last failure.
- A lost link is an outage after ten seconds. If the Mac comes back to the same network sooner, the short outage is recorded at that moment.
- If the Mac sleeps during a confirmed outage, the outage stays open until the internet works again. A failure that was not confirmed before sleep is dropped.

Short outages count too, whether or not there was a notification. These are not outages:

- Wi-Fi that was switched off, and sleep
- a move to another network, if the link is back within ten seconds. After a longer pause the history shows an outage and a change of network.
- a failure that was there from the start or the last wake on, before any website has loaded. The Mac may only need a moment to get online. If the failure lasts until its [notification](#outage-and-recovery) is due, it counts after all, from its beginning.

### The history in the window

| Range | Points at most | One point covers | New picture every |
| --- | --- | --- | --- |
| Last hour | 240 | 15 seconds | 30 seconds |
| Last day | 400 | 5 minutes | 2 minutes |
| Last week | 500 | 30 minutes | 10 minutes |

A range with very many gaps and outages gets longer points, because [merging](ARCHITECTURE.md#merging) never hides those. While the window is minimized, covered or on another desktop, it reads nothing. When it can be seen again and its picture is too old, it reads at once. It tries a failed read again after 30 seconds.

- Measured time has a value for latency, loss or health. Wi-Fi values alone do not tell whether the internet worked.
- Offline time is the measured time from the start to the end of an outage. Only outage events can make time offline. A poor connection is not an outage, even if its health is 0.
- Online time is the rest of the measured time.
- Up to a minute without readings at either end of the range is no gap, because the newest readings are not stored yet.
- The median latency weighs each point by its length. The weakest signal is the lowest single reading, not the lowest average.

An outage can begin before the range. If the range begins with bad readings, the window looks up to 30 days back for the start. It does the same if the first outage event in the range is an end. Only the part inside the range counts.

The end of an outage is missing while it goes on. It stays missing if Beacon was closed or the Mac was switched off before the end. The readings then decide:

- A reading shows the outage if no ping was answered or if health is 0. In the first minute, health below 50 is enough, because the score needs a moment to fall.
- Good readings in the first minute do not end the outage, because it takes some seconds to confirm one.
- Any other reading ends it. The outage then lasted until the last bad reading, and its row says **End not recorded**.
- If the newest reading shows the outage and is at most a minute old, the row says **Still going**.

If Beacon starts again during an outage, it records a new start. If less than a minute in between was not measured, both are one outage. Otherwise nobody knows what happened in the pause, and the window shows two.

A line breaks when a value is empty, or when more than half of a usual point is missing between two points. The pointer picks the nearest point within 0.8% of the range. In a gap it shows **Not measured**.

## Notifications

### Is the internet down

The [place of a problem](#where-a-problem-is) alone cannot tell an outage, because a slow connection has a place too. The health report can. The outages in the [history](#what-counts-as-an-outage) use the same table.

| What Beacon knows | Internet |
| --- | --- |
| The health report says that the internet is reachable, however slow | Works |
| The health report has confirmed an [outage](#when-no-website-loads) | Down |
| The last round of website checks failed and is not confirmed yet | Not known |
| There is no network, and there was one since the start or the last wake | Down |
| There is no network, and there was none before | Not known |
| There is a login page and no health report | Down |
| There is a login page, but websites load | Works. Some networks only block the check for the login page. |
| There is no report, for example just after a change of network | Not known |

Time in which nothing is known counts neither towards an outage nor towards a recovery.

### Outage and recovery

Beacon first has to confirm an outage, which takes [at most about 40 seconds](#how-soon-an-outage-shows). The outage must then last another 15 seconds. A login page must last 2 minutes, because macOS opens its own window for it. The text of the notification is the [first row of the menu](USER-GUIDE.md#where-a-problem-is) at that moment.

An outage is over when the internet has worked for 20 seconds. This is longer than one round of website checks. In a shorter time, answered pings could look like a recovery while no website opens.

The length of an outage runs from its first failed check to its last sign, as in the history. If Beacon did not see all of it, for example because the Mac slept, the text says “at least” and the length is rounded down. Only an outage that was announced gets a **Back online**.

### Repeated drops

A drop is a network link that was lost and came back, or an outage that ended. The few seconds that Wi-Fi needs after a wake are no drop. Drops count for 2 hours. They make the next outage wait longer:

| Drops in the last 2 hours | An outage must last |
| --- | --- |
| 0 | 15 seconds, or 2 minutes for a login page |
| 1 | 3 minutes |
| 2 | 6 minutes |
| 3 | 12 minutes |
| 4 or more | 24 minutes |

Without this rule a bad connection reaches the hourly limit all day, which makes 96 notifications. With it, simulated days with outages of 1 to 10 minutes, at most half an hour apart, gave 3 to 7.

The fourth drop gives one **Connection keeps dropping**. If Wi-Fi is in use and Weak at that moment, it names the signal as the likely cause. It does not come during an announced outage, because then the user waits for the end. If the fourth drop is the end of such an outage, only **Back online** comes, and this one waits for the next drop. Another one needs 2 hours without a drop, and 8 hours since the last one.

A move to another network, to a cable or to a VPN is not a drop. Without Location access Beacon knows another Wi-Fi only by its router. What has not worked since the start or the last wake cannot drop.

### Weak Wi-Fi

Time with a Weak signal counts up, and time with a better signal counts down. The notification comes at 5 minutes, so a signal that moves around the limit stays quiet.

- The time counts only while Wi-Fi carries the traffic, also below a VPN. An outage, sleep or a cable starts the count again.
- The next one needs 5 minutes more of Good or Excellent than of Weak signal, and 8 hours since the last one. Fair is not enough.
- An outage that is blamed on Wi-Fi, or a **Connection keeps dropping** that names the signal, already told the user. It counts as this notification.
- The text says whether the signal is weak or the noise is too strong.

### When Beacon waits

- After start, wake and a change of network, Beacon sends no outage and no weak signal for 30 seconds. Failures from the old network do not count for the new one. Once an outage is a minute old, further changes add no more waiting. Otherwise a connection that keeps changing and never works would stay quiet.
- Right after a wake macOS still names the old network. Beacon trusts that only after it has measured something over it, or when macOS reports a new link.
- A sleeping Mac wakes for short background work without saying so. Beacon sends nothing until macOS reports the wake, or until 10 minutes have passed without a gap. After a wake it starts again from what it sees then. It keeps an announced outage, a weak spot that it already told and the drops of the last 2 hours.
- Beacon forgets a loss of the network when Wi-Fi is off, even if it went off a moment before or after the link. A Mac that used a cable for at least 30 seconds is different, because there the cable got lost.
- If two updates are more than 30 seconds apart, nobody watched the time in between. It counts as 30 seconds, and Beacon waits as after a change of network. A clock that was set back counts as no time.
- After four notifications within an hour, only a **Back online** is sent. A problem that is still there when the limit ends is sent then.
- The place of a problem, the outages and the notifications stand still during a speed test. They go on with the first website check after it.

### Known limits

- An outage that outlasts the wait is announced each time. 20 minutes down and 20 minutes up, all day, give three notifications an hour.
- After a restart Beacon does not know that it announced an outage. If the outage still lasts, Beacon announces it again. If the internet is back by then, there is no **Back online**.

## Reliability

Beacon should run for weeks without a restart:

- Every helper process is cleaned up as soon as it finishes. Nothing piles up from probe to probe.
- Each [file](LOGS.md) has a size limit and drops its oldest entries.
- The history is written in one small append a minute. If the disk refuses it, Beacon keeps up to one day in memory and tries again every minute. A crash loses at most the last minute of history points. After a power cut, macOS can also lose what it had not yet put on the disk.
- macOS can slow down an app whose menu bar item is hidden, for example behind an app in full screen. Beacon keeps itself out of this [App Nap](ARCHITECTURE.md#app-nap). The Mac can still sleep.
- A heartbeat in the [diagnostic log](LOGS.md#diagnostic-log) records open files, threads, memory and processor time every 5 minutes. Slow problems then show up as trends.
- As a last resort, a watchdog checks the limits below about once a minute. From 30 minutes after launch it can restart the app. The log says why, and the window stays closed. This works only for the built `Beacon.app`.

| The watchdog restarts Beacon when | Limit |
| --- | --- |
| Open files exceed | 1,000, or half the limit of the process if that is lower |
| Threads exceed | 300 |
| Memory footprint exceeds | 1.5 GB |
| The main thread does not answer for | 2 minutes. The restart then follows within 3 more, because the watchdog looks only once a minute. |
