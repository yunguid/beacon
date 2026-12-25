import Foundation

/// Each lane owns one outstanding request. Slow work never queues more copies of itself.
struct ProbeLane {
    private(set) var busy = false
    private(set) var lastStart: TimeInterval?

    /// The interval counts from the last start, whatever was planned at that time, so a shorter
    /// one takes effect at once.
    mutating func start(at now: TimeInterval, interval: TimeInterval) -> Bool {
        guard !busy, lastStart.map({ now - $0 >= interval }) ?? true else { return false }
        busy = true; lastStart = now
        return true
    }
    mutating func finish() { busy = false }
    mutating func resetSchedule() { lastStart = nil }
}

struct TroubleConfig: Sendable {
    /// A failure is a sign of trouble only if the same target answered within this time. Many
    /// networks block pings, and a target that never answers says nothing about faults.
    var trustedFor: TimeInterval = 60
    /// This many targets failing at about the same time means that the link itself loses packets.
    var linkFailureTargets = 2
    /// This many failing at the same moment mean that nothing got through. Random loss almost never
    /// takes so many pings of one round.
    var interruptionTargets = 3
    /// Slow replies, one failing target, a login page while websites load, or websites that load only
    /// over IPv6 count as trouble for this long. After that they are how this network is, such as a
    /// satellite link or one that blocks Apple's check page. They count again after the same time
    /// without them.
    var minorSignLimit: TimeInterval = 60
    /// When slow replies end after a longer time than that, this much full speed lets the score follow.
    var slowEndDuration: TimeInterval = 30
    /// But only once in this time, because the delay of some networks goes up and down all day.
    var slowEndSpacing: TimeInterval = 600
    /// Trouble without a break for this long is a lasting one, such as an outage of the provider.
    var lastingAfter: TimeInterval = 600
}

extension Configuration {
    /// Which signs return probing to full speed.
    static let trouble = TroubleConfig()
}

/// Signs that something is wrong now. They keep probing at full speed, so only a change for the
/// worse counts. A sign holds for `troubleProbeDuration`, an interruption for the health window.
struct TroubleSigns {
    private struct Series {
        private var first = -TimeInterval.infinity, last = -TimeInterval.infinity

        mutating func add(at now: TimeInterval, limit: TimeInterval) {
            if now - last >= limit { first = now }
            last = now
        }
        func holds(at now: TimeInterval, for duration: TimeInterval, limit: TimeInterval) -> Bool {
            now - last < duration && now - first < limit
        }
    }

    private let config: MonitoringConfig
    private let limits: TroubleConfig
    private var calibrationEnds = -TimeInterval.infinity
    private var replies: [String: (ms: Double, at: TimeInterval)] = [:]
    private var failures: [String: TimeInterval] = [:]
    private var lost = Series(), slow = Series(), loginPage = Series(), onlyIPv6 = Series()
    /// The last round in which no website loaded. A login page that is in the way does that too.
    private var websitesFailedAt = -TimeInterval.infinity
    /// When nothing got through for the last time.
    private var interruptedAt = -TimeInterval.infinity
    /// When replies stopped being slow after a long time.
    private var slowEndedAt = -TimeInterval.infinity

    init(config: MonitoringConfig = Configuration.monitoring, limits: TroubleConfig = Configuration.trouble) {
        self.config = config; self.limits = limits
    }

    /// New measurements start at full speed, long enough for a first health score even where the
    /// HTTPS fallback has to supply it.
    mutating func calibrate(at now: TimeInterval) {
        calibrationEnds = now + config.initialFallbackDelay
            + Double(Configuration.health.minCycles) * config.probeInterval
    }

    /// A change of delay counts in full here, however long the wait was. Only full speed can show
    /// whether it is jitter.
    mutating func answered(_ target: String, ms: Double, at now: TimeInterval) {
        if !RecentTrouble.warnings(ms: ms, previous: replies[target]?.ms, wait: config.probeInterval, config: config).isEmpty {
            slow.add(at: now, limit: limits.minorSignLimit)
        }
        func isSlow(_ ms: Double) -> Bool { Health.latencyPenalty(ms) > config.recentTroublePenalty }
        // A short slow phase ends while its own sign still holds.
        if let before = replies[target], isSlow(before.ms), !isSlow(ms), !slowIsTrouble(at: now),
           now - slowEndedAt >= limits.slowEndSpacing { slowEndedAt = now }
        replies[target] = (ms, now)
    }

