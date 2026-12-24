import Foundation
import Testing
@testable import Beacon

/// The app without its windows: the real scheduler, health trackers and watch on a simulated clock
/// and network, connected the way `AppDelegate` connects them. Times are seconds since the launch.
private final class Day {
    private final class Conditions { var network = ProbeSimulation.Network() }

    let probes: ProbeSimulation
    private let conditions = Conditions()
    private var watch = ConnectionWatch()
    private var identity: Identity
    private var loginPage: Bool?

    var network: ProbeSimulation.Network {
        get { conditions.network }
        set { conditions.network = newValue }
    }
    var radio = WiFiLinkState.joined
    var rssi = -60
    var name: String? = "Example Network"
    var bssid = "02:00:00:00:00:01"

    private(set) var points: [HistoryPoint] = []
    private(set) var events: [HistoryEvent] = []
    private(set) var alerts: [(at: TimeInterval, alert: BeaconAlert)] = []
    /// Every change of the diagnosis. `unknown` in between is not noted.
    private(set) var places: [(at: TimeInterval, place: FaultLocation)] = []
    /// Send time of each answered ping, and the time at which any other check got an answer.
    private var answers: [TimeInterval] = []

    static let launch = Date(timeIntervalSince1970: 1_800_000_000)
    static let home = Identity(iface: "en0", type: NetType.wifi, network: "Example Network", bssid: "02:00:00:00:00:01",
                               router: "192.0.2.1", rssi: nil, noise: nil, txRate: nil, channel: nil,
                               localRouter: LocalRouter(interface: "en0", address: "192.0.2.1"))
    static let offline = Identity(iface: nil, type: NetType.offline, network: nil, bssid: nil, router: nil, rssi: nil,
                                  noise: nil, txRate: nil, channel: nil)
    static let dead = ProbeSimulation.Network(pings: .silent, websites: .silent, https: .silent)

    init(onBattery: Bool = false, identity: Identity = Day.home, radio: WiFiLinkState = .joined,
         network: ProbeSimulation.Network = .init()) {
        let conditions = conditions
        conditions.network = network
        probes = ProbeSimulation(onBattery: onBattery) { _ in conditions.network }
        self.identity = identity
        self.radio = radio
        probes.offline = identity.type == NetType.offline
        probes.received = { [unowned self] in receive($0) }
        probes.woke = { [unowned self] in wake($0) }
        keep(watch.networkChanged(to: identity, at: Day.launch))
    }

    private var now: TimeInterval { probes.now }
    private func date(_ time: TimeInterval) -> Date { Day.launch.addingTimeInterval(time) }

    // MARK: What the app does

    private func wake(_ jobs: Set<WakeJob>) {
        if jobs.contains(.wifi) { readRadio() }
        if jobs.contains(.tick) { update() }
    }

    func readRadio() {
        let sample = WiFiSample(at: date(now), interface: "en0", ssid: name, bssid: bssid, rssi: rssi, noise: -92, txRateMbps: 780)
        keep(watch.add(WiFiReading(at: date(now), state: radio, sample: radio == .joined ? sample : nil)))
    }

    private func update() {
        keep(watch.update(identity: identity, internet: probes.health.report(now: now),
                          router: probes.localHealth.report(now: now), loginPage: loginPage,
                          allowed: Set(BeaconAlert.Kind.allCases), at: date(now)))
        if let place = watch.diagnosis?.location, place != .unknown, place != places.last?.place { places.append((now, place)) }
    }

    private func receive(_ event: LiveProbes.Event) {
        switch event {
        case .wan(_, _, let started, .reply, _): answers.append(started)
        case .fallback(_, .some): answers.append(now)
        case .websites(let checks) where checks.status(for: .ipv4) == .reachable: answers.append(now)
        default: break
        }
        switch event {
        case .wan(_, let slot, let started, let outcome, let gatewayMs):
            keep(watch.ping("ipv4-\(slot)", LiveProbes.verdict(outcome, gatewayMs: gatewayMs), started: date(started), at: date(now)))
        case .fallback(_, let ms): keep(watch.fallback(ms, at: date(now)))
        case .websites(let checks): keep(watch.websites(checks, started: date(probes.websitesStarted ?? now), at: date(now)))
        case .portal(let page): loginPage = page == .portal
        case .router, .wanFamily: break
        }
    }

