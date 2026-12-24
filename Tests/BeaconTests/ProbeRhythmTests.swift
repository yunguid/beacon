import Foundation
import Testing
@testable import Beacon

/// Runs the real scheduler, router session, health trackers and wake schedule on a simulated clock
/// and network, connected the way the app connects them. Hours of probing take milliseconds.
private final class ProbeSimulation {
    enum Answer { case works, silent, refused }
    /// What the network does at one moment.
    struct Network {
        var pings = Answer.works
        var websites = Answer.works
        var https = Answer.works
        var router = Answer.works
        var portal = Latency.Captive.internet
        var namesResolve = true
        var pingMs = 20.0
        /// Hosts whose ping is lost now although the others answer.
        var lostHosts: Set<String> = []
    }

    let network: (TimeInterval) -> Network
    private(set) var now: TimeInterval = 0
    var onBattery: Bool { didSet { levelMayHaveChanged() } }
    var offline = false
    var epoch = 1

    private(set) var health = LiveHealthTracker()
    private(set) var localHealth = LocalHealthTracker()
    private(set) var warnings = RecentTrouble()
    private(set) var level = ActivityLevel.normal
    private(set) var rounds: [TimeInterval] = []
    private(set) var routerReplies: [TimeInterval] = []
    private(set) var websiteRounds: [TimeInterval] = []
    private(set) var fallbacks: [TimeInterval] = []
    private(set) var repliesWithoutGateway: [TimeInterval] = []
    private(set) var troubleChanges: [(at: TimeInterval, trouble: Bool)] = []
    private(set) var wakes: [TimeInterval] = []
    /// Called after every wake and every result.
    var observe: (ProbeSimulation) -> Void = { _ in }
    /// Ends `run` early, once a test has seen what it waits for.
    var stopped = false

    private let activity: ActivityConfig
    private let lateness: Double
    private let session = LocalProbeSession(jitter: { 0 })
    private let router = LocalRouter(interface: "en0", address: "192.0.2.1")
    private var schedule: WakeSchedule
    private var running: [(at: TimeInterval, finish: () -> Void)] = []
    /// How long the job that runs now takes on the simulated clock. Website checks set it from
    /// their own threads.
    private let duration = Locked<TimeInterval>(0)
    private var probes: LiveProbes!
    var trouble: Bool { probes.trouble }

    /// `lateness` is the part of the timer leeway that macOS uses.
    init(onBattery: Bool, activity: ActivityConfig = Configuration.activity, lateness: Double = 0.5,
         network: @escaping (TimeInterval) -> Network) {
        self.onBattery = onBattery
        self.activity = activity
        self.lateness = lateness
        self.network = network
        schedule = WakeSchedule(intervals: activity[.normal])
        let config = Configuration.monitoring
        let transport = LiveProbes.Transport(ping: { [unowned self] host, timeoutMs in
            let network = network(now)
            guard network.pings != .refused else { return .lost }
            guard network.pings == .works, !network.lostHosts.contains(host) else {
                takes(Double(timeoutMs) / 1000); return .lost
            }
            takes(network.pingMs / 1000)
            return .reply(.init(ms: network.pingMs, hops: 12))
        }, website: { [unowned self] _, family in
            let network = network(now)
            guard family == .ipv4 else { return .init(outcome: .failed(Latency.noIPv6RouteReason), seconds: 0) }
            guard network.namesResolve else { return .init(outcome: .failed("unresolved"), seconds: 0, unresolved: true) }
            switch network.websites {
            case .works: takes(0.2); return .init(outcome: .ok, seconds: 0.2)
            case .refused: return .init(outcome: .failed("refused"), seconds: 0)
            case .silent:
                // The second site starts after the head start of the first.
                takes(config.websiteHeadStart + config.websiteTimeout)
                return .init(outcome: .failed("timeout"), seconds: config.websiteTimeout)
            }
        }, portal: { [unowned self] in
            let network = network(now)
            guard network.websites == .silent else { return network.portal }
            takes(config.captiveTimeout)
            return .unknown
        }, fallback: { [unowned self] _ in
            fallbacks.append(now)
            switch network(now).https {
            case .works: takes(0.1); return 60
            case .refused: return nil
            case .silent: takes(config.httpTimeout); return nil
            }
        }, local: { [unowned self] router, epoch, interval in
            session.poll(router, epoch: epoch, interval: interval, now: now) { method, _ in
                switch network(now).router {
                case .works: return method == .icmp ? .reply(.init(ms: 3, hops: nil)) : .lost
                case .refused: return .lost
                case .silent: takes(Double(config.localTimeoutMs) / 1000); return .lost
                }
            }
        })
        probes = LiveProbes(transport: transport, clock: { [unowned self] in now }, worker: { [unowned self] job in
            duration.set(0)
            let finish = job()
            running.append((now + duration.value, finish))
        })
        probes.receive = { [unowned self] _, event in receive(event) }
        probes.troubleChanged = { [unowned self] trouble in
            troubleChanges.append((now, trouble))
            levelMayHaveChanged()
        }
        levelMayHaveChanged()
    }

