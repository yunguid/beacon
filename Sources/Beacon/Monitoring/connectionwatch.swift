import Foundation

// Gives the fault finder, the history and the alerts the same measurements of the same moment, and
// finds out when an outage really began and ended. Everything here is plain values, so tests can
// play written timelines. App/beacon.swift feeds it, and stores, sends or shows what it returns.

struct ConnectionWatchConfig: Equatable, Sendable {
    /// A lost link that comes back on another network within this time was a change of network and
    /// not an outage. The radio and the link are also read at different moments, so this is the
    /// time to learn that Wi-Fi was switched off.
    var linkLossHold: TimeInterval = 10
}

extension Configuration {
    /// Timing of the outages in the history.
    static let connectionWatch = ConnectionWatchConfig()
}

extension WiFiReading {
    /// The reading, or nil when it is too old to say something about this moment. macOS sometimes
    /// stops answering questions about the radio. The diagnosis, the alerts and the menu use the
    /// same limit, so they never contradict each other.
    func ifRecent(at now: Date, maxAge: TimeInterval = Configuration.faultFinder.maxAge) -> WiFiReading? {
        abs(now.timeIntervalSince(at)) <= maxAge ? self : nil
    }
}

struct ConnectionWatch {
    /// What one call has brought.
    struct Output: Equatable, Sendable {
        var points: [HistoryPoint] = []
        var events: [HistoryEvent] = []
        var alerts: [BeaconAlert] = []
    }

    /// nil until the first update.
    private(set) var diagnosis: Diagnosis?
    /// The same answer with the numbers of the rows below it, which move less than the reports.
    func diagnosis(internet: HealthReport?, router: HealthReport?) -> Diagnosis? {
        tracker.diagnosis(internet: internet, router: router)
    }

    private var tracker = DiagnosisTracker()
    private var history = HistoryAccumulator()
    private var policy = AlertPolicy()
    private var outages = OutageLog()

    private var wifi: WiFiReading?
    /// Targets that have answered since the Mac joined this network. Many networks block pings, and
    /// a target that never answers says nothing about loss.
    private var answered: Set<String> = []
    private var lastReply: Date?
    /// The last network with a link.
    private var network: Identity?
    private var isOffline = false
    private var testStarted: Date?
    private var testIsOver = false
    /// Length of all speed tests so far. The fault finder and the alerts do not count this time.
    private var tested: TimeInterval = 0

    /// Speed tests fill the line on purpose, a sleeping Mac may have switched off its radio, and
    /// without a link it is the link that failed and not the probe.
    private var isMeasuring: Bool { testStarted == nil && !policy.isAsleep && !isOffline }

    // MARK: Measurements

    mutating func add(_ reading: WiFiReading) -> Output {
        wifi = reading
        guard !policy.isAsleep else { return Output() }
        return Output(points: history.add(reading).map { [$0] } ?? [])
    }

    mutating func add(_ roam: RoamEvent) -> Output { Output(events: [.roam(roam)]) }

    /// - Parameter started: when the ping was sent. A lost one is known only seconds later.
    mutating func ping(_ target: String, _ verdict: Latency.EchoVerdict, started: Date, at date: Date) -> Output {
        guard isMeasuring else { return Output() }
        switch verdict {
        case .wan(let ms):
            answered.insert(target)
            lastReply = date
            outages.connection.worked(at: started)
            return measured(latencyMs: ms, loss: 0, at: date)
        case .onPath, .noReply:
            guard answered.contains(target) else { return Output() }
            outages.connection.failed(at: started)
            return measured(loss: 1, at: date)
        case .unmeasured:
            return Output()
        }
    }

    /// The HTTPS fallback runs while no ping is answered. One that ends after the pings are back
    /// says nothing new.
    mutating func fallback(_ ms: Double?, at date: Date) -> Output {
        let target = "https"
        let pingsWork = lastReply.map { date.timeIntervalSince($0) < Configuration.monitoring.wanFreshFor } ?? false
        guard isMeasuring, !pingsWork else { return Output() }
        if let ms {
            answered.insert(target)
            outages.connection.worked(at: date)
            return measured(latencyMs: ms, loss: 0, at: date)
        }
        guard answered.contains(target) else { return Output() }
        outages.connection.failed(at: date)
        return measured(loss: 1, at: date)
    }

    /// - Parameter started: when the round began. Websites that do not answer take 10 seconds to fail.
    mutating func websites(_ checks: IPWebsiteChecks, started: Date, at date: Date) -> Output {
        endTest(at: date)
        guard isMeasuring else { return Output() }
        if checks.status(for: .ipv4) == .reachable || checks.status(for: .ipv6) == .reachable {
            outages.websiteLoaded(at: date)
        } else if checks.status(for: .ipv4) == .unreachable {
            outages.websites.failed(at: started)
        }
        return Output()
    }

    // MARK: Update

