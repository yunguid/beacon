// WAN round-trip time that stays honest on captive portals, SYN proxies, and TLS MITM.
//
// One cycle runs every probe in parallel, then `decide` picks what to publish:
//   1. Some ICMP echo came from beyond the local path → publish the fastest one.
//   2. Apple's captive check shows a login page → skip the HTTPS latency fallback.
//   3. Otherwise a Cloudflare trace over HTTPS answered → publish its time-to-first-byte.
//   4. Otherwise → publish nothing.
//
// A probe this Mac could not run (helper failed to launch, DNS could not resolve a ping target)
// is `unmeasured`, never lost: connection health must not blame the network for a local fault.
//
// Networks that shaped these rules:
// - Inflight/hotel Wi‑Fi SYN-ACKs 1.1.1.1:443 locally (11–80ms) while ICMP is 700–1700ms,
//   so a bare TCP or TLS connect time is never published.
// - Popular DNS IPs are answered 1–3 hops out by the portal; google.com still echoes for real.
// - Gateway ICMP is often blocked, so "as fast as the gateway" cannot be the only on-path test.
// - A hotel login wall answered one ICMP echo (25ms) and one TLS connect (~1363ms); their
//   median, 694ms, sat in the menu bar although no probe measured it.

import Foundation

// MARK: - Results

enum LatencySource: String {
    case icmp
    case http
}

enum InternetStatus: String {
    case reachable
    case unreachable
    /// No website check could run this cycle.
    case unknown
}

struct WanProbe {
    var ms: Double?
    var source: LatencySource?
    /// ICMP echoes discarded as answered by the local path.
    var rejected: Int
    /// Probes that got no usable answer, plus one when nothing could be published; at most `total`.
    var failed: Int
    /// ICMP targets measured this cycle; denominator for the logged loss rate.
    var total: Int
    /// One verdict per echo, in the order the echoes were passed to `decide`.
    var verdicts: [Latency.EchoVerdict] = []
    var gatewayMs: Double?
    /// A login wall answered the captive check. This does not invalidate a WAN ping.
    var captive: Bool
    /// Ordinary HTTPS sites, checked independently of ping and captive-portal allowlists.
    /// Sites whose check could not run are absent.
    var internetChecks: [String: Bool]
    /// Per-probe detail for the diagnostic log.
    var details: [String] = []
    var gatewayOutcome: Latency.PingOutcome = .unmeasured("no router")
    var gatewayMethod: LocalProbeMethod = .icmp

    var internetReachable: Bool { internetChecks.values.contains(true) }

    var internet: InternetStatus {
        if internetReachable { return .reachable }
        return internetChecks.isEmpty ? .unknown : .unreachable
    }

    /// False when nothing at all could be measured; such a cycle says nothing about the network.
    var measured: Bool {
        ms != nil || !internetChecks.isEmpty || verdicts.contains { $0 != .unmeasured }
    }

    /// Anything beyond the local path answered.
    var anySuccess: Bool {
        ms != nil || internetReachable || verdicts.contains { if case .wan = $0 { return true } else { return false } }
    }

    /// Failed website checks are confirmed by this cycle alone when nothing else got through either,
    /// or a login wall explains them.
    var corroboratesOutage: Bool { ms == nil || captive }

    var logLine: String {
        var parts = details
        parts.append("gateway_method=\(gatewayMethod.rawValue)")
        parts.append("gw=" + (gatewayMs.map { String(format: "%.1fms", $0) } ?? "-"))
        switch gatewayOutcome {
        case .reply: break
        case .lost: parts.append("gateway=lost")
        case .unmeasured(let why): parts.append("gateway=unmeasured(\(why))")
        }
        parts.append("captive=\(captive)")
        parts.append("published=" + (ms.map { String(format: "%.1fms/%@", $0, source?.rawValue ?? "?") } ?? "none"))
        parts.append("internet=\(internet.rawValue)")
        return parts.joined(separator: " ")
    }
}

enum Latency {

    // MARK: - Tuning