    mutating func failed(_ target: String, at now: TimeInterval) {
        guard let reply = replies[target], now - reply.at <= limits.trustedFor else { return }
        failures[target] = now
        lost.add(at: now, limit: limits.minorSignLimit)
        // The pings of one round time out together.
        if failures.values.filter({ now - $0 < 1 }).count >= limits.interruptionTargets { interruptedAt = now }
    }

    /// A round that could not be measured is no sign, and does not end an earlier one either.
    mutating func websites(ipv4: InternetStatus, ipv6: InternetStatus, at now: TimeInterval) {
        guard ipv4 != .unknown else { return }
        if ipv4 == .reachable {
            websitesFailedAt = -.infinity
        } else if ipv6 == .reachable {
            websitesFailedAt = -.infinity
            onlyIPv6.add(at: now, limit: limits.minorSignLimit)
        } else {
            websitesFailedAt = now; interruptedAt = now
        }
    }

    mutating func portal(_ result: Latency.Captive, at now: TimeInterval) {
        if result == .portal { loginPage.add(at: now, limit: limits.minorSignLimit) }
    }

    /// Something that used to work has failed, so web access must be checked at full speed.
    func webAccessInDoubt(at now: TimeInterval) -> Bool {
        let duration = config.troubleProbeDuration
        return now - websitesFailedAt <= config.websiteFreshFor
            || [lost, loginPage, onlyIPv6].contains { $0.holds(at: now, for: duration, limit: limits.minorSignLimit) }
            || failures.values.filter { now - $0 < duration }.count >= limits.linkFailureTargets
    }

    private func slowIsTrouble(at now: TimeInterval) -> Bool {
        slow.holds(at: now, for: config.troubleProbeDuration, limit: limits.minorSignLimit)
    }

    /// The score should recover from an interruption or a slow phase as fast as at full speed. An old
    /// result leaves it after as many further probes at any pace, and at a slow one they would take
    /// three times as long.
    func present(at now: TimeInterval) -> Bool {
        now < calibrationEnds || webAccessInDoubt(at: now) || slowIsTrouble(at: now)
            || now - interruptedAt < Configuration.health.window || now - slowEndedAt < limits.slowEndDuration
    }
}

/// Main-thread scheduler; blocking transports run on workers. Every completion carries its epoch.
/// The activity level sets the interval, but any sign of trouble returns to `probeInterval` here,
/// so slow probing cannot hide a fault.
final class LiveProbes {
    enum Event {
        case wanFamily(IPVersion)
        case wan(family: IPVersion, slot: Int, started: TimeInterval, outcome: Latency.PingOutcome, gatewayMs: Double?)
        case router(LocalProbeResult)
        case websites(IPWebsiteChecks)
        case portal(Latency.Captive)
        case fallback(family: IPVersion, ms: Double?)
    }
    struct Transport {
        var ping: (String, Int) -> Latency.PingOutcome = { Latency.ping($0, timeoutMs: $1) }
        var website: (Latency.InternetSite, IPVersion) -> Latency.InternetCheck = { Latency.checkInternet($0, family: $1) }
        var portal: () -> Latency.Captive = Latency.detectPortal
        var fallback: (IPVersion) -> Double? = { Latency.httpProbe(family: $0) }
        /// A session per transport preserves protocol selection without coupling scheduling
        /// to real router sockets. Tests can replace this lane just like every WAN lane.
        /// The last argument is the current measurement interval.
        var local: (LocalRouter, Int, TimeInterval) -> LocalProbeResult? = {
            let session = LocalProbeSession()
            return { router, epoch, interval in session.poll(router, epoch: epoch, interval: interval) }
        }()
    }
    /// Runs a blocking job on a worker, then runs the closure it returns on the main thread.
    typealias Worker = (@escaping () -> () -> Void) -> Void
    /// Starts one of several requests that run at the same time.
    typealias Starter = (@escaping () -> Void) -> Void

