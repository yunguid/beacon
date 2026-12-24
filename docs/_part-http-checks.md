# Website and login page checks without curl

Each section names the document it belongs in. The last section lists the small edits that other files need.

## How Beacon works, "Connection health"

Beacon makes the website requests itself, so a check starts no helper process. Each check opens one new connection, because an old one can keep working when new ones cannot be made:

- **Nothing is reused.** There is no open connection, TLS session, early data, cookie or cached page from an earlier check. An expired answer from the DNS cache is not accepted.
- **The certificate is checked** against the authorities that macOS trusts and against the name of the site. A login page that answers in place of the site fails here.
- **The whole reply must arrive**, with at most 64 KB of content. Redirects are not followed.
- **One deadline covers everything**, from the name lookup to the last byte.
- **No proxy is used.** Network.framework follows the proxies in System Settings and can only be asked to avoid them. So while a proxy is set there, Beacon runs `curl` for these checks, because `curl` ignores that setting. Beacon also does this when macOS reports that a connection went through a proxy anyway, which can happen with iCloud Private Relay.

The login page check works in the same way. It uses plain HTTP, either address family and a deadline of 4 seconds.

## Architecture

- `HTTPFetch` makes one request on one new connection and waits for the reply. The request text, the reply parser, the deadline and the meaning of every error are in `httpmessage.swift`, which needs only Foundation. `httpfetch.swift` holds what needs Network.framework, and it decides nothing.
- A fetch ends as `proxied`, with nothing sent, when a proxy is set or was used. `Latency.fetchDirectly` then makes the same request with `curl`.

URLSession is not used here. It cannot force IPv4 or IPv6, and it may reuse a connection.

No entitlement and no `Info.plist` key is needed. App Transport Security does not cover Network.framework, so plain HTTP to `captive.apple.com` is allowed.

### How each curl option is kept

| curl option | Now |
| --- | --- |
| `-q` | There is no configuration file to read. |
| `--ipv4`, `--ipv6` | The IP version option of the connection. If it cannot be set, the check is unmeasured. |
| `--noproxy '*'` | No connection is made while System Settings has a proxy. Otherwise a direct connection is preferred, and nothing is sent until macOS confirms that no proxy was used. In both cases `curl` makes the request in the time that is left. |
| `--proto '=https'` | The address decides. No redirect can change it. |
| `--max-time 8` (4 for the login page) | One deadline for the whole check, including the name lookup. |
| 2 more seconds before Beacon stopped `curl` | The same 2 seconds for the fetch to report its end. After that the check is unmeasured. |
| `--max-redirs 0` | A redirect is a reply like any other, and it is not the expected page. |
| `--max-filesize 65536` | `HTTPFetchConfig.maxBodyBytes`. It also stops a page that never ends. Headers have a limit of the same size. |
| `-H 'Cache-Control: no-cache'`, `-H 'Accept-Encoding: identity'` | The same lines. The random number in the address is kept too. |
| `-A 'CaptiveNetworkSupport/1.0 wispr'` | The same line, for the login page check only. |
| curl's own `User-Agent` and `Accept: */*` for websites | `User-Agent: Mozilla/5.0 (compatible; Beacon)` and the same `Accept`. The name has no version, system or person in it. |
| HTTP/2 where a site offers it | HTTP/1.1 only, with `Connection: close`. |
| Certificate checks, on by default | On by default, and no code changes them. |
| A new process each time | No TLS resumption, no TLS tickets, no TCP Fast Open and no expired DNS answers. |

### What each result means

Network.framework does not give up when it cannot connect. It reports that it is waiting, with an error, and tries again when the network changes. A check says what is true now, so waiting ends it at once and counts like a failure.

| What happened | In the log | Outcome | curl exit |
| --- | --- | --- | --- |
| The expected page arrived whole | `ok` | ok | 0 |
| Another status or another page | `HTTP 302 unexpected body` | failed | 0 |
| Refused, unreachable or reset | `Connection refused`, `No route to host`, `Connection reset by peer` | failed | 7, 56 |
| No network | `Network is down` | failed | 6, 7 |
| No route to the IPv6 internet | `no IPv6 route` | failed | 7 |
| Nothing before the deadline, at any step | `timed out` | failed | 28 |
| Wrong certificate, or another TLS error | `TLS -9807` | failed | 35, 60 |
| Not a correct HTTP reply | `not HTTP`, `bad header`, `bad chunk` and similar | failed | 1, 8, 56 |
| The connection ended too early | `no reply`, `reply cut short` | failed | 52, 18 |
| More than 64 KB | `reply too large` | failed. For the login page check, a 200 this large is a login page. | 63 |
| The name does not resolve | `unresolved DNS -65554` | failed, and marked as unresolved | 6 |
| No file descriptors, no memory or not allowed | `Too many open files`, `cannot open a socket` and similar | unmeasured | 23, 27 and similar |
| The fetch did not end 2 seconds after its deadline | `this Mac stalled` | unmeasured | stopped by Beacon |
| The IP version could not be forced | `cannot force IP version` | unmeasured | none |
| macOS did not say how it connected | `no connection report` | unmeasured | none |