    /// One address per operator (Cloudflare, OpenDNS, Google, Quad9), so one operator's trouble
    /// is one lost target, plus a name that only answers when DNS works.
    static let icmpTargets = [Host.cloudflareDNS, Host.openDNS, Host.googleDNS, Host.quad9, Host.google]
    static let icmp6Targets = ["2606:4700:4700::1111", "2620:119:35::35",
                               "2001:4860:4860::8888", "2620:fe::fe"]
    /// Cloudflare addresses that serve the trace page over IPv6.
    static let trace6Hosts = ["2606:4700:4700::1111", "2606:4700:4700::1001"]
    static func icmpTargets(for family: IPVersion) -> [String] {
        family == .ipv4 ? icmpTargets : icmp6Targets
    }
    /// Satellite RTT is often 600–2000ms; a 1s cap dropped real replies.
    static let icmpTimeoutMs = Configuration.monitoring.icmpTimeoutMs
    static let gatewayTimeoutMs = Configuration.monitoring.localTimeoutMs
    static let captiveWait = Configuration.monitoring.captiveTimeout
    static let httpWait = Configuration.monitoring.httpTimeout
    static let internetWait = Configuration.monitoring.websiteTimeout
    /// Upper bound for the parallel phase: the slowest ping plus process-kill slack.
    static let cycleWait = Configuration.monitoring.cycleTimeout

    /// Echoes from this few hops out are the portal or onboard router, not the target.
    static let maxLocalHops = Configuration.monitoring.maxLocalHops

    // MARK: - Measurement cycle

    /// While everything answers, the website and captive checks (three new connections, two of them
    /// with TLS) run every this many cycles. Any sign of trouble makes them run every cycle.
    static let websiteCheckEvery = Configuration.monitoring.websiteCheckEvery

    /// Pure: whether the next cycle should fetch the websites and the captive check.
    static func websiteCheckDue(cyclesSinceCheck: Int, lastWebsites: InternetStatus, previous: WanProbe?,
                                networkChanged: Bool) -> Bool {
        guard let p = previous, !networkChanged, lastWebsites == .reachable else { return true }
        if cyclesSinceCheck + 1 >= websiteCheckEvery { return true }
        let trouble = p.ms == nil || p.captive
            || p.verdicts.contains { $0 == .noReply || $0 == .unmeasured }
        return trouble
    }

    /// Pass `gateway: nil` to skip the gateway ping (e.g. in `--sample`, which avoids Local Network TCC).
    /// With `checkWebsites: false` the cycle reports `internet == .unknown` and an unknown portal.
    static func measure(gateway: String?, checkWebsites: Bool = true,
                        localProbe: (() -> LocalProbeResult)? = nil) -> WanProbe {
        let found = runParallelProbes(gateway: gateway, checkWebsites: checkWebsites, localProbe: localProbe)
        var probe = decide(echoes: found.echoes, unmeasured: found.unmeasured, gatewayMs: found.gatewayMethod == .icmp ? found.gatewayMs : nil,
                           portal: found.portal, internetChecks: found.internetChecks,
                           httpFallback: httpProbe)
        probe.details = found.details
        probe.gatewayOutcome = found.gatewayOutcome
        probe.gatewayMethod = found.gatewayMethod
        probe.gatewayMs = found.gatewayMs
        return probe
    }

    /// Pure decision step. `httpFallback` runs only when no ICMP echo can be published.
    /// `unmeasured` holds indexes of `echoes` whose ping could not run; they are neither lost nor answered.
    static func decide(echoes: [EchoReply?], unmeasured: Set<Int> = [], gatewayMs: Double?, portal: Captive,
                       internetChecks: [String: Bool],
                       httpFallback: () -> Double?) -> WanProbe {
        var wan: [Double] = [], rejected = 0, failed = 0
        let verdicts = echoes.enumerated().map { i, echo in
            unmeasured.contains(i) ? .unmeasured : judge(echo, gatewayMs: gatewayMs)
        }
        for verdict in verdicts {
            switch verdict {
            case .wan(let ms): wan.append(ms)
            case .onPath: rejected += 1
            case .noReply: failed += 1
            case .unmeasured: break
            }
        }
        let total = max(verdicts.filter { $0 != .unmeasured }.count, 1)
        var probe = WanProbe(ms: nil, source: nil, rejected: rejected, failed: failed,
                             total: total, verdicts: verdicts, gatewayMs: gatewayMs,
                             captive: portal == .portal, internetChecks: internetChecks)

        // Fastest echo: slower ones are wakeup spikes or worse paths, not the link.
        if let best = wan.min() {
            probe.ms = best; probe.source = .icmp
        } else if portal != .portal, let ms = httpFallback() {
            probe.ms = ms; probe.source = .http
        } else {
            probe.failed = min(probe.failed + 1, max(total - rejected, 0))
        }
        return probe
    }