    private func takes(_ seconds: TimeInterval) { duration.mutate { $0 = max($0, seconds) } }

    private func levelMayHaveChanged() {
        level = .current(menuOpen: false, trouble: probes.trouble, onBattery: onBattery)
        schedule.intervals = activity[level]
        health.probeInterval = activity[level].probe
        localHealth.probeInterval = activity[level].probe
    }

    private func receive(_ event: LiveProbes.Event) {
        let interval = activity[level].probe
        switch event {
        case .wanFamily(let family):
            health.selectWANFamily(family); warnings = RecentTrouble()
        case .wan(_, let slot, let started, let outcome, let gatewayMs):
            let verdict = LiveProbes.verdict(outcome, gatewayMs: gatewayMs)
            health.recordTarget(slot: slot, verdict: verdict, started: started, at: now)
            warnings.record(verdict, target: "wan-\(slot)", label: "network", at: now, interval: interval)
            if rounds.last.map({ $0 < started }) ?? true { rounds.append(started) }
            if gatewayMs == nil, case .reply = outcome { repliesWithoutGateway.append(now) }
        case .router(let result):
            localHealth.record(result.outcome, method: result.method, at: now)
            if case .reply = result.outcome { routerReplies.append(now) }
        case .websites(let checks):
            websiteRounds.append(now)
            health.recordIPWeb(checks, at: now)
        case .portal(let portal):
            health.recordPortal(portal == .portal, at: now)
        case .fallback(_, let ms):
            health.recordFallback(ms, at: now)
        }
    }

    func run(until end: TimeInterval) {
        let identity = Identity(iface: offline ? nil : "en0", type: offline ? NetType.offline : NetType.wifi, network: nil,
                                bssid: nil, router: nil, rssi: nil, noise: nil, txRate: nil, channel: nil,
                                localRouter: offline ? nil : router)
        while !stopped {
            let next = schedule.nextWake(after: now)
            let wake = next + (next - now) * Configuration.wake.leewayShare * lateness
            if let first = running.indices.min(by: { running[$0].at < running[$1].at }), running[first].at <= wake {
                guard running[first].at <= end else { break }
                let job = running.remove(at: first)
                now = max(now, job.at)
                job.finish()
            } else {
                guard wake <= end else { break }
                now = wake
                wakes.append(now)
                _ = schedule.wake(at: now)
                probes.poll(identity: identity, epoch: epoch, paused: false, interval: activity[level].probe, now: now)
            }
            observe(self)
        }
        if !stopped { now = end }
    }

    /// An outage as the menu shows it.
    var showsOutage: Bool {
        guard let report = health.report(now: now) else { return false }
        return !report.internetReachable || report.ipv4Unavailable
    }
}