    private func keep(_ output: ConnectionWatch.Output) {
        points += output.points
        events += output.events
        alerts += output.alerts.map { (now, $0) }
    }

    // MARK: What happens

    func play(for duration: TimeInterval) { probes.run(until: now + duration) }
    func play(until end: TimeInterval) { probes.run(until: end) }

    func move(to new: Identity) {
        let changed = !new.sameNetwork(as: identity)
        identity = new
        guard changed else { return }
        probes.offline = new.type == NetType.offline
        loginPage = nil
        probes.restart()
        keep(watch.networkChanged(to: new, at: date(now)))
        update()
    }

    func loseLink(radio: WiFiLinkState = .notJoined) {
        self.radio = radio
        network = ProbeSimulation.Network(pings: .refused, websites: .refused, https: .refused, router: .refused)
        move(to: Day.offline)
        readRadio()
    }

    func joinAgain(_ identity: Identity = Day.home) {
        radio = .joined
        network = .init()
        name = identity.network
        move(to: identity)
        readRadio()
    }

    func sleep(for duration: TimeInterval) {
        keep(watch.sleep())
        probes.sleep(until: now + duration)
        watch.wake()
        probes.restart()
    }

    func speedTest(for duration: TimeInterval) {
        for isRunning in [true, false] {
            watch.speedTest(isRunning: isRunning, at: date(now))
            probes.paused = isRunning
            probes.epoch += 1
            if isRunning { play(for: duration) }
        }
    }

    func roam(to bssid: String) {
        keep(watch.add(RoamEvent(at: date(now), ssid: "Example Network", fromBSSID: self.bssid, toBSSID: bssid)))
        self.bssid = bssid
        var next = identity
        next.bssid = bssid
        move(to: next)
    }

    func quit() { keep(watch.finish()) }

    // MARK: What came out

    /// "10:02 outage" with minutes and seconds since the launch.
    var alertLog: [String] {
        alerts.map { "\(Int($0.at) / 60):\(String(format: "%02d", Int($0.at) % 60)) \($0.alert.kind)" }
    }
    var alertKinds: [BeaconAlert.Kind] { alerts.map(\.alert.kind) }

    /// The outages with seconds since the launch.
    var outages: [(start: TimeInterval, end: TimeInterval?, location: FaultLocation)] {
        var found: [(start: TimeInterval, end: TimeInterval?, location: FaultLocation)] = []
        for event in events {
            switch event {
            case .outageStarted(let at, let location): found.append((at.timeIntervalSince(Day.launch), nil, location))
            case .outageEnded(let at): found[found.count - 1].end = at.timeIntervalSince(Day.launch)
            case .roam, .networkChanged: break
            }
        }
        return found
    }

    /// Points that begin in this time.
    func points(_ times: Range<TimeInterval>) -> [HistoryPoint] {
        points.filter { times.contains($0.at.timeIntervalSince(Day.launch)) }
    }

    /// Start of the first round of pings from this time on.
    func round(from time: TimeInterval) -> TimeInterval? { probes.rounds.first { $0 >= time } }
    func answer(from time: TimeInterval) -> TimeInterval? { answers.filter { $0 >= time }.min() }

    /// Whether these are the outages. Dates cannot hold a time exactly.
    func hasOutages(_ expected: (start: TimeInterval?, end: TimeInterval?, location: FaultLocation)...) -> Bool {
        func same(_ a: TimeInterval?, _ b: TimeInterval?) -> Bool {
            guard let a, let b else { return a == nil && b == nil }
            return abs(a - b) < 0.001
        }
        return outages.count == expected.count && zip(outages, expected).allSatisfy {
            same($0.start, $1.start) && same($0.end, $1.end) && $0.location == $1.location
        }
    }
}

private let minute: TimeInterval = 60

@Suite struct ConnectionWatchTests {