    private struct ParallelResult {
        var echoes: [EchoReply?]
        var unmeasured: Set<Int>
        var gatewayMs: Double?
        var gatewayOutcome: PingOutcome
        var gatewayMethod: LocalProbeMethod
        var portal: Captive
        var internetChecks: [String: Bool]
        var details: [String]
    }

    private static func runParallelProbes(gateway: String?, checkWebsites: Bool,
                                          localProbe: (() -> LocalProbeResult)?) -> ParallelResult {
        let group = DispatchGroup()
        // Indexed by target so connection health can track each host's loss separately. A probe
        // still running at `cycleWait` stays .unmeasured: it was cut off, not answered or lost.
        let echoes = Locked<[PingOutcome]>(Array(repeating: .unmeasured("cut off"), count: icmpTargets.count))
        let gatewayResult = Locked(LocalProbeResult(method: .icmp, outcome: .unmeasured(gateway == nil ? "no router" : "cut off")))
        let portal = Locked(Captive.unknown)
        let checks = Locked<[InternetSite: InternetCheck]>([:])

        func run(_ work: @escaping () -> Void) {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async { autoreleasepool { work() }; group.leave() }
        }
        if let gateway {
            run { gatewayResult.set(localProbe?() ?? LocalProbeResult(method: .icmp, outcome: ping(gateway, timeoutMs: gatewayTimeoutMs))) }
        }
        for (i, host) in icmpTargets.enumerated() {
            run { let r = ping(host, timeoutMs: icmpTimeoutMs); echoes.mutate { $0[i] = r } }
        }
        if checkWebsites {
            run { portal.set(detectPortal()) }
            for site in InternetSite.allCases {
                run { let r = checkInternet(site); checks.mutate { $0[site] = r } }
            }
        }

        _ = group.wait(timeout: .now() + cycleWait)
        let pings = echoes.value, sites = checks.value
        let local = gatewayResult.value
        let gateway = local.outcome
        var gatewayMs: Double?
        if case .reply(let r) = gateway { gatewayMs = r.ms }
        var result = ParallelResult(echoes: [], unmeasured: [], gatewayMs: gatewayMs, gatewayOutcome: gateway, gatewayMethod: local.method,
                                    portal: portal.value, internetChecks: [:], details: [])
        for (i, outcome) in pings.enumerated() {
            switch outcome {
            case .reply(let r):
                result.echoes.append(r)
                result.details.append(String(format: "%@=%.1fms/h%@", icmpTargets[i], r.ms, r.hops.map(String.init) ?? "?"))
            case .lost:
                result.echoes.append(nil)
                result.details.append("\(icmpTargets[i])=lost")
            case .unmeasured(let why):
                result.echoes.append(nil); result.unmeasured.insert(i)
                result.details.append("\(icmpTargets[i])=unmeasured(\(why))")
            }
        }
        for site in InternetSite.allCases where checkWebsites {
            let check = sites[site] ?? InternetCheck(outcome: .unmeasured("cut off"), seconds: cycleWait)
            switch check.outcome {
            case .ok: result.internetChecks[site.rawValue] = true
            case .failed: result.internetChecks[site.rawValue] = false
            case .unmeasured: break
            }
            result.details.append("\(site.rawValue)=\(check.summary)")
        }
        result.details.append(checkWebsites ? "portal=\(portal.value)" : "web=skipped")
        return result
    }

    // MARK: - Ordinary internet access