private func gaps(_ times: [TimeInterval], after start: TimeInterval = 60) -> [TimeInterval] {
    let late = times.filter { $0 >= start }
    return zip(late, late.dropFirst()).map { $1 - $0 }
}

@Suite struct ProbeRhythmTests {
    private typealias Network = ProbeSimulation.Network

    @Test(arguments: [0, 0.5, 1]) func aHealthyNetworkOnBatteryIsProbedSlowlyAndNeedsNoFallback(lateness: Double) throws {
        let simulation = ProbeSimulation(onBattery: true, lateness: lateness) { _ in Network() }
        var reports: [HealthReport?] = [], routerReports: [HealthReport?] = []
        simulation.observe = {
            guard $0.now > 20 else { return }
            reports.append($0.health.report(now: $0.now)); routerReports.append($0.localHealth.report(now: $0.now))
        }
        simulation.run(until: 660)

        #expect(simulation.fallbacks.isEmpty)
        #expect(simulation.troubleChanges.map(\.trouble) == [true, false])
        #expect(try #require(simulation.troubleChanges.last).at < 20)
        #expect(gaps(simulation.rounds).allSatisfy { (9...11.1).contains($0) })
        #expect(gaps(simulation.routerReplies).allSatisfy { (9...11.1).contains($0) })
        #expect(gaps(simulation.websiteRounds).allSatisfy { (18...22.1).contains($0) })
        // The router's own delay is needed to recognize replies that never left the building.
        #expect(simulation.repliesWithoutGateway.allSatisfy { $0 < 1 })
        #expect(reports.allSatisfy { $0?.score == 100 && $0?.internetReachable == true })
        #expect(routerReports.allSatisfy { $0?.score == 100 })
        #expect(simulation.wakes.filter { $0 >= 60 }.count <= 10 * 12)
    }

    @Test func onPowerProbesKeepTheirPaceWithFewerWakes() {
        let simulation = ProbeSimulation(onBattery: false) { _ in Network() }
        simulation.run(until: 660)
        #expect(simulation.fallbacks.isEmpty)
        #expect(gaps(simulation.rounds).allSatisfy { (2.5...3.4).contains($0) })
        #expect(gaps(simulation.websiteRounds).allSatisfy { (14...17).contains($0) })
        #expect(simulation.wakes.filter { $0 >= 60 }.count <= 10 * 20)
    }

    // MARK: - Outages

    /// Seconds until the menu shows an outage that starts at `start`.
    private func delay(onBattery: Bool, activity: ActivityConfig = Configuration.activity, start: TimeInterval,
                       network: @escaping (TimeInterval) -> Network) -> TimeInterval? {
        let simulation = ProbeSimulation(onBattery: onBattery, activity: activity, network: network)
        simulation.observe = { if $0.now >= start, $0.showsOutage { $0.stopped = true } }
        simulation.run(until: start + 90)
        return simulation.stopped ? simulation.now - start : nil
    }

    /// The longest delay over many moments within the probe rhythm. nil if one was missed.
    private func worstDelay(onBattery: Bool, activity: ActivityConfig = Configuration.activity,
                            network: @escaping (_ failed: Bool) -> Network) -> TimeInterval? {
        var worst: TimeInterval = 0
        for start in stride(from: 60.0, to: 82, by: 2.3) {
            guard let delay = delay(onBattery: onBattery, activity: activity, start: start,
                                    network: { network($0 >= start) }) else { return nil }
            worst = max(worst, delay)
        }
        return worst
    }

    /// The original app: probes every three seconds, driven by a one-second tick.
    private var original: ActivityConfig {
        var config = ActivityConfig()
        config.normal = config.trouble
        return config
    }

    private enum Outage: CaseIterable {
        case packetsVanish, connectionsFail, loginPage, namesDoNotResolve, vanishWherePingsAreBlocked, failWherePingsAreBlocked