    @Test(arguments: [false, true]) func anOrdinaryHourIsAPlainLine(onBattery: Bool) throws {
        let day = Day(onBattery: onBattery)
        day.play(for: 60 * minute)
        day.quit()
        #expect(day.events == [] && day.alertLog == [])
        // One point for each 15 seconds, also with slow probing.
        #expect(day.points.count == 240)
        #expect(zip(day.points, day.points.dropFirst()).allSatisfy { $1.at.timeIntervalSince($0.at) == 15 })
        #expect(day.points.allSatisfy { $0.latencyMs == 20 && $0.loss == 0 && $0.rssi == -60 && $0.txRateMbps == 780 })
        #expect(day.points.dropFirst().allSatisfy { $0.health == 100 })
        #expect(day.places.map(\.place) == [FaultLocation.none])
    }

    @Test(arguments: [false, true]) func anOutageHasItsRealStartAndEnd(onBattery: Bool) throws {
        let day = Day(onBattery: onBattery)
        day.play(until: 10 * minute)
        day.network = Day.dead
        day.play(until: 12 * minute)
        day.network = .init()
        day.play(until: 30 * minute)
        // From the first lost ping to the first answered one. Both are known only later.
        let start = try #require(day.round(from: 600)), end = try #require(day.answer(from: 720))
        #expect(day.hasOutages((start, end, .internet)), "\(day.outages)")
        #expect(start < 611 && end < 731)
        #expect(day.points(660..<705).count == 3)
        #expect(day.points(660..<705).allSatisfy { $0.health == 0 && $0.loss == 1 && $0.latencyMs == nil && $0.rssi == -60 })
        #expect(day.points(900..<1800).allSatisfy { $0.health == 100 && $0.loss == 0 })
        #expect(day.alertKinds == [.outage, .recovery])
        #expect(day.alerts.last?.alert.body.contains("2 minutes") == true)
        #expect(day.places.map(\.place) == [.none, .internet, .none])
    }

    @Test func aShortOutageCountsWithoutAnAlert() throws {
        let day = Day()
        day.play(until: 10 * minute)
        day.network = Day.dead
        // Until the outage is confirmed.
        while day.outages.isEmpty, day.probes.now < 11 * minute { day.play(for: 1) }
        let end = day.probes.now
        day.network = .init()
        day.play(until: 20 * minute)
        #expect(day.hasOutages((day.round(from: 600), day.answer(from: end), .internet)), "\(day.outages)")
        #expect(day.alertLog == [])
    }

    @Test func namesThatFailAreAnOutageAlthoughPingsAnswer() throws {
        let day = Day()
        day.play(until: 10 * minute)
        day.network.namesResolve = false
        day.play(until: 15 * minute)
        day.network.namesResolve = true
        day.play(until: 25 * minute)
        // The first round of website checks that failed, and the first one that loaded.
        let start = try #require(day.probes.websiteRounds.first { $0 >= 600 })
        let end = try #require(day.probes.websiteRounds.first { $0 >= 900 })
        #expect(day.hasOutages((start, end, .dns)), "\(day.outages)")
        #expect(day.points(630..<900).allSatisfy { $0.health == 0 && $0.loss == 0 && $0.latencyMs == 20 })
        #expect(day.alertKinds == [.outage, .recovery])
    }

    @Test func websitesThatHangDateTheOutageFromTheirStart() throws {
        let day = Day()
        day.play(until: 10 * minute)
        day.network.websites = .silent
        day.play(until: 12 * minute)
        let failed = try #require(day.probes.websiteRounds.first { $0 >= 601 })
        try #require(day.outages.count == 1)
        // Two seconds until the second site starts, and eight until it gives up.
        #expect(abs(day.outages[0].start - (failed - 10)) < 0.01)
    }

    @Test func aLostLinkIsAnOutage() throws {
        let day = Day()
        day.play(until: 10 * minute)
        day.loseLink()
        day.play(until: 12 * minute)
        day.joinAgain()
        day.play(until: 20 * minute)
        #expect(day.hasOutages((600, day.answer(from: 720), .offline)), "\(day.outages)")
        #expect(day.points(615..<720).count == 7)
        #expect(day.points(615..<720).allSatisfy { $0.health == 0 && $0.loss == 1 && $0.rssi == nil })
        #expect(day.alertKinds == [.outage, .recovery])
        #expect(day.alerts.first?.alert.title == "No network connection")
        #expect(day.places.map(\.place).contains(.offline))
    }