    enum InternetSite: String, CaseIterable {
        case fastly = "www.fastly.com"
        case google = "www.google.com"

        var url: String {
            switch self {
            // A different operator from Google, and from Cloudflare, which the ping targets and
            // the HTTPS fallback already depend on. robots.txt is small and meant for automated
            // clients; like Google's page it lives on the site's ordinary host.
            case .fastly: return "https://www.fastly.com/robots.txt"
            // An ordinary page on the ordinary host, like robots.txt before it but 286 bytes
            // rather than 12.5 KB. Dedicated connectivity-check hosts are not used here: a
            // network can allowlist those while blocking everything else.
            case .google: return "https://www.google.com/humans.txt"
            }
        }

        /// Require a real response body, not just DNS, a TCP/TLS handshake, or a login redirect.
        func accepts(status: Int, body: String) -> Bool {
            guard status == 200 else { return false }
            switch self {
            case .fastly:
                // The rules change with the site; a robots file has these fields and no markup.
                return body.range(of: "User-agent:", options: .caseInsensitive) != nil
                    && body.range(of: "Disallow:", options: .caseInsensitive) != nil && !body.contains("<")
            case .google:
                return body.hasPrefix("Google is built by")
            }
        }
    }

    struct InternetCheck {
        enum Outcome {
            case ok
            case failed(String)
            /// The check could not run here, which says nothing about the network.
            case unmeasured(String)
        }
        var outcome: Outcome
        var seconds: TimeInterval
        /// The failure was the site's name not resolving, which points at DNS, not the path.
        var unresolved = false

        var summary: String {
            let t = String(format: "%.2fs", seconds)
            switch outcome {
            case .ok: return "ok(\(t))"
            case .failed(let why): return "FAIL(\(why),\(t))"
            case .unmeasured(let why): return "unmeasured(\(why))"
            }
        }
    }

    static func checkInternet(_ site: InternetSite) -> InternetCheck {
        checkInternet(site, family: nil)
    }

    static func checkInternet(_ site: InternetSite, family: IPVersion?,
                              hasIPv6Route: () -> Bool = Latency.hasIPv6Route) -> InternetCheck {
        // Without an IPv6 route the fetch can only fail to connect, so say that without starting
        // it. The family is still recorded as failed, as it is when the fetch fails.
        if family == .ipv6, !hasIPv6Route() {
            return InternetCheck(outcome: .failed(noIPv6RouteReason), seconds: 0)
        }
        guard let request = websiteRequest(site) else { return InternetCheck(outcome: .unmeasured("bad address"), seconds: 0) }
        let t0 = BandwidthClock.now()
        let reply = fetchDirectly(request, family: family, timeout: internetWait)
        return judge(reply, from: site, seconds: max(0, BandwidthClock.now() - t0))
    }

    /// No cookies and no local cache. The nonce and the no-cache header also avoid cached copies
    /// on the way.
    static func websiteRequest(_ site: InternetSite) -> HTTPRequest? {
        HTTPRequest(site.url + "?beacon=" + UUID().uuidString, headers: [
            "User-Agent: " + Configuration.httpFetch.userAgent, "Accept: */*",
            HTTPHeader.cacheControlArgument, HTTPHeader.acceptEncodingArgument
        ])
    }

    /// What one reply says about access to a site.
    static func judge(_ reply: HTTPReply, from site: InternetSite, seconds: TimeInterval) -> InternetCheck {
        func check(_ outcome: InternetCheck.Outcome) -> InternetCheck { InternetCheck(outcome: outcome, seconds: seconds) }
        switch reply.ending {
        case .complete:
            let status = reply.status ?? 0
            return check(site.accepts(status: status, body: reply.text()) ? .ok : .failed("HTTP \(status) unexpected body"))
        case .tooLarge: return check(.failed("reply too large"))
        case .failed(let why): return check(.failed(why))
        case .unresolved(let why): return InternetCheck(outcome: .failed(why), seconds: seconds, unresolved: true)
        case .unmeasured(let why): return check(.unmeasured(why))
        case .proxied: return check(.unmeasured("went through a proxy"))
        }
    }