    private let transport: Transport
    private let config: MonitoringConfig
    private let clock: () -> TimeInterval
    private let worker: Worker
    private let concurrently: Starter
    /// Tests replace the clock, the worker and the starter together to run hours of probing at once.
    init(transport: Transport = Transport(), config: MonitoringConfig = Configuration.monitoring,
         clock: @escaping () -> TimeInterval = HealthTracker.now, worker: @escaping Worker = LiveProbes.background,
         concurrently: @escaping Starter = LiveProbes.concurrently) {
        self.transport = transport; self.config = config
        self.clock = clock; self.worker = worker; self.concurrently = concurrently
        signs = TroubleSigns(config: config)
        pace = config.probeInterval
    }
    var receive: ((Int, Event) -> Void)?
    /// The network needs full-speed measurement now. Feed it to `ActivityLevel.current`.
    private(set) var trouble = false
    /// The trouble has gone on for `TroubleConfig.lastingAfter`. The probes stay at full speed.
    private(set) var troubleIsLasting = false
    /// Runs on the main thread when one of the two changes, also from inside `poll`.
    var troubleChanged: (() -> Void)?
    /// Start of the round of website checks whose result `receive` gets now. There is only one
    /// round at a time.
    var websitesStarted: TimeInterval? { websites.lastStart }

    private var signs: TroubleSigns
    private var troubleSince: TimeInterval = 0
    private var offline = false
    private var epoch: Int?
    private var epochStarted: TimeInterval = 0
    private var wanBusy: Set<String> = []
    /// WAN targets start together on this clock. Health groups replies into rounds by start
    /// time; a target restarting by itself after a timeout would form rounds of its own.
    private var wanStarted: TimeInterval?
    private var wanFamily = IPVersion.ipv4
    private var wanGeneration = 0
    private var router = ProbeLane(), websites = ProbeLane(), portal = ProbeLane()
    private var websiteRound = 0
    private var fallback: [IPVersion: ProbeLane] = [:]
    private var gateway: (ms: Double, at: TimeInterval, pace: TimeInterval, family: IPVersion)?
    /// Interval between rounds since the last poll.
    private var pace: TimeInterval
    private var lastWAN: TimeInterval?
    /// Start of the first WAN round after `lastWAN`. nil while every round has been answered.
    private var silentSince: TimeInterval?
    private var lastPortal = Latency.Captive.unknown
    private var webHealthy = false