    @Test(arguments: [3.0, 8]) func aLinkThatIsBackAtOnceIsAShortOutage(length: TimeInterval) throws {
        let day = Day()
        day.play(until: 10 * minute)
        day.loseLink()
        day.play(for: length)
        day.joinAgain()
        day.play(until: 20 * minute)
        #expect(day.hasOutages((600, day.answer(from: 600 + length), .offline)), "\(day.outages)")
        #expect(day.alertLog == [])
    }

    /// The radio and the link are read at different moments, so either can be the first.
    @Test(arguments: [0.0, 2, 4]) func wiFiSwitchedOffIsNoOutage(delay: TimeInterval) {
        let day = Day()
        day.play(until: 10 * minute)
        day.loseLink(radio: delay == 0 ? .off : .notJoined)
        day.play(for: delay)
        day.radio = .off
        day.readRadio()
        day.play(until: 20 * minute)
        #expect(day.places.last?.place == .offline)
        #expect(day.points(615..<1200).count == 0)
        day.joinAgain()
        day.play(until: 30 * minute)
        #expect(day.events == [] && day.alertLog == [])
        #expect(day.points(1260..<1800).allSatisfy { $0.health == 100 && $0.loss == 0 })
    }

    @Test func aRoamIsNotANewNetwork() throws {
        let day = Day()
        day.play(until: 10 * minute)
        day.network.pings = .silent
        day.play(for: 4)
        day.roam(to: "02:00:00:00:00:02")
        day.network.pings = .works
        day.play(until: 20 * minute)
        try #require(day.events.count == 1)
        guard case .roam(let roam) = day.events[0] else { Issue.record("\(day.events)"); return }
        #expect(roam.toBSSID == "02:00:00:00:00:02")
        let loss = day.points(600..<630).compactMap(\.loss).max() ?? 0
        #expect(loss > 0.1 && loss < 0.6)
        #expect(day.points(570..<700).allSatisfy { $0.health != nil })
        #expect(day.alertLog == [])
        #expect(!day.places.map(\.place).contains(.offline))
    }

    @Test func aNetworkThatBlocksPingsHasLatencyAndNoLoss() throws {
        let day = Day(network: .init(pings: .silent))
        day.play(until: 20 * minute)
        #expect(day.events == [] && day.alertLog == [])
        #expect(day.points(60..<1185).allSatisfy { $0.latencyMs == 60 && $0.loss == nil && $0.health == 100 })
        day.network = Day.dead
        day.play(until: 25 * minute)
        day.network = .init(pings: .silent)
        day.play(until: 30 * minute)
        try #require(day.outages.count == 1)
        #expect((1190...1210).contains(day.outages[0].start))
        #expect((1500...1512).contains(try #require(day.outages[0].end)))
        #expect(day.points(1260..<1485).allSatisfy { $0.latencyMs == nil && $0.loss == 1 && $0.health == 0 })
    }

    @Test(arguments: [2.0, 8]) func anotherNetworkIsAChangeAndNoOutage(gap: TimeInterval) {
        var other = Day.home
        other.network = "Other Example"
        other.bssid = "02:00:00:00:00:09"
        let day = Day()
        day.play(until: 10 * minute)
        day.loseLink()
        day.play(for: gap)
        day.joinAgain(other)
        day.play(until: 20 * minute)
        #expect(day.events == [.networkChanged(at: Day.launch.addingTimeInterval(600 + gap), name: "Other Example")])
        #expect(day.alertLog == [])
        // Without Location access macOS gives no name, and then none is invented.
        var unnamed = Day.home
        unnamed.network = PortName.wifi; unnamed.bssid = nil; unnamed.router = "198.51.100.1"
        day.move(to: unnamed)
        #expect(day.events.last == .networkChanged(at: Day.launch.addingTimeInterval(1200), name: nil))
    }

    @Test func sleepInAnOutageDoesNotEndIt() throws {
        let day = Day()
        day.play(until: 10 * minute)
        day.network = Day.dead
        day.play(until: 12 * minute)
        day.sleep(for: 60 * minute)
        day.network = .init()
        day.play(for: 10 * minute)
        #expect(day.hasOutages((day.round(from: 600), day.answer(from: 72 * minute), .internet)), "\(day.outages)")
        #expect(day.points(12 * minute..<72 * minute - 15).count == 0)
        #expect(day.alertKinds == [.outage, .recovery])
        #expect(day.alerts.last?.alert.body.contains("at least") == true)
    }

