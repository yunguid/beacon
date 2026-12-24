import Foundation

/// Ages of probe results for the health model, which is tuned for one probe every three seconds.
/// Probing less often on purpose says nothing about the network, so that extra waiting does not
/// age a result: a score rests on about the same number of probes at every interval. Without
/// this, one lost ping at ten seconds would weigh as much as three at three seconds.
/// Failures age like answers: with their real age they would count for less than the answers
/// around them, and slow probing would hide half of the loss. After an interruption
/// `TroubleSigns` keeps full speed until it has left the score.
enum ProbeAge {
    struct Result {
        var at: TimeInterval
        /// The probe interval in force when the result was recorded.
        var interval: TimeInterval
    }

    /// `results` are ordered by time. A gap counts in full beyond its planned interval, which
    /// covers pauses and requests that hang.
    static func ages(of results: [Result], now: TimeInterval, interval: TimeInterval,
                     usual: TimeInterval = Configuration.monitoring.probeInterval) -> [TimeInterval] {
        var ages = [TimeInterval](repeating: 0, count: results.count)
        var skipped: TimeInterval = 0, next = (at: now, interval: interval)
        for (index, result) in results.enumerated().reversed() {
            let planned = max(result.interval, next.interval)
            skipped += max(0, min(next.at - result.at, planned) - usual)
            ages[index] = now - result.at - skipped
            next = (result.at, result.interval)
        }
        return ages
    }

    /// The part of a change in delay that counts as jitter after a planned wait. Delay also moves
    /// slowly, so replies that are further apart differ by more. How much more depends on the
    /// network. The square root is right for delay that wanders at random, which lies between a
    /// steady drift and a change with every ping.
    static func jitterShare(after wait: TimeInterval, usual: TimeInterval = Configuration.monitoring.probeInterval) -> Double {
        (usual / max(usual, wait)).squareRoot()
    }
}

/// Partial rounds are replaced as replies arrive, never counted as extra probe cycles.
/// Website evidence has its own history so a single failed check cannot become two failures
/// merely because more ping replies arrived.
struct LiveHealthTracker {
    let config: HealthConfig
    let monitoring: MonitoringConfig
    init(config: HealthConfig = Configuration.health, monitoring: MonitoringConfig = Configuration.monitoring) {
        self.config = config; self.monitoring = monitoring
        probeInterval = monitoring.probeInterval
    }
    /// Set this to the probe interval of the current activity level. A reset keeps it.
    var probeInterval: TimeInterval
    private struct Round {
        var sample: HealthSample
        var interval: TimeInterval
    }
    private(set) var wanFamily = IPVersion.ipv4
    /// Ordered by start time.
    private var rounds: [Round] = []
    private var fallbackSamples: [Round] = []
    private var web: [(at: TimeInterval, reachable: Bool)] = []
    private var ipChecks: [(at: TimeInterval, ipv4: InternetStatus, ipv6: InternetStatus, dns: Bool)] = []
    private var portalAt: TimeInterval?
    private var settleUntil: TimeInterval?

    mutating func reset() {
        let interval = probeInterval
        self = Self(config: config, monitoring: monitoring)
        probeInterval = interval
    }
    /// Website evidence survives a transport switch; RTT, jitter and loss must not cross families.
    mutating func selectWANFamily(_ family: IPVersion) {
        guard family != wanFamily else { return }
        wanFamily = family
        rounds.removeAll(); fallbackSamples.removeAll()
    }
    mutating func settle(at now: TimeInterval = HealthTracker.now()) { settleUntil = now + config.settleLimit }
    private mutating func accept(success: Bool, at now: TimeInterval) -> Bool {
        if let until = settleUntil {
            guard success || now >= until else { return false }
            settleUntil = nil
        }
        rounds = zip(rounds, ages(of: rounds, now: now)).filter { $1 <= config.window }.map(\.0)
        fallbackSamples = zip(fallbackSamples, ages(of: fallbackSamples, now: now)).filter { $1 <= config.window }.map(\.0)
        web.removeAll { now - $0.at > config.window }
        return true
    }