    /// Call this with every tick, also while alerts are turned off. The reports must be calculated
    /// for this moment.
    mutating func update(identity: Identity, internet: HealthReport?, router: HealthReport?, loginPage: Bool?,
                         allowed: Set<BeaconAlert.Kind>, at date: Date) -> Output {
        isOffline = identity.type == NetType.offline
        guard testStarted == nil else { return measured(at: date) }
        let watched = date.addingTimeInterval(-tested)
        let recentWiFi = wifi?.ifRecent(at: date)
        var reading = recentWiFi
        reading?.at.addTimeInterval(-tested)
        let found = tracker.update(DiagnosisInput(identity: identity, wifi: reading, router: router,
                                                  internet: internet, loginPage: loginPage), at: watched)
        diagnosis = found
        let wasAsleep = policy.isAsleep
        // The name of the interface does not get old.
        let alerts = policy.update(diagnosis: found, internet: internet, wifi: reading, wifiInUse: identity.usesWiFi(wifi),
                                   hasNetwork: !isOffline, failingFor: outages.failingSince.map(date.timeIntervalSince) ?? 0,
                                   allowed: allowed, at: watched)
        guard !policy.isAsleep else { return Output(alerts: alerts) }
        // The alerts wait only so long for a wake notice that does not come.
        if wasAsleep { wake() }

        // Its name may have become known only now.
        if !isOffline { network = identity }
        let works = policy.internetWorks
        let events = outages.update(works: works, isOffline: isOffline, location: found.location,
                                    radioReadAt: recentWiFi?.at, isNoticed: policy.hasNoticedOutage, at: date)
        var output: Output
        if !isOffline {
            output = measured(health: works == false ? 0 : internet.map { Double($0.score) }, at: date)
        } else if works == false, outages.isOpen {
            output = measured(loss: 1, health: 0, at: date)
        } else {
            // Wi-Fi is switched off, or that is not certain yet.
            output = measured(at: date)
        }
        output.events = events
        output.alerts = alerts
        return output
    }

    private mutating func measured(latencyMs: Double? = nil, loss: Double? = nil, health: Double? = nil, at date: Date) -> Output {
        Output(points: history.add(latencyMs: latencyMs, loss: loss, health: health, at: date).map { [$0] } ?? [])
    }

    // MARK: Interruptions

    /// The link was lost, came back or belongs to another network now.
    mutating func networkChanged(to identity: Identity, at date: Date) -> Output {
        testStarted = nil
        testIsOver = false
        answered = []
        lastReply = nil
        policy.settle(after: .networkChange)
        isOffline = identity.type == NetType.offline
        guard !isOffline else {
            outages.linkLost(at: date)
            return Output()
        }
        // The radio was read before this link was there.
        if identity.type == NetType.wifi, wifi?.state != .joined { wifi = nil }
        let isAnother = isAnotherNetwork(identity)
        policy.joined(isAnother: isAnother)
        defer { network = identity }
        guard isAnother else { return Output() }
        outages.movedToAnotherNetwork()
        // A VPN has the name of the Wi-Fi below it, which has not changed.
        return Output(events: [.networkChanged(at: date, name: identity.type == NetType.vpn ? PortName.vpn : identity.networkName)])
    }

    /// The first network after launch and the return to the last one are not a change. After a lost
    /// link macOS often knows the IPv6 router a moment before the IPv4 one. The same Wi-Fi then seems
    /// to have two routers, and only its name tells that it is the same.
    private func isAnotherNetwork(_ identity: Identity) -> Bool {
        guard let network, !identity.sameNetwork(as: network) else { return false }
        let isWiFi = identity.type == NetType.wifi && network.type == NetType.wifi && identity.iface == network.iface
        return !isWiFi || identity.networkName == nil || identity.networkName != network.networkName
    }

    /// Nothing is measured from the start of a speed test to the first website result after it. What
    /// was found before stays. Without that result a failed website check from before the test would
    /// be too old to count, and an outage would seem to be over.
    mutating func speedTest(isRunning: Bool, at date: Date) {
        testIsOver = !isRunning
        if isRunning { testStarted = testStarted ?? date }
    }

    private mutating func endTest(at date: Date) {
        guard testIsOver, let started = testStarted else { return }
        tested += max(0, date.timeIntervalSince(started))
        testStarted = nil
    }

    /// The last call before sleep.
    mutating func sleep() -> Output {
        testStarted = nil
        testIsOver = false
        policy.settle(after: .sleep)
        return finish()
    }

    /// Call this at a wake and empty the health trackers before the next update. That update still
    /// gets the network from before the sleep. It may be gone, and only a report shows that it is
    /// there. With an old report each wake would count as a lost connection.
    mutating func wake() {
        testStarted = nil
        testIsOver = false
        policy.settle(after: .wake)
        answered = []
        lastReply = nil
        outages.wake()
    }

    /// The last call before the app quits.
    mutating func finish() -> Output {
        Output(points: history.finish().map { [$0] } ?? [])
    }
}

// MARK: - Outages