    @Test func sleepIsNoOutage() {
        let day = Day()
        day.play(until: 10 * minute)
        // The last pings before the sleep are never answered, and Wi-Fi needs a while afterwards.
        day.network = Day.dead
        day.play(for: 2)
        day.sleep(for: 60 * minute)
        day.loseLink()
        day.play(for: 40)
        day.joinAgain()
        day.play(for: 10 * minute)
        #expect(day.events == [] && day.alertLog == [])
        #expect(day.points.allSatisfy { ($0.loss ?? 0) == 0 && ($0.health ?? 100) == 100 })
    }

    @Test func aSpeedTestIsNotCounted() throws {
        let day = Day()
        day.play(until: 10 * minute)
        day.rssi = -82
        day.play(for: 200)
        let place = day.places.last?.place
        day.speedTest(for: 40)
        #expect(day.places.last?.place == place)
        // The signal is still read, but nothing else is measured.
        #expect(day.points(810..<825).allSatisfy { $0.latencyMs == nil && $0.loss == nil && $0.health == nil && $0.rssi == -82 })
        #expect(day.alertLog == [])
        day.play(for: 10 * minute)
        #expect(day.alertKinds == [.weakWiFi])
        // Five minutes of weak signal, and the 40 seconds of the test on top.
        #expect((938...952).contains(try #require(day.alerts.first).at))
        #expect(day.events == [])
    }

    @Test func aSpeedTestDoesNotEndAnOutage() throws {
        let day = Day()
        day.play(until: 10 * minute)
        day.network = Day.dead
        day.play(until: 11 * minute)
        day.speedTest(for: 20)
        day.play(until: 13 * minute)
        day.network = .init()
        day.play(until: 20 * minute)
        #expect(day.hasOutages((day.round(from: 600), day.answer(from: 780), .internet)), "\(day.outages)")
    }

    @Test func aStartWithoutANetworkIsNoOutage() {
        let day = Day(identity: Day.offline, radio: .notJoined, network: .init(pings: .refused, websites: .refused, https: .refused))
        day.play(for: 10 * minute)
        #expect(day.points.count == 0)
        #expect(day.places.last?.place == .offline)
        day.joinAgain()
        day.play(for: 10 * minute)
        #expect(day.events == [] && day.alertLog == [])
        #expect(day.places.last?.place == FaultLocation.none)
    }

    @Test func aLoginPageBeforeTheFirstWebsiteIsNoOutage() {
        let page = ProbeSimulation.Network(pings: .silent, websites: .refused, https: .refused, portal: .portal)
        let day = Day(network: page)
        day.play(for: 5 * minute)
        #expect(day.places.last?.place == .loginPage)
        #expect(day.alertKinds == [.outage])
        day.network = .init()
        day.play(for: 10 * minute)
        #expect(day.events == [])
        #expect(day.alertKinds == [.outage, .recovery])
    }

    // MARK: Dates of an outage

    @Test func theFirstPingAfterAnOutageIsNotItsEndIfWebsitesStillFail() throws {
        let day = Day()
        day.play(until: 10 * minute)
        day.network = Day.dead
        day.play(until: 12 * minute)
        day.network = .init(namesResolve: false)
        day.play(until: 13 * minute)
        day.network = .init()
        day.play(until: 20 * minute)
        let loaded = day.probes.websiteRounds.first { $0 >= 780 }
        #expect(day.hasOutages((day.round(from: 600), loaded, .internet)), "\(day.outages)")
    }

    @Test func aSecondOutageDoesNotBeginInTheFirst() throws {
        let day = Day()
        day.play(until: 10 * minute)
        for start in [600.0, 780] {
            day.play(until: start)
            day.network = Day.dead
            day.play(until: start + 60)
            day.network = .init()
        }
        day.play(until: 20 * minute)
        #expect(day.hasOutages((day.round(from: 600), day.answer(from: 660), .internet),
                               (day.round(from: 780), day.answer(from: 840), .internet)), "\(day.outages)")
    }
}