Before a failure counts, Beacon opens and closes a socket. If that fails, the check is unmeasured, because running out of descriptors can look like many other errors.

The login page check does not ask how a reply ended. Half a login page is still a login page.

### What still starts curl

- Every check on a Mac with a proxy in System Settings. A proxy that is down could otherwise look like a network that is down. This may be more careful than necessary. To find out, build once with `HTTPFetch.proxyIsConfigured` always false and repeat the proxy step of "Checks by hand on a Mac". If all checks stay `ok`, the rule can go, and the report of each connection is enough.
- One check whose connection went through a proxy anyway. Nothing was sent on that connection.
- The latency fallback over IPv6, which is rare. It connects to an address and not to a name, and it is not confirmed that Network.framework checks a certificate for a bare IPv6 address.

## Development, "Testing"

`SystemConnectionTests` run only on a Mac. They use the real connection against small servers on the same Mac, with no internet: both address families, silence, a closed connection, an endless page, an unknown name, a certificate that nobody trusts, and the proxy settings.

### Checks by hand on a Mac

No part of this has run on a Mac yet. Do these in order. The service name `Wi-Fi` may differ, and each setting must be put back afterwards.

1. **Any Mac.** `make test`, then `make check`. The `probe:` line must show `www.fastly.com=ok`, `www.google.com=ok` and `portal=internet`. This is also the first use of the new `User-Agent` with the real sites.
2. **Ordinary network.** Start Beacon. `Beacon.log` must show `ok` for `website www.google.com ipv4` and `website www.fastly.com ipv4`. `while sleep 0.2; do pgrep -lx curl; done` must print nothing. Leave it on overnight. The open files and threads in the heartbeat lines must stay level.
3. **Login page.** Join a hotel or cafe network and do not sign in. The log must show `portal portal`, and no website line may be `ok`. After signing in, both must recover. To try it at home, put `127.0.0.1 captive.apple.com` and `::1 captive.apple.com` into `/etc/hosts`, then serve any page named `hotspot-detect.html` with `sudo python3 -m http.server 80 --bind 127.0.0.1`.
4. **Broken resolver.** `networksetup -setdnsservers Wi-Fi 192.0.2.1` names a server that never answers. The websites must fail within 8 seconds with `unresolved DNS` or `timed out`. With `unresolved DNS` on both sites and pings that still answer, the menu names DNS as the fault. `networksetup -setdnsservers Wi-Fi Empty` removes the setting.
5. **No IPv6.** `networksetup -setv6off Wi-Fi`. The IPv6 lines must read `FAIL(no IPv6 route,0.00s)`, the IPv4 lines must stay `ok`, and there must be no warning. `networksetup -setv6automatic Wi-Fi` puts it back.
6. **Proxy in System Settings.** Name one that does not work: `networksetup -setwebproxy Wi-Fi 127.0.0.1 9` and `networksetup -setsecurewebproxy Wi-Fi 127.0.0.1 9`. All checks must stay `ok`, and the `pgrep` loop must now show `curl`. Switch both off with `-setwebproxystate Wi-Fi off` and `-setsecurewebproxystate Wi-Fi off`. The checks must stay `ok`, and `curl` must be gone. Repeat with a proxy script: `networksetup -setautoproxyurl Wi-Fi http://127.0.0.1:9/proxy.pac`, then `-setautoproxystate Wi-Fi off`.
7. **iCloud Private Relay**, if there is a subscription. All checks must stay `ok`. If `curl` appears every 15 seconds, macOS sends the login page check through the relay. The result is still right, but each of those checks costs a process.

## Notes for integration and release

- Firewall apps ask once more, because the connections now come from Beacon and not from `curl`.
- `--sample` no longer uses proxies from environment variables such as `https_proxy`. The live website checks never did.
- The login page check used to obey those variables and `~/.curlrc`. It no longer does, also when `curl` makes the request.
- One old weakness is unchanged. Only the first 2,048 bytes of a login page are read, as UTF-8. If the page uses another encoding, or the cut splits a character, the text reads as empty and the check says `unknown` instead of `portal`.

## Edits for other files

- `AGENTS.md`, the point about fresh connections: replace the last sentence with "`httpmessage.swift` keeps these rules for the website and login page checks. `curl` does it for a Mac with a proxy, because Network.framework may use that proxy."
- `docs/HOW-IT-WORKS.md`, "Connection health": replace "bypass proxy environment settings" with "never use a proxy". In "Top apps": replace "such as `curl` for its website checks" with "such as `curl` for some of its checks".
- `docs/DEVELOPMENT.md`, configuration table: add `HTTPFetchConfig` (in `Monitoring/httpmessage.swift`), "Size limits for replies and the `User-Agent` of the website checks."
- Comments that name `curl` for every website check: `Support/constants.swift` line 48, `Support/process.swift` line 118 and `Monitoring/appbandwidth.swift` line 314. The code there is still needed.