    private func ages(of rounds: [Round], now: TimeInterval) -> [TimeInterval] {
        ProbeAge.ages(of: rounds.map { .init(at: $0.sample.at, interval: $0.interval) },
                      now: now, interval: probeInterval, usual: monitoring.probeInterval)
    }

    /// The samples within the health window, dated so that the model sees these ages.
    private func modelSamples(_ rounds: [Round], now: TimeInterval) -> [HealthSample] {
        zip(rounds.indices, ages(of: rounds, now: now)).compactMap { index, age in
            guard age <= config.window else { return nil }
            var sample = rounds[index].sample
            sample.at = now - age
            if index > 0 {
                let wait = max(rounds[index - 1].interval, rounds[index].interval)
                sample.jitterShare = ProbeAge.jitterShare(after: wait, usual: monitoring.probeInterval)
            }
            return sample
        }
    }

    @discardableResult
    mutating func recordTarget(slot: Int, verdict: Latency.EchoVerdict, started: TimeInterval,
                               at now: TimeInterval = HealthTracker.now()) -> Bool {
        guard verdict != .unmeasured else { return false }
        let success: Bool
        if case .wan = verdict { success = true } else { success = false }
        guard accept(success: success, at: now) else { return false }
        // Replies arrive out of order: a timeout ends an older round than the newest one.
        var index = rounds.endIndex
        while index > 0, rounds[index - 1].sample.at > started { index -= 1 }
        if index == 0 || rounds[index - 1].sample.at != started {
            let targets = Array(repeating: Latency.EchoVerdict.unmeasured, count: Latency.icmpTargets(for: wanFamily).count)
            rounds.insert(Round(sample: HealthSample(at: started, ms: nil, source: nil, targets: targets, internet: .unknown),
                                interval: probeInterval), at: index)
            index += 1
        }
        rounds[index - 1].sample.targets[slot] = verdict
        let replies = rounds[index - 1].sample.targets.compactMap { v -> Double? in if case .wan(let ms) = v { return ms }; return nil }
        rounds[index - 1].sample.ms = replies.min()
        rounds[index - 1].sample.source = replies.isEmpty ? nil : .icmp
        return true
    }

    mutating func recordFallback(_ ms: Double?, at now: TimeInterval = HealthTracker.now()) {
        guard accept(success: ms != nil, at: now) else { return }
        fallbackSamples.append(Round(sample: HealthSample(at: now, ms: ms, source: .http, targets: [], internet: .unknown),
                                     interval: probeInterval))
    }

    mutating func recordWeb(_ checks: [String: Bool], at now: TimeInterval = HealthTracker.now()) {
        guard !checks.isEmpty else { return }
        let reachable = checks.values.contains(true)
        guard accept(success: reachable, at: now) else { return }
        web.append((now, reachable))
    }

    mutating func recordIPWeb(_ checks: IPWebsiteChecks, at now: TimeInterval = HealthTracker.now()) {
        let ipv4 = checks.status(for: .ipv4), ipv6 = checks.status(for: .ipv6)
        guard accept(success: ipv4 == .reachable || ipv6 == .reachable, at: now) else { return }
        ipChecks.removeAll { now - $0.at > monitoring.websiteFreshFor }
        ipChecks.append((now, ipv4, ipv6, checks.dnsFailed))
        recordWeb(checks.combined, at: now)
    }

    mutating func recordPortal(_ captive: Bool, at now: TimeInterval = HealthTracker.now()) {
        portalAt = captive ? now : nil
    }

    func hasFreshWebCheck(now: TimeInterval = HealthTracker.now()) -> Bool {
        web.last.map { now - $0.at <= monitoring.websiteFreshFor } ?? false
    }