        func network(_ failed: Bool) -> Network {
            var network = Network()
            if [.vanishWherePingsAreBlocked, .failWherePingsAreBlocked].contains(self) { network.pings = .silent }
            guard failed else { return network }
            switch self {
            case .packetsVanish, .vanishWherePingsAreBlocked:
                network.pings = .silent; network.websites = .silent; network.https = .silent
            case .connectionsFail:
                network.pings = .refused; network.websites = .refused; network.https = .refused
            case .failWherePingsAreBlocked:
                network.websites = .refused; network.https = .refused
            case .loginPage:
                network.pings = .silent; network.websites = .refused; network.https = .refused; network.portal = .portal
            case .namesDoNotResolve:
                network.namesResolve = false; network.https = .refused
            }
            return network
        }
    }

    @Test(arguments: ProbeRhythmTests.outages) func slowProbingNoticesAnOutageAtMostOneSlowIntervalLater(index: Int) throws {
        let outage = Outage.allCases[index]
        let reference = try #require(worstDelay(onBattery: false, activity: original, network: outage.network))
        let normal = try #require(worstDelay(onBattery: false, network: outage.network))
        let battery = try #require(worstDelay(onBattery: true, network: outage.network))
        let slowest = Configuration.activity[.onBattery].probe * (1 + Configuration.wake.leewayShare)
        #expect(battery <= reference + slowest, "\(outage): \(reference) s before, \(battery) s now")
        // On power only the tick is slower, and trouble brings it back.
        #expect(normal <= reference + Configuration.activity[.normal].tick, "\(outage): \(reference) s before, \(normal) s now")
    }
    private static let outages = Array(Outage.allCases.indices)

    @Test func aFaultIsMeasuredAtFullSpeedUntilItEnds() throws {
        let simulation = ProbeSimulation(onBattery: true) { now in
            (300..<600).contains(now) ? Outage.packetsVanish.network(true) : Network()
        }
        simulation.run(until: 900)
        // Calibration, then one uninterrupted run at full speed.
        #expect(simulation.troubleChanges.map(\.trouble) == [true, false, true, false])
        let started = simulation.troubleChanges[2].at, ended = simulation.troubleChanges[3].at
        #expect((300...319).contains(started) && (600...640).contains(ended))
        #expect(gaps(simulation.websiteRounds.filter { $0 < 600 }, after: started).allSatisfy { $0 < 14 })
        #expect(!simulation.showsOutage)
    }

    @Test func theScoreRecoversAsFastOnBatteryAsOnPower() throws {
        func recovery(onBattery: Bool, activity: ActivityConfig = Configuration.activity) -> TimeInterval {
            let simulation = ProbeSimulation(onBattery: onBattery, activity: activity) { now in
                (300..<420).contains(now) ? Outage.packetsVanish.network(true) : Network()
            }
            var lastBad: TimeInterval = 0
            simulation.observe = { if let score = $0.health.report(now: $0.now)?.score, score < 90 { lastBad = $0.now } }
            simulation.run(until: 900)
            return lastBad - 420
        }
        let before = recovery(onBattery: false, activity: original)
        #expect((40...70).contains(before))
        #expect(recovery(onBattery: true) <= before + 12)
    }

    // MARK: - Health at a slower rhythm

    /// One lost ping of one target, then a healthy network again.
    @Test func oneLostPingCostsAboutTheSameScoreAtEveryInterval() {
        func lowest(onBattery: Bool, activity: ActivityConfig = Configuration.activity) -> Int {
            let simulation = ProbeSimulation(onBattery: onBattery, activity: activity) { now in
                var network = Network()
                // Long enough for exactly one round at any interval and phase.
                if (300..<310.5).contains(now), onBattery || now < 303.2 { network.lostHosts = [Latency.icmpTargets[1]] }
                return network
            }
            var lowest = 100
            simulation.observe = { lowest = min(lowest, $0.health.report(now: $0.now)?.score ?? 100) }
            simulation.run(until: 600)
            return lowest
        }
        let before = lowest(onBattery: false, activity: original)
        let battery = lowest(onBattery: true)
        #expect((70...95).contains(before))
        #expect(abs(before - battery) <= 8, "\(before)% before, \(battery)% on battery")
    }