    /// A reply that did not come through a proxy, within one deadline. Network.framework can only
    /// be asked to prefer a direct connection. So when this Mac has a proxy, or the system used one
    /// anyway, curl makes the request in the time that is left. It does not read the proxies in
    /// System Settings.
    static func fetchDirectly(_ request: HTTPRequest, family: IPVersion?, timeout: TimeInterval,
                              fetch: (HTTPRequest, IPVersion?, TimeInterval) -> HTTPReply = { HTTPFetch().run($0, family: $1, timeout: $2) },
                              curl: (HTTPRequest, IPVersion?, TimeInterval) -> HTTPReply = Latency.curlFetch) -> HTTPReply {
        let start = BandwidthClock.now()
        let reply = fetch(request, family, timeout)
        guard reply.ending == .proxied else { return reply }
        return curl(request, family, max(1, timeout - (BandwidthClock.now() - start)))
    }

    static let noIPv6RouteReason = "no IPv6 route"
    /// A public address that is only looked up in the routing table, never sent to.
    private static let routeProbe6 = "2001:4860:4860::8888"

    /// Whether the routing table has a way to the public IPv6 internet. Connecting a UDP socket
    /// sends nothing; it asks the kernel for the route a real connection would use. Only a plain
    /// "no route" answer counts as none, so any other error still lets the real check run.
    static func hasIPv6Route() -> Bool {
        let fd = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return true }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = in_port_t(443).bigEndian
        guard inet_pton(AF_INET6, routeProbe6, &address.sin6_addr) == 1 else { return true }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        let failure = result == 0 ? 0 : errno
        return failure != ENETUNREACH && failure != EHOSTUNREACH
    }

    // MARK: - curl

    /// Starts a process, so it is only for what the in-process fetch cannot do.
    static func curlFetch(_ request: HTTPRequest, family: IPVersion?, timeout: TimeInterval) -> HTTPReply {
        curlReply(from: runProcess("/usr/bin/curl",
            curlArguments(request.url, headers: request.headers, family: family, timeout: timeout, report: "%{http_code}"),
            timeout: timeout + Configuration.reliability.probeCompletionAllowance))
    }

    /// -q disables user curlrc overrides, and --noproxy also skips proxies from the environment.
    /// TLS verification stays on. No redirects, cookies or local cache.
    static func curlArguments(_ url: String, headers: [String], family: IPVersion?, timeout: TimeInterval,
                              report: String) -> [String] {
        var arguments = ["-q"]
        if let family { arguments.append(family.curlFlag) }
        arguments += ["--noproxy", "*", "-sS", "--proto", url.hasPrefix(URLPart.httpsScheme) ? "=https" : "=http"]
        arguments += ["--max-time", String(Int(timeout.rounded(.up))), "--max-redirs", "0"]
        arguments += ["--max-filesize", String(Configuration.httpFetch.maxBodyBytes)]
        for header in headers { arguments += ["-H", header] }
        return arguments + ["-w", curlTrailer(report), url]
    }

    static func curlReply(from r: ProcResult) -> HTTPReply {
        let (body, trailer) = splitCurlOutput(r.stdoutData)
        let ending: HTTPReply.Ending
        switch r.outcome {
        case .launchFailed(let why): ending = .unmeasured(why)
        // curl enforces --max-time itself, so being killed means this Mac stalled, not the network.
        case .timedOut: ending = .unmeasured("curl hung")
        case .signaled(let sig): ending = .unmeasured("curl killed by signal \(sig)")
        case .outputIncomplete: ending = .unmeasured("curl output incomplete")
        case .exited(0): ending = .complete
        case .exited(let code) where isLocalCurlFailure(code: code, stderr: r.stderr):
            ending = .unmeasured("curl \(code) local: \(r.stderr.prefix(120))")
        // curl(1): 6 = could not resolve host, 28 = out of time, 63 = more than --max-filesize.
        case .exited(6): ending = .unresolved("curl 6 unresolved")
        // While it connects or reads, it says "Connection timed out" or "Operation timed out".
        case .exited(28) where r.stderr.contains("Resolving timed out"): ending = .unresolved("curl 28 unresolved")
        case .exited(63): ending = .tooLarge
        case .exited(let code): ending = .failed("curl \(code)")
        }
        return HTTPReply(ending: ending, status: Int(trailer.trimmingCharacters(in: .whitespacesAndNewlines)), body: body)
    }

    /// curl failures caused by this Mac rather than the network: it could not start up, write the
    /// body, allocate memory, or read its CA store. Exit 56 also covers network receive errors,
    /// so the message decides. (Crashes arrive as `.signaled`, handled separately.)
    static func isLocalCurlFailure(code: Int32, stderr: String) -> Bool {
        if [2, 23, 26, 27, 77].contains(code) { return true }
        let localMessages = ["Failure writing output", "Failed writing", "Out of memory", "Too many open files",
                             "Failed to open", "Failed to create", "problem with the local"]
        return localMessages.contains { stderr.localizedCaseInsensitiveContains($0) }
    }

    /// Prefix of the temporary body files earlier versions wrote; leftovers are removed at launch.
    static let tempPrefix = "beacon-"

    /// curl writes the body to its output pipe and then this line, so no file is needed.
    static func curlTrailer(_ format: String) -> String { "\n" + format }

    /// Splits curl's output into the response body and the `-w` line added by `curlTrailer`.
    private static func splitCurlOutput(_ output: Data) -> (body: Data, trailer: String) {
        guard let newline = output.lastIndex(of: 0x0a) else {
            return (Data(), String(decoding: output, as: UTF8.self))
        }
        return (output[..<newline], String(decoding: output[output.index(after: newline)...], as: UTF8.self))
    }

    /// As with the body files this replaces, at most `bodyLimit` bytes are examined and a
    /// body that is not valid UTF-8 reads as empty.
    static func splitCurlOutput(_ output: Data, bodyLimit: Int) -> (body: String, trailer: String) {
        let (body, trailer) = splitCurlOutput(output)
        return (String(data: body.prefix(bodyLimit), encoding: .utf8) ?? "", trailer)
    }

    // MARK: - ICMP

    struct EchoReply {
        var ms: Double
        var hops: Int?
    }

    enum EchoVerdict: Equatable {
        case wan(Double)
        case onPath
        case noReply
        /// The ping could not run or its target could not be resolved; excluded from loss.
        case unmeasured
    }

    enum PingOutcome {
        case reply(EchoReply)
        case lost
        case unmeasured(String)
    }

    /// One ICMP echo, sent in-process (see icmp.swift); `/sbin/ping` only if ICMP sockets are unavailable.
    static func ping(_ host: String, timeoutMs: Int) -> PingOutcome {
        if host.contains(":") {
            let outcome = IPv6Pinger.ping(host, timeoutMs: timeoutMs)
            if case .reply(let r) = outcome {
                guard let ms = finiteNonNeg(r.ms) else { return .unmeasured("bad RTT") }
                return .reply(EchoReply(ms: ms, hops: r.hops))
            }
            return outcome
        }
        // A name that does not resolve is a DNS problem, not packet loss.
        guard let address = resolveIPv4(host) else { return .unmeasured("unresolved") }
        switch ICMPPinger.shared.ping(address, timeoutMs: timeoutMs) {
        case .reply(let ms, let ttl):
            guard let ms = finiteNonNeg(ms) else { return .unmeasured("bad RTT") }
            return .reply(EchoReply(ms: ms, hops: inferredHops(ttl: ttl)))
        case .lost: return .lost
        case .unmeasured(let why): return .unmeasured(why)
        case .unavailable: return subprocessPing(host, timeoutMs: timeoutMs)
        }
    }

    /// One `/sbin/ping` process.
    static func subprocessPing(_ host: String, timeoutMs: Int) -> PingOutcome {
        let procTimeout = max(Configuration.monitoring.pingHelperMinTimeout,
                              Double(timeoutMs) / 1000 + Configuration.reliability.probeCompletionAllowance)
        let r = runProcess("/sbin/ping", ["-c", "1", "-W", String(timeoutMs), "-s", "16", host], timeout: procTimeout)
        switch r.outcome {
        case .launchFailed(let why): return .unmeasured(why)
        // ping enforces -W itself, so being killed means this Mac stalled, not the network.
        case .timedOut: return .unmeasured("ping hung")
        case .signaled(let sig): return .unmeasured("ping killed by signal \(sig)")
        case .outputIncomplete: return .unmeasured("ping output incomplete")
        // ping(8): 2 = sent but no reply. Any other failure (68 unknown host, a crash, a socket
        // error) is DNS or this Mac, not packet loss.
        case .exited(2): return .lost
        case .exited(0): break
        case .exited(let code): return .unmeasured("ping \(code)" + (r.stderr.isEmpty ? "" : ": \(r.stderr.prefix(80))"))
        }
        guard let raw = firstCapture(timeRe, in: r.stdout).flatMap(Double.init),
              let ms = finiteNonNeg(raw) else { return .unmeasured("unparsed reply") }
        let hops = firstCapture(ttlRe, in: r.stdout).flatMap(Int.init).map(inferredHops)
        return .reply(EchoReply(ms: ms, hops: hops))
    }

    /// A reply without a TTL cannot be placed on the path, so it counts as lost.
    static func judge(_ reply: EchoReply?, gatewayMs: Double?) -> EchoVerdict {
        guard let reply, let hops = reply.hops else { return .noReply }
        return isOnPathEcho(ms: reply.ms, hops: hops, gatewayMs: gatewayMs) ? .onPath : .wan(reply.ms)
    }

    /// Portal and onboard responders sit a few hops out, or answer about as fast as the gateway.
    static func isOnPathEcho(ms: Double, hops: Int, gatewayMs: Double?) -> Bool {
        if hops <= maxLocalHops { return true }
        if let gw = gatewayMs, ms <= gw + Configuration.monitoring.gatewayEchoToleranceMs, hops <= Configuration.monitoring.gatewayEchoMaxHops { return true }
        return false
    }

    /// Hosts start TTL at 64, 128, or 255; hops = distance down to the observed value.
    static func inferredHops(ttl: Int) -> Int {
        let initial = [64, 128, 255].filter { $0 >= ttl }.min() ?? 255
        return initial - ttl
    }

    private static let timeRe = try? NSRegularExpression(pattern: #"time=([0-9.]+)"#)
    private static let ttlRe = try? NSRegularExpression(pattern: #"ttl=([0-9]+)"#)

    private static func firstCapture(_ re: NSRegularExpression?, in text: String) -> String? {
        guard let re,
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    // MARK: - Captive portal

    enum Captive: Equatable {
        case internet
        case portal
        /// Check timed out or was filtered. Never blanks the reading on its own.
        case unknown
    }

    /// A login wall intercepts this; the open internet returns a tiny Success page.
    private static let captiveURL = "http://captive.apple.com/hotspot-detect.html"

    /// The name of macOS's own login page check, so a login wall answers it as it answers macOS.
    static var captiveRequest: HTTPRequest? {
        HTTPRequest(captiveURL, headers: ["User-Agent: CaptiveNetworkSupport/1.0 wispr", "Accept: */*"])
    }

    /// Redirects are not followed: a 302 to the hotel login page is the wall itself.
    static func detectPortal() -> Captive {
        guard let request = captiveRequest else { return .unknown }
        return judgePortal(fetchDirectly(request, family: nil, timeout: captiveWait))
    }

    /// The ending does not matter here: part of a login page is still a login page.
    static func judgePortal(_ reply: HTTPReply) -> Captive {
        // Apple's page is 69 bytes, so a 200 over the size limit is a login page, whether or not
        // any of it arrived.
        if reply.ending == .tooLarge, reply.status == 200 { return .portal }
        return classifyPortal(status: reply.status ?? 0, body: reply.text(limit: 2048))
    }

    /// 200 + Success page = internet. 200 with any other body, 511, or a redirect = login wall.
    static func classifyPortal(status: Int, body: String) -> Captive {
        if status == 200 && isAppleSuccessPage(body) { return .internet }
        if status == 200 && body.isEmpty { return .unknown }
        if status == 200 || status == 511 || (300..<400).contains(status) { return .portal }
        return .unknown
    }

    static func isAppleSuccessPage(_ body: String) -> Bool {
        body.utf8.count <= 512
            && body.range(of: "<TITLE>Success</TITLE>", options: .caseInsensitive) != nil
            && body.range(of: "<BODY>Success</BODY>", options: .caseInsensitive) != nil
    }

    // MARK: - HTTPS trace fallback

    private static let httpSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = httpWait
        c.timeoutIntervalForResource = httpWait
        c.waitsForConnectivity = false
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        c.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: c)
    }()

    private static let tracePath = "/cdn-cgi/trace"
    private static let traceEndpoints = ["https://\(Host.cloudflareDNS)", "https://cloudflare.com"]

    /// Time to a verified Cloudflare trace body — a local SYN-ACK or MITM handshake cannot produce one.
    static func httpProbe() -> Double? {
        let urls = traceEndpoints.map { "\($0)\(tracePath)?n=\(UUID().uuidString)" }
        for url in urls {
            if let ms = httpTrace(url) { return ms }
        }
        return nil
    }

    /// While using IPv6 WAN probes, never wait for an IPv4 trace endpoint first. This rare case
    /// keeps curl, which is known to check the certificate of a bare IPv6 address.
    static func httpProbe(family: IPVersion) -> Double? {
        guard family == .ipv6 else { return httpProbe() }
        for host in trace6Hosts {
            let r = runProcess("/usr/bin/curl", curlArguments(
                "https://[\(host)]\(tracePath)?n=\(UUID().uuidString)",
                headers: [HTTPHeader.cacheControlArgument, HTTPHeader.acceptEncodingArgument],
                family: .ipv6, timeout: httpWait, report: "%{http_code} %{time_starttransfer}"
            ), timeout: httpWait + Configuration.reliability.probeCompletionAllowance)
            let reply = splitCurlOutput(r.stdoutData, bodyLimit: 65536)
            let fields = reply.trailer.split(separator: " ")
            if r.succeeded, fields.count == 2, let status = Int(fields[0]), (200..<300).contains(status),
               let seconds = Double(fields[1]), let ms = finiteNonNeg(seconds * 1000),
               isCloudflareTrace(reply.body) { return ms }
        }
        return nil
    }

    /// Captive HTML and cached junk will not match.
    static func isCloudflareTrace(_ body: String) -> Bool {
        (body.contains("\nh=") || body.hasPrefix("fl=")) && body.contains("colo=")
    }

    private static func httpTrace(_ url: String) -> Double? {
        guard let u = URL(string: url) else { return nil }
        var req = URLRequest(url: u)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = httpWait
        req.setValue(HTTPHeader.identityEncoding, forHTTPHeaderField: HTTPHeader.acceptEncoding)
        req.setValue(HTTPHeader.noCache, forHTTPHeaderField: HTTPHeader.cacheControl)

        let t0 = BandwidthClock.now()
        let sem = DispatchSemaphore(value: 0)
        // A late completion after our timeout must not race with this thread's read.
        let reply = Locked<(status: Int, body: Data?)>((0, nil))
        let task = httpSession.dataTask(with: req) { data, resp, _ in
            reply.set(((resp as? HTTPURLResponse)?.statusCode ?? 0, data))
            sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + httpWait + Configuration.reliability.probeCompletionAllowance) == .timedOut {
            task.cancel()
            return nil
        }
        let (status, body) = reply.value
        guard (200..<300).contains(status),
              let data = body, let text = String(data: data, encoding: .utf8),
              isCloudflareTrace(text) else { return nil }
        return finiteNonNeg((BandwidthClock.now() - t0) * 1000)
    }
}

/// Value shared between probe threads. A probe that finishes after `cycleWait` writes into a
/// snapshot nobody reads again, so it is dropped rather than published late.
final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T { lock.lock(); defer { lock.unlock() }; return stored }
    func set(_ v: T) { lock.lock(); stored = v; lock.unlock() }
    func mutate(_ f: (inout T) -> Void) { lock.lock(); f(&stored); lock.unlock() }
}