    func transportReport(now: TimeInterval = HealthTracker.now()) -> HealthReport? {
        let lastWAN = rounds.last(where: { $0.sample.ms != nil })?.sample.at
        let lastHTTPS = fallbackSamples.last(where: { $0.sample.ms != nil })?.sample.at
        // ICMP filtering must not look like loss when independent HTTPS probes work,
        // including when a previously pingable network starts filtering ICMP.
        let useHTTPS = lastWAN == nil || (lastHTTPS.map { $0 > lastWAN! } == true && now - lastWAN! > monitoring.wanFreshFor)
        let http = useHTTPS ? modelSamples(fallbackSamples, now: now) : []
        return Health.evaluate(http.isEmpty ? modelSamples(rounds, now: now) : http, now: now, config: config)
    }

    func report(now: TimeInterval = HealthTracker.now()) -> HealthReport? {
        var result = transportReport(now: now)
        let samples = rounds.map(\.sample)
        let checks = web.filter { now - $0.at <= monitoring.websiteFreshFor }
        if let last = checks.last, !last.reachable {
            let portal = portalAt.map { now - $0 <= monitoring.websiteFreshFor } ?? false
            let noWAN = !samples.contains { now - $0.at <= monitoring.wanFreshFor && $0.ms != nil }
            let fallbackFailed = fallbackSamples.last.map {
                now - $0.sample.at <= monitoring.fallbackFailureFreshFor && $0.sample.ms == nil
            } ?? false
            let confirmed = portal || (noWAN && fallbackFailed) || checks.dropLast().last?.reachable == false
            if confirmed {
                if result == nil { result = HealthReport(score: 0, loss: 0, jitterMs: nil, latencyMs: nil) }
                result?.score = 0; result?.internetReachable = false
            } else { result?.websitesFailing = true }
        }
        let freshIP = ipChecks.filter { now - $0.at <= monitoring.websiteFreshFor }
        if let last = freshIP.last {
            // Two consecutive failed rounds confirm it. A round that could not be measured cannot
            // help confirm it, and once it is confirmed such a round does not clear it either.
            let failedRounds = freshIP.reduce(0) { count, check in
                switch check.ipv4 {
                case .unreachable: return count + 1
                case .reachable: return 0
                case .unknown: return count >= 2 ? count : 0
                }
            }
            let ipv4Unavailable = failedRounds >= 2
            // A round that could not be measured says nothing about the other half of the
            // verdict either: take IPv6 and DNS from the last round that measured them.
            let ipv6 = (freshIP.last { $0.ipv6 != .unknown } ?? last).ipv6
            let lookups = freshIP.last { $0.ipv4 != .unknown } ?? last
            if ipv4Unavailable && result == nil {
                // Successful IPv6 websites establish partial access before RTT calibration.
                result = HealthReport(score: ipv6 == .reachable ? 100 : 0, loss: 0, jitterMs: nil, latencyMs: nil)
            }
            result?.ipv4Unavailable = ipv4Unavailable
            result?.ipv6Reachable = ipv6 == .reachable
            if ipv4Unavailable, let score = result?.score {
                // Keep working IPv6 visibly distinct from a complete outage, even if the
                // transport score rounds to zero while IPv4 pings are failing.
                result?.score = ipv6 == .reachable
                    ? max(1, Int((Double(score) / config.ipv6OnlyScoreDivisor).rounded())) : 0
            }
            // Offline or with many lost packets, names fail to resolve too; only pings that still
            // answer single out DNS.
            // The ping must have been sent after lookups began to fail: a lost ping is not known
            // to be lost for its whole timeout, so a reply from just before an outage proves nothing.
            // A site reached over IPv6 since then means names resolve again.
            if lookups.dns, ipv6 != .reachable, (result?.loss ?? 0) < monitoring.lookupLoss {
                let measured = freshIP.filter { $0.ipv4 != .unknown }
                let failingSince = measured.reversed().prefix { $0.dns }.last?.at ?? lookups.at
                result?.dnsFailing = samples.contains {
                    $0.ms != nil && $0.at >= failingSince && now - $0.at <= monitoring.wanFreshFor
                }
            }
        }
        return result
    }