    @Test func extraWaitingDoesNotAgeResultsButOtherGapsDo() {
        func ages(_ times: [TimeInterval], intervals: [TimeInterval], failed: Set<Int> = [], now: TimeInterval) -> [TimeInterval] {
            ProbeAge.ages(of: times.enumerated().map { .init(at: $1, interval: intervals[$0], failed: failed.contains($0)) },
                          now: now, interval: intervals.last!, usual: 3)
        }
        #expect(ages([0, 3, 6], intervals: [3, 3, 3], now: 7) == [7, 4, 1])
        #expect(ages([0, 10, 20], intervals: [10, 10, 10], now: 21) == [7, 4, 1])
        // The time since the last probe stops counting until the next one is overdue.
        #expect(ages([0, 10, 20], intervals: [10, 10, 10], now: 30) == [9, 6, 3])
        #expect(ages([0, 10, 20], intervals: [10, 10, 10], now: 40) == [19, 16, 13])
        // A pause, and a failure, count in full.
        #expect(ages([0, 40], intervals: [10, 10], now: 41) == [34, 1])
        #expect(ages([0, 10, 20], intervals: [10, 10, 10], failed: [1], now: 21) == [7, 11, 1])
        // Slow probing had already spaced the first two results when the pace changed.
        #expect(ages([0, 10, 13], intervals: [10, 3, 3], now: 14) == [7, 4, 1])
        #expect(ages([], intervals: [3], now: 5).isEmpty)
    }

    // MARK: - Trouble

    @Test func aLostPingBringsFullSpeedAtOnceAndForAShortTime() throws {
        let simulation = ProbeSimulation(onBattery: true) { now in
            var network = Network()
            if (300..<310.5).contains(now) { network.lostHosts = [Latency.icmpTargets[0]] }
            return network
        }
        simulation.run(until: 600)
        try #require(simulation.troubleChanges.map(\.trouble) == [true, false, true, false])
        let lost = simulation.troubleChanges[2].at
        // The ping timeout is part of the existing rules; the next round follows the verdict at once.
        #expect((308...319).contains(lost))
        #expect(simulation.rounds.contains { $0 >= lost && $0 <= lost + 1 })
        #expect((14...17).contains(simulation.troubleChanges[3].at - lost))
    }

    @Test func blockedPingsAreNotTrouble() {
        // The whole network, or one target, has never answered.
        for hosts in [Set(Latency.icmpTargets), [Latency.icmpTargets[2]]] {
            let simulation = ProbeSimulation(onBattery: true) { _ in
                var network = Network()
                network.lostHosts = hosts
                return network
            }
            simulation.run(until: 660)
            #expect(simulation.troubleChanges.map(\.trouble) == [true, false])
            #expect(simulation.health.report(now: simulation.now)?.score == 100)
            let allBlocked = hosts.count > 1
            #expect(simulation.fallbacks.isEmpty != allBlocked)
            #expect(gaps(simulation.websiteRounds).allSatisfy { allBlocked ? $0 < 11.5 : $0 > 18 })
        }
    }

    /// A satellite link has the same bad latency all day. Full speed would only cost battery.
    @Test func aLinkThatIsAlwaysSlowStopsCountingAsTroubleButKeepsItsWarning() throws {
        let simulation = ProbeSimulation(onBattery: true) { _ in
            var network = Network()
            network.pingMs = 700
            return network
        }
        var withoutWarning: [TimeInterval] = []
        simulation.observe = { if $0.now > 5, !$0.warnings.labels(now: $0.now).contains("network latency") { withoutWarning.append($0.now) } }
        simulation.run(until: 660)
        #expect(simulation.troubleChanges.map(\.trouble) == [true, false])
        #expect((55...70).contains(try #require(simulation.troubleChanges.last).at))
        #expect(gaps(simulation.rounds, after: 120).allSatisfy { $0 > 9 })
        #expect(withoutWarning.isEmpty)
    }

