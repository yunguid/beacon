import Foundation
import Testing
@testable import Beacon

/// Runs the real scheduler, router session, health trackers and wake schedule on a simulated clock
/// and network, connected the way the app connects them. Hours of probing take milliseconds.
final class ProbeSimulation {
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
        /// Without this, IPv6 has no route. With it, IPv6 works and IPv4 has none.
        var onlyIPv6 = false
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
    /// `cause` is the result that brought the change, or nil if a poll noticed it.
    private(set) var troubleChanges: [(at: TimeInterval, trouble: Bool, cause: String?)] = []
    private(set) var wakes: [TimeInterval] = []
    /// The wakes that the schedule meant for the probes.
    private(set) var probeWakes: [TimeInterval] = []
    /// Called after every wake and every result.
    var observe: (ProbeSimulation) -> Void = { _ in }
    /// Called after the health trackers got a result, and after the probes of a wake.
    var received: (LiveProbes.Event) -> Void = { _ in }
    var woke: (Set<WakeJob>) -> Void = { _ in }
    var paused = false
    /// Ends `run` early, once a test has seen what it waits for.
    var stopped = false

    private let activity: ActivityConfig
    private let lateness: Double
    private let session = LocalProbeSession(jitter: { 0 })
    private let router = LocalRouter(interface: "en0", address: "192.0.2.1")
    private var schedule: WakeSchedule
    private var lastResult: String?
    private var running: [(at: TimeInterval, finish: () -> Void)] = []
    /// How long the job that runs now takes on the simulated clock.
    private var duration: TimeInterval = 0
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
            guard network.pings != .refused, network.onlyIPv6 == host.contains(":") else { return .lost }
            guard network.pings == .works, !network.lostHosts.contains(host) else {
                takes(Double(timeoutMs) / 1000); return .lost
            }
            takes(network.pingMs / 1000)
            return .reply(.init(ms: network.pingMs, hops: 12))
        }, website: { [unowned self] _, family in
            let network = network(now)
            guard family == (network.onlyIPv6 ? .ipv6 : .ipv4) else { return .init(outcome: .failed(Latency.noIPv6RouteReason), seconds: 0) }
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
        }, fallback: { [unowned self] family in
            fallbacks.append(now)
            let network = network(now)
            guard network.onlyIPv6 == (family == .ipv6) else { return nil }
            switch network.https {
            case .works: takes(0.1); return 60
            case .refused: return nil
            case .silent: takes(config.httpTimeout); return nil
            }
        }, local: { [unowned self] router, epoch, interval in
            session.poll(router, epoch: epoch, interval: interval, now: now) { method, _ in
                switch network(now).router {
                case .works: takes(0.003); return method == .icmp ? .reply(.init(ms: 3, hops: nil)) : .lost
                case .refused: return .lost
                case .silent: takes(Double(config.localTimeoutMs) / 1000); return .lost
                }
            }
        })
        probes = LiveProbes(transport: transport, clock: { [unowned self] in now }, worker: { [unowned self] job in
            duration = 0
            let finish = job()
            running.append((now + duration, finish))
        }, concurrently: { $0() })
        probes.receive = { [unowned self] _, event in receive(event) }
        probes.troubleChanged = { [unowned self] in
            if troubleChanges.last?.trouble != probes.trouble { troubleChanges.append((now, probes.trouble, lastResult)) }
            levelMayHaveChanged()
        }
        levelMayHaveChanged()
    }

    private func takes(_ seconds: TimeInterval) { duration = max(duration, seconds) }

    private func levelMayHaveChanged() {
        level = .current(menuOpen: false, trouble: probes.trouble, lasting: probes.troubleIsLasting, onBattery: onBattery)
        schedule.intervals = activity[level]
        health.probeInterval = activity[level].probe
        localHealth.probeInterval = activity[level].probe
    }

    private func receive(_ event: LiveProbes.Event) {
        let interval = activity[level].probe
        lastResult = String(String(describing: event).prefix { $0 != "(" })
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
        received(event)
    }

    var websitesStarted: TimeInterval? { probes.websitesStarted }

    /// What the app does after a change of network and after sleep.
    func restart() {
        epoch += 1
        health.reset(); health.settle(at: now)
        localHealth.reset(); localHealth.settle(at: now)
    }

    /// Time in which nothing runs.
    func sleep(until end: TimeInterval) { now = end }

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
                let jobs = schedule.wake(at: now)
                if jobs.contains(.probe) { probeWakes.append(now) }
                lastResult = nil
                probes.poll(identity: identity, epoch: epoch, paused: paused, interval: activity[level].probe, now: now)
                woke(jobs)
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