    /// Call this at every wake of the shared clock: router trials and the HTTPS fallback have
    /// their own times. `interval` is the probe interval of the current level.
    func poll(identity: Identity, epoch: Int, paused: Bool, interval: TimeInterval,
              now: TimeInterval = HealthTracker.now()) {
        if self.epoch != epoch {
            self.epoch = epoch
            signs = TroubleSigns(config: config)
            troubleSince = now
            router.resetSchedule(); websites.resetSchedule(); portal.resetSchedule()
            for family in IPVersion.allCases { fallback[family]?.resetSchedule() }
            gateway = nil; lastPortal = .unknown; webHealthy = false
            restartWAN(at: now)
            selectWANFamily(.ipv4, epoch: epoch, now: now)
        }
        offline = identity.type == NetType.offline
        updateTrouble(at: now)
        guard !paused else { return }
        let pace = trouble ? config.probeInterval : max(config.probeInterval, interval)
        self.pace = pace
        // A wake may come this much before its time, to share it with other jobs.
        let slack = pace * Configuration.wake.earlyShare
        let routerInterval = config.localConfirmationInterval
        let routerSlack = min(slack, routerInterval * Configuration.wake.earlyShare)
        if let target = identity.localRouter, router.start(at: now, interval: routerInterval - routerSlack) {
            work({ self.transport.local(target, epoch, pace) }) { result in
                self.router.finish()
                guard self.epoch == epoch, let result else { return }
                let at = self.clock(), source = "router \(result.method.rawValue)"
                switch result.outcome {
                case .reply(let r):
                    self.signs.answered(source, ms: r.ms, at: at)
                    if result.method == .icmp {
                        self.gateway = (r.ms, at, pace, target.address.contains(":") ? .ipv6 : .ipv4)
                    } else {
                        self.gateway = nil
                    }
                case .lost, .unmeasured:
                    self.signs.failed(source, at: at)
                }
                self.receive?(epoch, .router(result))
                self.updateTrouble(at: at)
            }
        }
        // Switching families gives IPv6 its own lanes; old IPv4 timeouts cannot hold it up.
        let family = wanFamily, generation = wanGeneration
        // A round starts once the interval has passed and some target is free. A target still
        // waiting out a timeout misses rounds and joins the next one that starts after it finishes.
        let targets = Latency.icmpTargets(for: family)
        if wanStarted.map({ now - $0 >= pace - slack }) ?? true, !wanBusy.isSuperset(of: targets) {
            wanStarted = now
            if silentSince == nil { silentSince = now }
            let gw = gatewayMs(for: family, at: now)
            for (slot, host) in targets.enumerated() where !wanBusy.contains(host) {
                wanBusy.insert(host)
                work({ self.transport.ping(host, self.config.icmpTimeoutMs) }) { result in
                    self.wanBusy.remove(host)
                    guard self.epoch == epoch, self.wanGeneration == generation else { return }
                    let at = self.clock(), currentGateway = self.gatewayMs(for: family, at: at) ?? gw
                    if case .wan(let ms) = Self.verdict(result, gatewayMs: currentGateway) {
                        self.lastWAN = at; self.silentSince = nil
                        self.signs.answered(host, ms: ms, at: at)
                    } else {
                        self.signs.failed(host, at: at)
                    }
                    self.receive?(epoch, .wan(family: family, slot: slot, started: now, outcome: result, gatewayMs: currentGateway))
                    self.updateTrouble(at: at)
                }
            }
        }
        let needsFallback = needsFallback(at: now)
        // Web access is checked less often while everything works. The longer interval is a whole
        // number of rounds, so that the check shares their wakes.
        let healthyInterval = (config.healthyWebsiteInterval / pace).rounded(.up) * pace
        let webWorks = webHealthy && !signs.webAccessInDoubt(at: now)
        // Without pings, website checks are the first to notice an outage and stay in every round.
        // So do those that fail over IPv4: only two failures within `websiteFreshFor` keep that in the menu.
        let pingsWork = lastWAN != nil && !needsFallback
        if websites.start(at: now, interval: (webWorks && pingsWork ? healthyInterval : pace) - slack) {
            let round = websiteRound
            websiteRound += 1
            let headStart = config.websiteHeadStart, concurrently = concurrently
            work({
                let group = DispatchGroup(), results = Locked(IPWebsiteChecks())
                let sites = Latency.InternetSite.allCases
                for (offset, family) in IPVersion.allCases.enumerated() {
                    // Each family leads with a different site, and the lead alternates by round,
                    // so every site is still fetched every round when both families work.
                    let lead = (round + offset) % sites.count
                    let order = Array(sites[lead...] + sites[..<lead])
                    group.enter()
                    concurrently {
                        let checks = Self.staggeredChecks(order: order, headStart: headStart, concurrently: concurrently) { site in
                            let check = self.transport.website(site, family)
                            var state = "ok", ms: Double? = check.seconds * 1000
                            switch check.outcome {
                            case .ok: break
                            case .failed(let why): state = "FAIL(\(why))"; ms = nil
                            case .unmeasured(let why): state = "unmeasured(\(why.prefix(40)))"; ms = nil
                            }
                            ProbeLog.shared.record("probe", key: "website \(site.rawValue) \(family.rawValue)", state: state, ms: ms,
                                                   "website \(site.rawValue) \(family.rawValue) \(check.summary) epoch=\(epoch)")
                            return check
                        }
                        results.mutate { for (site, check) in checks { $0.record(check, site: site, family: family) } }
                        group.leave()
                    }
                }
                group.wait()
                return results.value
            }) { checks in
                self.websites.finish()
                guard self.epoch == epoch else { return }
                let at = self.clock(), ipv4 = checks.status(for: .ipv4)
                self.webHealthy = ipv4 == .reachable
                let ipv6 = checks.status(for: .ipv6)
                self.signs.websites(ipv4: ipv4, ipv6: ipv6, at: at)
                if ipv4 == .reachable {
                    self.selectWANFamily(.ipv4, epoch: epoch, now: at)
                } else if ipv4 == .unreachable && ipv6 == .reachable {
                    self.selectWANFamily(.ipv6, epoch: epoch, now: at)
                }
                self.receive?(epoch, .websites(checks))
                self.updateTrouble(at: at)
            }
        }
        if portal.start(at: now, interval: (webWorks ? healthyInterval : pace) - slack) {
            work({ self.transport.portal() }) { result in
                self.portal.finish()
                guard self.epoch == epoch else { return }
                let at = self.clock()
                self.lastPortal = result
                self.signs.portal(result, at: at)
                self.receive?(epoch, .portal(result))
                self.updateTrouble(at: at)
            }
        }
        // The fallback has its own clock and never delays router, WAN, or website measurements.
        if needsFallback, (lastPortal != .portal || family == .ipv6),
           fallback[family, default: ProbeLane()].start(at: now, interval: pace - slack) {
            work({ self.transport.fallback(family) }) { ms in
                self.fallback[family]?.finish()
                guard self.epoch == epoch, self.wanGeneration == generation else { return }
                let at = self.clock(), source = "https \(family.rawValue)"
                if let ms { self.signs.answered(source, ms: ms, at: at) } else { self.signs.failed(source, at: at) }
                self.receive?(epoch, .fallback(family: family, ms: ms))
                self.updateTrouble(at: at)
            }
        }
    }