/// Dates the outages of the history. An outage is confirmed later than it began and its end is
/// noticed later too, so this keeps the times of everything that failed or worked.
struct OutageLog {
    /// One kind of check. Pings need only an address, websites also need their names looked up. So
    /// websites can fail alone, and an answered ping says nothing about them.
    struct Checks {
        /// The first failure after the last success.
        private(set) var failingSince: Date?
        private(set) var lastFailure: Date?
        /// The first success after the last failure.
        private(set) var backAt: Date?
        private var lastSuccess: Date?

        mutating func worked(at date: Date) {
            if failingSince != nil { backAt = date }
            failingSince = nil
            lastSuccess = max(lastSuccess ?? date, date)
        }

        /// A failure that began before the last success is older news.
        mutating func failed(at date: Date) {
            guard lastSuccess.map({ date > $0 }) ?? true else { return }
            failingSince = min(failingSince ?? date, date)
            lastFailure = max(lastFailure ?? date, date)
            backAt = nil
        }

        /// Failures up to this time belong to something that is over.
        mutating func forget(until date: Date) {
            failingSince = lastFailure.flatMap { $0 > date ? $0 : nil }
            lastSuccess = max(lastSuccess ?? date, date)
            backAt = nil
        }
    }

    private enum Link {
        case present
        /// It is not known yet whether this is an outage.
        case lost(Date)
        /// Wi-Fi was switched off, or there was no network before.
        case absent
    }

    var connection = Checks(), websites = Checks()
    private var link = Link.present
    /// Start of the outage that is going on.
    private var start: Date?
    /// A website has loaded since launch or wake. Who was never online has not lost anything.
    private var wasOnline = false
    private let config: ConnectionWatchConfig

    var isOpen: Bool { start != nil }
    /// The first failure of any kind that no success has followed yet.
    var failingSince: Date? { [connection.failingSince, websites.failingSince].compactMap { $0 }.min() }

    init(config: ConnectionWatchConfig = Configuration.connectionWatch) { self.config = config }

    /// This also ends a series of lost pings: some networks begin to block them.
    mutating func websiteLoaded(at date: Date) {
        wasOnline = true
        websites.worked(at: date)
        if let start, let back = connection.backAt, back >= start { return }
        connection.forget(until: date)
    }

    mutating func linkLost(at date: Date) {
        if case .present = link { link = .lost(date) }
    }

    mutating func movedToAnotherNetwork() { link = .present }

    /// What failed before the sleep is no sign of an outage now. One that is open stays open until
    /// the internet works again.
    mutating func wake() {
        wasOnline = false
        guard !isOpen else { return }
        self = OutageLog(config: config)
    }

    /// - Parameters:
    ///   - works: the answer of the rule that the alerts follow, see `AlertPolicy.internetWorks`.
    ///   - radioReadAt: time of the newest Wi-Fi reading that this answer is based on.
    ///   - isNoticed: see `AlertPolicy.hasNoticedOutage`. Such an outage counts even if the Mac was
    ///     never online, because the alert leads to the history.
    mutating func update(works: Bool?, isOffline: Bool, location: FaultLocation, radioReadAt: Date?, isNoticed: Bool,
                         at date: Date) -> [HistoryEvent] {
        let counts = wasOnline || isNoticed
        if isOffline { linkLost(at: date) }
        switch link {
        case .lost(let lostAt) where !isOffline:
            // Back on the same network. Short outages count too.
            link = .present
            return open(at: lostAt, lostLink: true, .offline, counts: counts)
        case .lost(let lostAt) where works == false && location == .offline:
            // An older reading may not show yet that the radio was switched off.
            guard date.timeIntervalSince(lostAt) >= config.linkLossHold, radioReadAt.map({ $0 > lostAt }) ?? true else { return [] }
            return open(at: lostAt, lostLink: true, location, counts: counts)
        case .lost where works == nil && location == .offline:
            link = .absent
            return []
        case .absent where !isOffline:
            link = .present
        case .present, .lost, .absent:
            break
        }
        // The radio may have been read before the link came back. Then nothing is known yet.
        guard !isOffline, location != .offline, let works else { return [] }
        return works ? close(at: date) : open(at: date, lostLink: false, location, counts: counts)
    }

    private mutating func open(at date: Date, lostLink: Bool, _ location: FaultLocation, counts: Bool) -> [HistoryEvent] {
        // Without a link nothing works, so the first success of any kind is the end of it.
        if lostLink { connection.failed(at: date); websites.failed(at: date) }
        guard counts, !isOpen else { return [] }
        let first = failingSince ?? date
        start = first
        return [.outageStarted(at: first, location: location)]
    }

    private mutating func close(at date: Date) -> [HistoryEvent] {
        guard let start else { return [] }
        // An answered ping is the end only if no website failed after it.
        let pings = connection.backAt.flatMap { back in websites.lastFailure.map { $0 < back } ?? true ? back : nil }
        let end = [pings, websites.backAt].compactMap { $0 }.filter { $0 >= start }.min() ?? date
        self.start = nil
        connection.forget(until: end)
        websites.forget(until: end)
        return [.outageEnded(at: end)]
    }
}