    func latencyReadings(now: TimeInterval = HealthTracker.now()) -> [Double] {
        rounds.filter { now - $0.sample.at <= monitoring.latencyStaleAfter }
            .compactMap(\.sample.ms).suffix(monitoring.displayLatencyReadings)
    }
}

/// Short-lived evidence is independent of calibration and the smoothed quality score.
struct RecentTrouble {
    let config: MonitoringConfig
    let health: HealthConfig
    init(config: MonitoringConfig = Configuration.monitoring, health: HealthConfig = Configuration.health) {
        self.config = config; self.health = health
    }
    enum Warning: String { case latency, jitter, loss }
    /// When each warning ends.
    private var events: [String: TimeInterval] = [:]
    private var previous: [String: (ms: Double, interval: TimeInterval)] = [:]

    /// The warnings one reply deserves, compared with the previous one from the same target. `wait`
    /// is the planned time between the two. The speed of a change counts, because delay that only
    /// moves slowly also differs a lot after a long wait.
    static func warnings(ms: Double, previous: Double?, wait: TimeInterval, config: MonitoringConfig = Configuration.monitoring,
                         health: HealthConfig = Configuration.health) -> [Warning] {
        var warnings: [Warning] = []
        if Health.latencyPenalty(ms, config: health) > config.recentTroublePenalty { warnings.append(.latency) }
        if let previous {
            let change = abs(ms - previous) * min(1, config.probeInterval / wait)
            if Health.jitterPenalty(change, latencyMs: max(ms, previous), config: health) > config.recentTroublePenalty { warnings.append(.jitter) }
        }
        return warnings
    }

    /// `interval` is the current probe interval. A longer one also extends the warning, so that it
    /// does not go out before the next reply can renew it.
    mutating func record(_ verdict: Latency.EchoVerdict, target: String, label: String,
                         at now: TimeInterval = HealthTracker.now(), interval: TimeInterval) {
        var warnings: [Warning] = []
        switch verdict {
        case .wan(let ms):
            let before = previous[target]
            warnings = Self.warnings(ms: ms, previous: before?.ms, wait: max(before?.interval ?? 0, interval), config: config, health: health)
            previous[target] = (ms, interval)
        case .noReply:
            // A destination that never answered may simply block probing.
            if previous[target] != nil { warnings = [.loss] }
        case .onPath, .unmeasured: break
        }
        events = events.filter { now < $0.value }
        let end = now + config.recentTroubleDuration + max(0, interval - config.probeInterval)
        for warning in warnings { events["\(label) \(warning.rawValue)"] = end }
    }
    mutating func websitesFailed(at now: TimeInterval = HealthTracker.now()) {
        events["web access"] = now + config.recentTroubleDuration
    }
    func labels(now: TimeInterval = HealthTracker.now()) -> [String] {
        events.filter { now < $0.value }.keys.sorted()
    }
}

/// Count completed connectivity recoveries, not startup, wakes, or metadata-only path updates.
struct ReconnectHistory {
    let config: MonitoringConfig
    init(config: MonitoringConfig = Configuration.monitoring) { self.config = config }
    private var wasConnected: Bool?
    private var disconnected = false
    private var recoveries: [TimeInterval] = []
    mutating func observe(connected: Bool, at now: TimeInterval = HealthTracker.now()) {
        if let before = wasConnected {
            if before && !connected { disconnected = true }
            if !before && connected && disconnected { recoveries.append(now); disconnected = false }
        }
        wasConnected = connected
        recoveries.removeAll { now - $0 >= config.reconnectWindow }
    }
    mutating func wake() { wasConnected = nil; disconnected = false }
    func count(now: TimeInterval = HealthTracker.now()) -> Int { recoveries.filter { now - $0 < config.reconnectWindow }.count }
}