    /// Give the first ICMP round its deadline before starting a fallback. Thereafter it starts once
    /// pings have gone unanswered: the age of the last reply alone would also be high between two
    /// slow rounds, so the time counts from the first round without a reply as well.
    private func needsFallback(at now: TimeInterval) -> Bool {
        guard let lastWAN else { return now - epochStarted >= config.initialFallbackDelay }
        let silence = silentSince.map { now - $0 } ?? 0
        return now - lastWAN > config.wanFreshFor && silence >= config.wanFreshFor - config.probeInterval
    }

    /// A reading must last until the next one. The slower of the two paces around it says when
    /// that is.
    private func gatewayMs(for family: IPVersion, at now: TimeInterval) -> Double? {
        guard let gateway, gateway.family == family,
              now - gateway.at <= config.gatewayFreshFor + max(gateway.pace, pace) - config.probeInterval else { return nil }
        return gateway.ms
    }

    /// Without a network there is nothing to measure at full speed. Its return starts a new epoch.
    private func updateTrouble(at now: TimeInterval) {
        let found = !offline && signs.present(at: now)
        if found != trouble { troubleSince = now }
        let lasting = found && now - troubleSince >= Configuration.trouble.lastingAfter
        guard found != trouble || lasting != troubleIsLasting else { return }
        trouble = found; troubleIsLasting = lasting
        troubleChanged?()
    }

    /// One success proves a family reachable, so a healthy round needs only the first site.
    /// The next site starts as soon as one fails, or after `headStart` if none has answered,
    /// which keeps a hung first site from delaying the verdict by its whole timeout. Returns
    /// once a site succeeds or all have finished; a failure verdict therefore still rests on
    /// every site. Results that arrive after a success are dropped.
    static func staggeredChecks<Site>(order: [Site], headStart: TimeInterval, concurrently: Starter = LiveProbes.concurrently,
                                      check: @escaping (Site) -> Latency.InternetCheck)
        -> [(site: Site, check: Latency.InternetCheck)] {
        let finished = Locked<[(site: Site, check: Latency.InternetCheck)]>([])
        let completion = DispatchSemaphore(value: 0)
        var started = 0, completed = 0
        func start() {
            let site = order[started]
            started += 1
            concurrently {
                let result = autoreleasepool { check(site) }
                finished.mutate { $0.append((site, result)) }
                completion.signal()
            }
        }
        guard !order.isEmpty else { return [] }
        start()
        while true {
            let deadline: DispatchTime = started < order.count ? .now() + headStart : .distantFuture
            if completion.wait(timeout: deadline) == .timedOut { start(); continue }
            completed += 1
            let results = finished.value
            if results.contains(where: { if case .ok = $0.check.outcome { return true } else { return false } }) { return results }
            if started < order.count { start() } else if completed == started { return results }
        }
    }

    private func selectWANFamily(_ family: IPVersion, epoch: Int, now: TimeInterval) {
        guard wanFamily != family else { return }
        wanFamily = family; wanGeneration &+= 1
        fallback[family]?.resetSchedule()
        restartWAN(at: now)
        receive?(epoch, .wanFamily(family))
    }

    private func restartWAN(at now: TimeInterval) {
        epochStarted = now
        wanStarted = nil; lastWAN = nil; silentSince = nil
        signs.calibrate(at: now)
    }

    private func work<T>(_ operation: @escaping () -> T, completion: @escaping (T) -> Void) {
        worker {
            let result = operation()
            return { completion(result) }
        }
    }

    static func concurrently(_ request: @escaping () -> Void) {
        DispatchQueue.global(qos: .utility).async(execute: request)
    }

    static func background(_ job: @escaping () -> () -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let finish = autoreleasepool(invoking: job)
            DispatchQueue.main.async(execute: finish)
        }
    }

    static func verdict(_ outcome: Latency.PingOutcome, gatewayMs: Double?) -> Latency.EchoVerdict {
        switch outcome {
        case .reply(let r): return Latency.judge(r, gatewayMs: gatewayMs)
        case .lost: return .noReply
        case .unmeasured: return .unmeasured
        }
    }
}