/// One at a time, like every suite that uses the simulation: it keeps a core busy, and other tests
/// measure real time.
@Suite(.serialized) struct ProbeRhythmTests {
    private typealias Network = ProbeSimulation.Network

    @Test(arguments: [0, 0.5, 1]) func aHealthyNetworkOnBatteryIsProbedSlowlyAndNeedsNoFallback(lateness: Double) throws {
        let simulation = ProbeSimulation(onBattery: true, lateness: lateness) { _ in Network() }
        var reports: [HealthReport?] = [], routerReports: [HealthReport?] = []
        var latencyReadings: Set<Int> = [], websitesAreFresh: Set<Bool> = []
        simulation.observe = {
            guard $0.now > 20 else { return }
            reports.append($0.health.report(now: $0.now)); routerReports.append($0.localHealth.report(now: $0.now))
            latencyReadings.insert($0.health.latencyReadings(now: $0.now).count)
            websitesAreFresh.insert($0.health.hasFreshWebCheck(now: $0.now))
        }
        simulation.run(until: 660)

        #expect(simulation.fallbacks.isEmpty)
        #expect(simulation.troubleChanges.map(\.trouble) == [true, false])
        #expect(try #require(simulation.troubleChanges.last).at < 20)
        #expect(gaps(simulation.rounds).allSatisfy { (9...11.1).contains($0) })
        #expect(gaps(simulation.routerReplies).allSatisfy { (9...11.1).contains($0) })
        #expect(gaps(simulation.websiteRounds).allSatisfy { (18...22.1).contains($0) })
        #expect(reports.allSatisfy { $0?.score == 100 && $0?.internetReachable == true })
        #expect(routerReports.allSatisfy { $0?.score == 100 })
        #expect(latencyReadings == [Configuration.monitoring.displayLatencyReadings] && websitesAreFresh == [true])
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

    /// The schedule runs the probes a little early where that saves a wake. `LiveProbes` must then
    /// agree that they are due, or the round would wait for the wake after it.
    @Test func everyWakeForTheProbesStartsARound() {
        for change in stride(from: 60.0, to: 75, by: 0.7) {
            let simulation = ProbeSimulation(onBattery: true) { _ in Network() }
            simulation.run(until: change)
            simulation.onBattery = false
            simulation.run(until: change + 40)
            simulation.onBattery = true
            simulation.run(until: change + 100)
            let planned = simulation.probeWakes.filter { $0 > 20 && $0 < change + 99 }
            #expect(planned.count > 18 && simulation.rounds.filter { $0 > 20 && $0 < change + 99 } == planned, "at \(change)")
        }
    }

    /// The router's delay is needed to recognize replies that never left the building. Equipment
    /// next to the Mac can answer a ping before the router does, so the last reading must hold.
    @Test func theRoutersDelayIsKnownUntilItIsMeasuredAgain() {
        for change in stride(from: 60.0, to: 72, by: 0.4) {
            let simulation = ProbeSimulation(onBattery: true, lateness: 1) { _ in
                var network = Network()
                network.pingMs = 1
                return network
            }
            simulation.run(until: change)
            simulation.onBattery = false
            simulation.run(until: change + 10)
            #expect(simulation.repliesWithoutGateway.allSatisfy { $0 < 1 }, "at \(change)")
        }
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
        // It lasts until the outage has left the score as well.
        #expect((300...319).contains(started) && (655...675).contains(ended))
        #expect(gaps(simulation.websiteRounds.filter { $0 < 600 }, after: started).allSatisfy { $0 < 14 })
        #expect(!simulation.showsOutage)
    }

    /// The longest time until the score is back at 90 after an outage of this length. No website check
    /// may notice a short one beyond the router. The router itself brings full speed sooner, because
    /// it has less time to answer.
    @Test(arguments: [(6.0, false), (6.0, true), (120.0, true)])
    func theScoreRecoversAsFastOnBatteryAsOnPower(length: TimeInterval, atTheRouter: Bool) throws {
        func recovery(onBattery: Bool, activity: ActivityConfig = Configuration.activity) -> TimeInterval {
            stride(from: 200.0, to: 221, by: 3.5).map { start in
                let end = start + length
                let simulation = ProbeSimulation(onBattery: onBattery, activity: activity) { now in
                    var network = Network()
                    if (start..<end).contains(now) { network = Outage.packetsVanish.network(true); if atTheRouter { network.router = .silent } }
                    return network
                }
                var lastBad = end
                simulation.observe = {
                    guard $0.now > end else { return }
                    for report in [$0.health.report(now: $0.now), $0.localHealth.report(now: $0.now)] {
                        if let score = report?.score, score < 90 { lastBad = $0.now }
                    }
                }
                simulation.run(until: end + 90)
                return lastBad - end
            }.max()!
        }
        let before = recovery(onBattery: false, activity: original)
        #expect((40...70).contains(before))
        #expect(recovery(onBattery: true) <= before + 12)
    }

    /// Slow replies ask for full speed for a minute. Their end must ask for it again, or the slow
    /// replies would stay in the score for three times as long.
    @Test func theScoreRecoversFromALongSlowPhaseAsFastOnBatteryAsOnPower() {
        func recovery(onBattery: Bool) -> TimeInterval {
            stride(from: 320.0, to: 341, by: 3.5).map { end in
                let simulation = ProbeSimulation(onBattery: onBattery) { now in
                    var network = Network()
                    if (200..<end).contains(now) { network.pingMs = 700 }
                    return network
                }
                var lastBad = end
                simulation.observe = { if $0.now > end, let score = $0.health.report(now: $0.now)?.score, score < 90 { lastBad = $0.now } }
                simulation.run(until: end + 90)
                return lastBad - end
            }.max()!
        }
        let power = recovery(onBattery: false)
        #expect((10...25).contains(power))
        #expect(recovery(onBattery: true) <= power + 12)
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
        // It is known after eight seconds. By then two newer rounds have come in on power, and none on battery.
        #expect(abs(before - battery) <= 12, "\(before)% before, \(battery)% on battery")
    }

    /// One ping in 25 is lost, never two in the same round. The score must rest on that number at any pace.
    @Test func steadyLossIsReportedInFullAtEveryInterval() {
        func reported(onBattery: Bool, activity: ActivityConfig = Configuration.activity) -> Double {
            let simulation = ProbeSimulation(onBattery: onBattery, activity: activity) { now in
                var network = Network()
                let round = Int(now / 3) * 7
                network.lostHosts = Set(Latency.icmpTargets.enumerated().filter { (round + $0.offset * 5) % 25 == 0 }.map(\.element))
                return network
            }
            var time: TimeInterval = 0, lost = 0.0, last: (at: TimeInterval, loss: Double)?
            simulation.observe = {
                guard $0.now > 120 else { return }
                if let last { time += $0.now - last.at; lost += last.loss * ($0.now - last.at) }
                last = $0.health.report(now: $0.now).map { [now = $0.now] in (now, $0.loss) }
            }
            simulation.run(until: 1500)
            return lost / time
        }
        let before = reported(onBattery: false, activity: original), battery = reported(onBattery: true)
        // Less than 0.04 even at full speed: a lost ping is only known after eight seconds.
        #expect((0.025...0.04).contains(before))
        #expect(abs(battery - before) < 0.2 * before, "\(before) before, \(battery) on battery")
    }

    @Test func extraWaitingDoesNotAgeResultsButOtherGapsDo() {
        func ages(_ times: [TimeInterval], intervals: [TimeInterval], now: TimeInterval) -> [TimeInterval] {
            ProbeAge.ages(of: times.enumerated().map { .init(at: $1, interval: intervals[$0]) }, now: now, interval: intervals.last!, usual: 3)
        }
        #expect(ages([0, 3, 6], intervals: [3, 3, 3], now: 7) == [7, 4, 1])
        #expect(ages([0, 10, 20], intervals: [10, 10, 10], now: 21) == [7, 4, 1])
        // The time since the last probe stops counting until the next one is overdue.
        #expect(ages([0, 10, 20], intervals: [10, 10, 10], now: 30) == [9, 6, 3])
        #expect(ages([0, 10, 20], intervals: [10, 10, 10], now: 40) == [19, 16, 13])
        // A pause counts in full.
        #expect(ages([0, 40], intervals: [10, 10], now: 41) == [34, 1])
        // Slow probing had already spaced the first two results when the pace changed.
        #expect(ages([0, 10, 13], intervals: [10, 3, 3], now: 14) == [7, 4, 1])
        #expect(ages([], intervals: [3], now: 5).isEmpty)
    }

    private enum Source: CaseIterable {
        case ping, pingNextToABlockedTarget, https, router

        /// Loss in the health report after twenty answers and a failure at one pace, and after one
        /// more wait if there is one.
        func loss(interval: TimeInterval, thenWaiting wait: TimeInterval? = nil) -> Double? {
            report(interval: interval, thenWaiting: wait) { $0 < 20 ? 20 : nil }?.loss
        }

        /// The health report after 21 rounds with these delays. nil is a lost ping.
        func report(interval: TimeInterval, thenWaiting wait: TimeInterval? = nil, delay: (Int) -> Double?) -> HealthReport? {
            var live = LiveHealthTracker(), local = LocalHealthTracker()
            live.probeInterval = interval; local.probeInterval = interval
            for round in 0...20 {
                let at = Double(round) * interval, ms = delay(round)
                switch self {
                case .router: local.record(ms.map { .reply(.init(ms: $0, hops: nil)) } ?? .lost, at: at)
                case .https: live.recordFallback(ms, at: at)
                case .ping, .pingNextToABlockedTarget:
                    live.recordTarget(slot: 0, verdict: ms.map { .wan($0) } ?? .noReply, started: at, at: at)
                    if self != .ping { live.recordTarget(slot: 1, verdict: .noReply, started: at, at: at) }
                }
            }
            if let wait { live.probeInterval = wait; local.probeInterval = wait }
            let now = 20 * interval + (wait ?? 0)
            return self == .router ? local.report(now: now) : live.transportReport(now: now)
        }
    }

    @Test(arguments: ProbeRhythmTests.sources) func everyResultWeighsTheSameAtEveryInterval(index: Int) throws {
        let source = Source.allCases[index]
        let fast = try #require(source.loss(interval: 3)), slow = try #require(source.loss(interval: 10))
        #expect((0.1...0.2).contains(fast))
        #expect(abs(fast - slow) < 0.001, "\(source): \(fast) and \(slow)")
        // A long wait changes nothing either: the answers before the failure do not get older with it.
        for interval in [3.0, 10] {
            #expect(abs(try #require(source.loss(interval: interval, thenWaiting: 10)) - fast) < 0.005, "\(source) after \(interval)")
        }
    }
    private static let sources = Array(Source.allCases.indices)

    /// Delay that wanders at random moves √(10/3) times as far in ten seconds as in three.
    @Test(arguments: ProbeRhythmTests.sources) func aChangeOfDelayCountsForLessAfterALongerWait(index: Int) throws {
        func jitter(_ interval: TimeInterval) -> Double? {
            Source.allCases[index].report(interval: interval) { $0 % 2 == 0 ? 20 : 120 }?.jitterMs
        }
        #expect(abs(try #require(jitter(3)) - 100) < 0.001)
        #expect(abs(try #require(jitter(10)) - 100 * 0.3.squareRoot()) < 0.001)
    }

    /// Delay that swings between 20 and 220 ms every half minute moves by 60 ms in three seconds and by
    /// 170 ms in ten. Traffic of others on the same line does that.
    @Test func delayThatMovesSlowlyIsNoJitterAtAnyInterval() {
        for onBattery in [false, true] {
            let simulation = ProbeSimulation(onBattery: onBattery) { now in
                var network = Network()
                network.pingMs = 120 + 100 * sin(2 * .pi * now / 30.39)
                return network
            }
            var lowest = 100, warned = false
            simulation.observe = {
                guard $0.now > 120 else { return }
                lowest = min(lowest, $0.health.report(now: $0.now)?.score ?? 0)
                warned = warned || $0.warnings.labels(now: $0.now).contains("network jitter")
            }
            simulation.run(until: 1500)
            #expect(lowest >= 95 && !warned, "battery \(onBattery): \(lowest)%")
        }
    }

    /// The first change is too slow for a warning on battery, but it brings full speed, and that shows the jitter.
    @Test func realJitterStillBringsAWarningOnBattery() throws {
        let simulation = ProbeSimulation(onBattery: true) { now in
            var network = Network()
            if now >= 300, Int(now / 3) % 2 == 0 { network.pingMs = 170 }
            return network
        }
        simulation.observe = { if $0.warnings.labels(now: $0.now).contains("network jitter") { $0.stopped = true } }
        simulation.run(until: 330)
        #expect(simulation.stopped && simulation.now > 300)
    }

    @Test func theSameChangeOfDelayIsAWarningOnlyAfterAShortWait() {
        func warns(_ first: TimeInterval, _ second: TimeInterval) -> Bool {
            var warnings = RecentTrouble()
            warnings.record(.wan(20), target: "a", label: "network", at: 0, interval: first)
            warnings.record(.wan(170), target: "a", label: "network", at: first, interval: second)
            return warnings.labels(now: first) == ["network jitter"]
        }
        #expect(warns(3, 3) && !warns(10, 10))
        // The pace changed between the two replies, so the wait was planned at the slower one.
        #expect(!warns(10, 3) && !warns(3, 10))
    }

    @Test func aResetKeepsTheProbeInterval() {
        var live = LiveHealthTracker(), local = LocalHealthTracker()
        live.probeInterval = 10; local.probeInterval = 10
        live.reset(); local.reset()
        #expect(live.probeInterval == 10 && local.probeInterval == 10)
    }

    @Test func aWarningLastsUntilTheNextReplyCanRenewIt() {
        var warnings = RecentTrouble()
        warnings.record(.wan(700), target: "a", label: "network", at: 0, interval: 10)
        #expect(warnings.labels(now: 16.9) == ["network latency"] && warnings.labels(now: 17).isEmpty)
        warnings.record(.wan(700), target: "a", label: "network", at: 20, interval: 3)
        #expect(warnings.labels(now: 29.9) == ["network latency"] && warnings.labels(now: 30).isEmpty)
    }

    // MARK: - Trouble

    /// `LiveProbes` does not depend on the caller to shorten the interval.
    @Test func troubleMeansFullSpeedWhateverIntervalIsAskedFor() throws {
        var activity = ActivityConfig()
        activity.trouble.probe = activity.onBattery.probe
        let simulation = ProbeSimulation(onBattery: true, activity: activity) { now in
            now < 300 ? Network() : Outage.connectionsFail.network(true)
        }
        simulation.run(until: 360)
        try #require(simulation.troubleChanges.map(\.trouble) == [true, false, true])
        let started = simulation.troubleChanges[2].at
        #expect(simulation.rounds.filter { $0 >= started }.count > 15)
        #expect(gaps(simulation.rounds, after: started).allSatisfy { $0 < 4 })
        #expect(gaps(simulation.routerReplies, after: started).allSatisfy { $0 < 4 })
    }

    /// Waiting for the next wake would cost up to five more seconds.
    @Test(arguments: 0..<6) func everySignBringsFullSpeedTogetherWithItsResult(sign: Int) throws {
        let simulation = ProbeSimulation(onBattery: true) { now in
            var network = Network()
            if sign == 5 { network.pings = .silent }
            guard now >= 300 else { return network }
            switch sign {
            case 0: network.lostHosts = [Latency.icmpTargets[0]]
            case 1: network.pingMs = 700
            case 2: network.router = .refused
            case 3: network.websites = .refused
            case 4: network.portal = .portal
            default: network.https = .refused
            }
            return network
        }
        simulation.run(until: 330)
        let start = try #require(simulation.troubleChanges.first { $0.at >= 300 })
        #expect(start.trouble && start.cause == ["wan", "wan", "router", "websites", "portal", "fallback"][sign])
        #expect(simulation.wakes.contains { $0 > start.at && $0 < start.at + 1.2 })
    }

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

    /// Some networks block only Apple's check page, and some have only IPv6. Both work well.
    @Test(arguments: [false, true], [false, true]) func aNetworkThatOnlyLacksOneThingIsProbedSlowly(onlyIPv6: Bool, onBattery: Bool) throws {
        let simulation = ProbeSimulation(onBattery: onBattery) { _ in
            var network = Network()
            if onlyIPv6 { network.onlyIPv6 = true } else { network.portal = .portal }
            return network
        }
        var limited: Set<Bool> = []
        simulation.observe = { if $0.now > 30 { limited.insert($0.health.report(now: $0.now)?.ipv4Unavailable ?? false) } }
        simulation.run(until: 660)
        #expect(simulation.troubleChanges.map(\.trouble) == [true, false])
        #expect(try #require(simulation.troubleChanges.last).at < 90)
        #expect(simulation.wakes.filter { $0 >= 90 }.count <= 10 * (onBattery ? 12 : 20))
        // The menu must go on saying that IPv4 does not work.
        #expect(limited == [onlyIPv6])
    }

    /// A real login page keeps every website from loading.
    @Test func aLoginPageIsMeasuredAtFullSpeedForAsLongAsItLasts() throws {
        let simulation = ProbeSimulation(onBattery: true) { now in
            (300..<900).contains(now) ? Outage.loginPage.network(true) : Network()
        }
        simulation.run(until: 1200)
        try #require(simulation.troubleChanges.map(\.trouble) == [true, false, true, false])
        #expect(simulation.troubleChanges[2].at < 325 && simulation.troubleChanges[3].at > 900)
    }

    /// An outage can last all night. The probes stay at full speed, and everything else slows down.
    @Test(arguments: [false, true]) func aLongOutageCostsNoMoreWakesThanAHealthyNetworkOnPower(onBattery: Bool) {
        let simulation = ProbeSimulation(onBattery: onBattery) { now in
            now >= 300 ? Outage.connectionsFail.network(true) : Network()
        }
        // Once per wake is enough, and after every result it would take minutes on a slow Mac.
        var outageHidden: [TimeInterval] = []
        simulation.woke = { [unowned simulation] _ in
            if simulation.now > 340, !simulation.showsOutage { outageHidden.append(simulation.now) }
        }
        func wakesPerMinute(from start: TimeInterval) -> Double {
            Double(simulation.wakes.filter { $0 >= start }.count) / (simulation.now - start) * 60
        }
        simulation.run(until: 900)
        #expect(wakesPerMinute(from: 340) > 50)
        simulation.run(until: 2000)
        #expect(wakesPerMinute(from: 960) <= 20)
        #expect(gaps(simulation.rounds, after: 340).allSatisfy { $0 < 4.5 })
        #expect(outageHidden.isEmpty)
        // The next network has nothing to do with it.
        simulation.restart()
        simulation.run(until: 2060)
        #expect(wakesPerMinute(from: 2001) > 50)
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

    @Test func aNewNetworkIsNotJudgedByTheOldOne() throws {
        // Pings worked on the old network. The new one blocks them, which is not a fault.
        let simulation = ProbeSimulation(onBattery: true) { now in
            var network = Network()
            if now >= 300 { network.pings = .silent }
            return network
        }
        simulation.run(until: 300)
        simulation.epoch = 2
        simulation.run(until: 400)
        try #require(simulation.troubleChanges.map(\.trouble) == [true, false, true, false])
        #expect(simulation.troubleChanges[3].at < 325)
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

    /// At a slow pace the lost pings would stay in the score for three times as long. No website check
    /// may have seen a short interruption, but it takes most pings of one round.
    @Test func anInterruptionIsMeasuredUntilItHasLeftTheScore() {
        func signs(lost: Int, apart: TimeInterval = 0) -> TroubleSigns {
            var signs = TroubleSigns()
            for target in Latency.icmpTargets { signs.answered(target, ms: 20, at: 100) }
            for (index, target) in Latency.icmpTargets.prefix(lost).enumerated() { signs.failed(target, at: 110 + Double(index) * apart) }
            return signs
        }
        #expect(signs(lost: 3).present(at: 169) && !signs(lost: 3).present(at: 171))
        #expect(!signs(lost: 2).present(at: 126))
        // Three lost pings of three rounds are loss, and not an interruption.
        #expect(!signs(lost: 3, apart: 3).present(at: 132))
        var websites = TroubleSigns()
        websites.websites(ipv4: .unreachable, ipv6: .unreachable, at: 100)
        websites.websites(ipv4: .reachable, ipv6: .unreachable, at: 103)
        #expect(websites.present(at: 159) && !websites.webAccessInDoubt(at: 104) && !websites.present(at: 161))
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

    @Test func theEndOfALongSlowPhaseCountsOnceInTenMinutes() {
        var signs = TroubleSigns()
        /// Slow replies for this long and then a normal one. True if that asks for full speed 20 s later.
        func ends(from start: TimeInterval, lasting length: TimeInterval) -> Bool {
            for at in stride(from: start, to: start + length, by: 10) { signs.answered("a", ms: 700, at: at) }
            signs.answered("a", ms: 20, at: start + length)
            return signs.present(at: start + length + 20) && !signs.present(at: start + length + 31)
        }
        #expect(!ends(from: 0, lasting: 20))
        #expect(ends(from: 100, lasting: 200))
        #expect(!ends(from: 400, lasting: 200))
        #expect(ends(from: 700, lasting: 200))
    }

    @Test func unmeasuredWebsitesNeitherStartNorEndTrouble() {
        var signs = TroubleSigns()
        signs.websites(ipv4: .unknown, ipv6: .unknown, at: 0)
        #expect(!signs.present(at: 0))
        signs.websites(ipv4: .unreachable, ipv6: .unknown, at: 10)
        signs.websites(ipv4: .unknown, ipv6: .unknown, at: 20)
        #expect(signs.webAccessInDoubt(at: 21))
        // Without new evidence the old failure expires, as it does in the health report.
        #expect(!signs.webAccessInDoubt(at: 41))
        signs.websites(ipv4: .unreachable, ipv6: .unreachable, at: 50)
        signs.websites(ipv4: .reachable, ipv6: .unreachable, at: 53)
        #expect(!signs.webAccessInDoubt(at: 53))
    }

    @Test(arguments: [false, true]) func aNetworkThatOnlyLacksOneThingCountsForAMinute(onlyIPv6: Bool) {
        var signs = TroubleSigns()
        func check(lacks: Bool, at now: TimeInterval) {
            if onlyIPv6 { signs.websites(ipv4: lacks ? .unreachable : .reachable, ipv6: .reachable, at: now) }
            else { signs.portal(lacks ? .portal : .internet, at: now) }
        }
        for at in stride(from: 0.0, to: 300, by: 10) {
            check(lacks: true, at: at)
            #expect(signs.webAccessInDoubt(at: at + 1) == (at < 60) && signs.present(at: at + 1) == (at < 60), "at \(at)")
        }
        // It counts again after a minute without it, and for as long as nothing loads.
        check(lacks: false, at: 300); check(lacks: true, at: 360)
        #expect(signs.webAccessInDoubt(at: 361))
        for at in stride(from: 370.0, to: 600, by: 10) {
            check(lacks: true, at: at)
            signs.websites(ipv4: .unreachable, ipv6: .unreachable, at: at)
            #expect(signs.webAccessInDoubt(at: at + 1), "at \(at)")
        }
    }

    @Test func routerLaneSpacingStaysPositiveOnBattery() {
        var now: TimeInterval = 0
        var localCalls: [TimeInterval] = []
        let router = LocalRouter(interface: "en0", address: "192.0.2.1")
        let identity = Identity(iface: "en0", type: NetType.wifi, network: "Example Network", bssid: nil,
                                router: router.address, rssi: nil, noise: nil, txRate: nil, channel: nil,
                                localRouter: router)
        let transport = LiveProbes.Transport(
            ping: { _, _ in .reply(.init(ms: 20, hops: 12)) },
            website: { _, _ in .init(outcome: .ok, seconds: 0.1) },
            portal: { .internet },
            fallback: { _ in 60 },
            local: { _, _, _ in
                localCalls.append(now)
                return .init(method: .icmp, outcome: .reply(.init(ms: 3, hops: nil)))
            }
        )
        let probes = LiveProbes(transport: transport, clock: { now }, worker: { let finish = $0(); finish() }, concurrently: { $0() })
        probes.poll(identity: identity, epoch: 1, paused: false, interval: 10, now: now)
        // Advance past calibration so `trouble` is false and battery pace (10s) applies.
        now = 20
        probes.poll(identity: identity, epoch: 1, paused: false, interval: 10, now: now)
        #expect(!probes.trouble)
        // Polls inside localConfirmationInterval * (1 - earlyShare) = 0.85s must not fire the router lane.
        for t in [20.1, 20.5, 20.8] {
            now = t
            probes.poll(identity: identity, epoch: 1, paused: false, interval: 10, now: now)
        }
        #expect(localCalls == [0, 20])
        now = 20.86
        probes.poll(identity: identity, epoch: 1, paused: false, interval: 10, now: now)
        #expect(localCalls == [0, 20, 20.86])
        // On power (pace = 3s), slack scales to the router lane instead of compressing it by 45%.
        now = 21.46
        probes.poll(identity: identity, epoch: 1, paused: false, interval: 3, now: now)
        #expect(localCalls == [0, 20, 20.86])
    }

    @Test func freshGatewayRTTSurvivesSingleLostOrUnmeasuredRouterProbe() {
        var now: TimeInterval = 0
        var routerOutcome: Latency.PingOutcome = .reply(.init(ms: 4, hops: nil))
        var wanGateways: [Double?] = []
        let router = LocalRouter(interface: "en0", address: "192.0.2.1")
        let identity = Identity(iface: "en0", type: NetType.wifi, network: "Example Network", bssid: nil,
                                router: router.address, rssi: nil, noise: nil, txRate: nil, channel: nil,
                                localRouter: router)
        let transport = LiveProbes.Transport(
            ping: { _, _ in .reply(.init(ms: 20, hops: 12)) },
            website: { _, _ in .init(outcome: .ok, seconds: 0.1) },
            portal: { .internet },
            fallback: { _ in 60 },
            local: { _, _, _ in .init(method: .icmp, outcome: routerOutcome) }
        )
        let probes = LiveProbes(transport: transport, clock: { now }, worker: { let finish = $0(); finish() }, concurrently: { $0() })
        probes.receive = { _, event in
            if case .wan(_, _, _, _, let gwMs) = event { wanGateways.append(gwMs) }
        }
        probes.poll(identity: identity, epoch: 1, paused: false, interval: 3, now: now)
        #expect(!wanGateways.isEmpty && wanGateways.allSatisfy { $0 == 4 })
        wanGateways.removeAll()
        now = 3
        routerOutcome = .lost
        probes.poll(identity: identity, epoch: 1, paused: false, interval: 3, now: now)
        #expect(!wanGateways.isEmpty && wanGateways.allSatisfy { $0 == 4 })
        wanGateways.removeAll()
        now = 6
        routerOutcome = .unmeasured("busy")
        probes.poll(identity: identity, epoch: 1, paused: false, interval: 3, now: now)
        #expect(!wanGateways.isEmpty && wanGateways.allSatisfy { $0 == 4 })
        // Once gatewayFreshFor (10s) elapses without a fresh reply, gateway RTT expires naturally.
        wanGateways.removeAll()
        now = 12
        routerOutcome = .lost
        probes.poll(identity: identity, epoch: 1, paused: false, interval: 3, now: now)
        #expect(!wanGateways.isEmpty && wanGateways.allSatisfy { $0 == nil })
    }
}