    @Test func lossOnTheWholeLinkStaysTroubleForAsLongAsItLasts() throws {
        // Two of five targets lose every second round, for five minutes.
        let simulation = ProbeSimulation(onBattery: true) { now in
            var network = Network()
            if (300..<600).contains(now), Int(now / 5) % 2 == 0 { network.lostHosts = [Latency.icmpTargets[0], Latency.icmpTargets[3]] }
            return network
        }
        simulation.run(until: 900)
        try #require(simulation.troubleChanges.map(\.trouble) == [true, false, true, false])
        #expect(simulation.troubleChanges[2].at < 325 && simulation.troubleChanges[3].at > 600)
    }

    @Test func aMacWithoutANetworkIsNotInTrouble() {
        let simulation = ProbeSimulation(onBattery: true) { _ in Outage.connectionsFail.network(true) }
        simulation.offline = true
        simulation.run(until: 600)
        #expect(simulation.troubleChanges.isEmpty && simulation.level == .onBattery)
        // Joining a network starts a new epoch, and with it a fresh calibration at full speed.
        simulation.offline = false
        simulation.epoch = 2
        simulation.run(until: 606)
        #expect(simulation.level == .trouble)
    }

    @Test func signsNeedATargetThatUsedToAnswer() {
        var signs = TroubleSigns()
        #expect(!signs.present(at: 0))
        signs.failed("a", at: 0)
        #expect(!signs.present(at: 0))
        signs.answered("a", ms: 20, at: 10)
        #expect(!signs.present(at: 10))
        signs.failed("a", at: 20)
        #expect(signs.present(at: 34) && signs.webAccessInDoubt(at: 34))
        #expect(!signs.present(at: 35.1))
        // The last answer is now too old to call this a change.
        signs.failed("a", at: 71)
        #expect(!signs.present(at: 71))
    }

    @Test func oneFlakyTargetCountsForAMinuteAndTwoFailingTargetsAlways() {
        var signs = TroubleSigns()
        for at in stride(from: 0.0, to: 300, by: 10) {
            signs.answered("a", ms: 20, at: at); signs.answered("b", ms: 20, at: at)
            signs.failed("a", at: at + 5)
            #expect(signs.present(at: at + 6) == (at < 60), "at \(at)")
        }
        signs.failed("b", at: 300)
        #expect(signs.present(at: 301))
        // A quiet minute later one failure counts again.
        #expect(!signs.present(at: 330))
        signs.answered("a", ms: 20, at: 380)
        signs.failed("a", at: 381)
        #expect(signs.present(at: 382))
    }

    @Test func slowRepliesAskForFullSpeedButNotForMoreWebsiteChecks() {
        var signs = TroubleSigns()
        signs.answered("a", ms: 20, at: 0)
        signs.answered("a", ms: 600, at: 3)
        #expect(signs.present(at: 4) && !signs.webAccessInDoubt(at: 4))
    }

    @Test func unmeasuredWebsitesNeitherStartNorEndTrouble() {
        var signs = TroubleSigns()
        signs.websites(.unknown, at: 0)
        #expect(!signs.present(at: 0))
        signs.websites(.unreachable, at: 10)
        signs.websites(.unknown, at: 20)
        #expect(signs.present(at: 21))
        // Without new evidence the old failure expires, as it does in the health report.
        #expect(!signs.present(at: 41))
        signs.websites(.unreachable, at: 50)
        signs.websites(.reachable, at: 53)
        #expect(!signs.present(at: 53))
        signs.portal(.portal, at: 60)
        signs.portal(.unknown, at: 63)
        #expect(signs.present(at: 64))
        signs.portal(.internet, at: 66)
        #expect(!signs.present(at: 66))
    }
}
