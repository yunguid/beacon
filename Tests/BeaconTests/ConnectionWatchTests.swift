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
    private var lastRadio: WiFiLinkState?
    /// macOS answers no question about the radio.
    var radioIsSilent = false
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
    static let cable = Identity(iface: "en7", type: NetType.ethernet, network: "USB LAN", bssid: nil, router: "192.0.2.1",
                                rssi: nil, noise: nil, txRate: nil, channel: nil,
                                localRouter: LocalRouter(interface: "en7", address: "192.0.2.1"))
    static let vpn = Identity(iface: "utun4", type: NetType.vpn, network: "Example Network", bssid: "02:00:00:00:00:01",
                              router: "198.51.100.1", rssi: nil, noise: nil, txRate: nil, channel: nil, localRouter: home.localRouter)
    static let dead = ProbeSimulation.Network(pings: .silent, websites: .silent, https: .silent)
    static let loginPage = ProbeSimulation.Network(pings: .silent, websites: .refused, https: .refused, portal: .portal)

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
        guard !radioIsSilent else { return }
        let sample = WiFiSample(at: date(now), interface: "en0", ssid: name, bssid: bssid, rssi: rssi, noise: -92, txRateMbps: 780)
        keep(watch.add(WiFiReading(at: date(now), state: radio, sample: radio == .joined ? sample : nil)))
        if radio != lastRadio { lastRadio = radio; update() }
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

    /// The radio joins before the Mac has an address and with it a network.
    func joinAgain(_ identity: Identity = Day.home) {
        radio = .joined
        name = identity.network
        readRadio()
        network = .init()
        move(to: identity)
    }

    /// The first update after a wake still has the network from before the sleep.
    /// - Parameters:
    ///   - work: seconds in the middle in which the Mac works a little, without saying so.
    ///   - notices: the ones that macOS sends.
    func sleep(for duration: TimeInterval, work: TimeInterval = 0, notices: (sleep: Bool, wake: Bool) = (true, true)) {
        let end = now + duration
        if notices.sleep { keep(watch.sleep()) }
        if work > 0 {
            probes.sleep(until: now + duration / 2)
            play(for: work)
        }
        probes.sleep(until: end)
        if notices.wake {
            watch.wake()
            probes.restart()
            loginPage = nil
        }
        update()
    }

    func speedTest(for duration: TimeInterval, halfway: () -> Void = {}) {
        for isRunning in [true, false] {
            watch.speedTest(isRunning: isRunning, at: date(now))
            probes.paused = isRunning
            probes.epoch += 1
            guard isRunning else { return }
            play(for: duration / 2)
            halfway()
            play(for: duration / 2)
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
/// What a test is about begins here, after quiet minutes that calibrate everything.
private let start: TimeInterval = 4 * minute

@Suite(.serialized) struct ConnectionWatchTests {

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
        day.play(until: start)
        day.network = Day.dead
        day.play(until: start + 120)
        day.network = .init()
        day.play(until: start + 420)
        // From the first lost ping to the first answered one. Both are known only later.
        let first = try #require(day.round(from: start)), last = try #require(day.answer(from: start + 120))
        #expect(day.hasOutages((first, last, .internet)), "\(day.outages)")
        #expect(first < start + 11 && last < start + 131)
        #expect(day.points(start + 60..<start + 105).count == 3)
        #expect(day.points(start + 60..<start + 105).allSatisfy { $0.health == 0 && $0.loss == 1 && $0.latencyMs == nil && $0.rssi == -60 })
        #expect(day.points(start + 300..<start + 420).allSatisfy { $0.health == 100 && $0.loss == 0 })
        #expect(day.alertKinds == [.outage, .recovery])
        #expect(day.alerts.last?.alert.body.contains("2 minutes") == true)
        #expect(day.places.map(\.place) == [.none, .internet, .none])
    }

    @Test(arguments: [75.0, 165], [false, true]) func theNotificationHasTheLengthInTheHistory(length: TimeInterval, onBattery: Bool) throws {
        let day = Day(onBattery: onBattery)
        day.play(until: start)
        day.network = Day.dead
        day.play(until: start + length)
        day.network = .init()
        day.play(until: start + length + 60)
        let outage = try #require(day.outages.first), end = try #require(outage.end)
        let minutes = Int(((end - outage.start) / 60).rounded())
        #expect(day.alertKinds == [.outage, .recovery] && minutes > 0)
        #expect(day.alerts.last?.alert.body == "The internet works again. It was down for about \(minutes) minute\(minutes == 1 ? "" : "s").")
    }

    @Test func aShortOutageCountsWithoutAnAlert() throws {
        let day = Day()
        day.play(until: start)
        day.network = Day.dead
        // Until the outage is confirmed.
        while day.outages.isEmpty, day.probes.now < start + 60 { day.play(for: 1) }
        let end = day.probes.now
        day.network = .init()
        day.play(until: 20 * minute)
        #expect(day.hasOutages((day.round(from: start), day.answer(from: end), .internet)), "\(day.outages)")
        #expect(day.alertLog == [])
    }

    @Test func namesThatFailAreAnOutageAlthoughPingsAnswer() throws {
        let day = Day()
        day.play(until: start)
        day.network.namesResolve = false
        day.play(until: start + 120)
        day.network.namesResolve = true
        day.play(until: start + 180)
        // The first round of website checks that failed, and the first one that loaded.
        let failed = try #require(day.probes.websiteRounds.first { $0 >= start })
        let loaded = try #require(day.probes.websiteRounds.first { $0 >= start + 120 })
        #expect(day.hasOutages((failed, loaded, .dns)), "\(day.outages)")
        #expect(day.points(start + 30..<start + 120).allSatisfy { $0.health == 0 && $0.loss == 0 && $0.latencyMs == 20 })
        #expect(day.alertKinds == [.outage, .recovery])
    }

    @Test func websitesThatHangDateTheOutageFromTheirStart() throws {
        let day = Day()
        day.play(until: start)
        day.network.websites = .silent
        day.play(until: start + 60)
        let failed = try #require(day.probes.websiteRounds.first { $0 >= start + 1 })
        try #require(day.outages.count == 1)
        // Two seconds until the second site starts, and eight until it gives up.
        #expect(abs(day.outages[0].start - (failed - 10)) < 0.01)
    }

    @Test func aLostLinkIsAnOutage() throws {
        let day = Day()
        day.play(until: start)
        day.loseLink()
        day.play(until: start + 120)
        day.joinAgain()
        day.play(until: start + 180)
        #expect(day.hasOutages((start, day.answer(from: start + 120), .offline)), "\(day.outages)")
        #expect(day.points(start + 15..<start + 120).count == 7)
        #expect(day.points(start + 15..<start + 120).allSatisfy { $0.health == 0 && $0.loss == 1 && $0.rssi == nil })
        #expect(day.alertKinds == [.outage, .recovery])
        #expect(day.alerts.first?.alert.title == "No network connection")
        #expect(day.places.map(\.place).contains(.offline))
    }

    @Test(arguments: [3.0, 8]) func aLinkThatIsBackAtOnceIsAShortOutage(length: TimeInterval) throws {
        let day = Day()
        day.play(until: start)
        day.loseLink()
        day.play(for: length)
        day.joinAgain()
        day.play(until: start + 60)
        #expect(day.hasOutages((start, day.answer(from: start + length), .offline)), "\(day.outages)")
        #expect(day.alertLog == [])
    }

    /// The radio and the link are read at different moments, so either can be the first.
    @Test(arguments: [0.0, 2, 4]) func wiFiSwitchedOffIsNoOutage(delay: TimeInterval) {
        let day = Day()
        day.play(until: start)
        day.loseLink(radio: delay == 0 ? .off : .notJoined)
        day.play(for: delay)
        day.radio = .off
        day.readRadio()
        day.play(until: start + 300)
        #expect(day.places.last?.place == .offline)
        #expect(day.points(start + 15..<start + 300).count == 0)
        day.joinAgain()
        day.play(until: start + 480)
        #expect(day.events == [] && day.alertLog == [])
        #expect(day.points(start + 360..<start + 480).allSatisfy { $0.health == 100 && $0.loss == 0 })
    }

    @Test func aRadioThatDoesNotAnswerDelaysTheVerdict() {
        let day = Day()
        day.play(until: start)
        day.radioIsSilent = true
        day.loseLink()
        day.play(for: 20)
        #expect(day.events == [])
        day.radioIsSilent = false
        day.radio = .off
        day.play(for: 60)
        #expect(day.events == [])
    }

    /// The last reading was a weak signal. Then macOS does not answer for 20 minutes.
    @Test func anOldReadingIsNoWeakSignal() {
        let day = Day()
        day.play(until: start)
        day.rssi = -85
        day.play(for: 10)
        day.radioIsSilent = true
        day.play(for: 20 * minute)
        #expect(day.alertLog == [] && day.places.last?.place == FaultLocation.none)
        day.radioIsSilent = false
        day.play(for: 6 * minute)
        #expect(day.alertKinds == [.weakWiFi])

        let old = WiFiReading(at: Day.launch, state: .joined, sample: WiFiSample(at: Day.launch, interface: "en0", rssi: -85, noise: -92))
        func row(after age: TimeInterval) -> MenuReadout { .wifi(old.ifRecent(at: Day.launch.addingTimeInterval(age))) }
        #expect(row(after: 30) == .wifi(old))
        #expect(row(after: 31) == .wifi(nil) && row(after: -31) == .wifi(nil))
    }

    @Test func aLinkLostWhileTheRadioIsSilentIsAnOutage() {
        let day = Day()
        day.play(until: start)
        day.radioIsSilent = true
        day.play(for: 2 * minute)
        day.loseLink()
        day.play(for: minute)
        #expect(day.alertKinds == [.outage])
        day.radioIsSilent = false
        day.joinAgain()
        day.play(for: minute)
        #expect(day.outages.map(\.start) == [start + 2 * minute] && day.outages.first?.end != nil)
    }

    @Test func anOutageAfterWiFiWasOffBeginsWithTheNewLink() throws {
        let day = Day()
        day.play(until: start)
        day.loseLink(radio: .off)
        day.play(until: start + 120)
        day.joinAgain()
        day.network = Day.dead
        day.play(until: start + 240)
        try #require(day.outages.count == 1)
        #expect((start + 120...start + 135).contains(day.outages[0].start))
    }

    @Test func aLinkThatIsBackWithoutWebsitesIsTwoOutages() throws {
        let day = Day()
        day.play(until: start)
        day.loseLink()
        day.play(for: 30)
        day.joinAgain()
        day.network.websites = .silent
        day.play(for: 60)
        try #require(day.outages.count == 2)
        #expect(day.outages[0].start == start && day.outages[0].location == .offline)
        let end = try #require(day.outages[0].end)
        #expect((start + 30...start + 40).contains(end))
        // It begins with the first check that began after the pings had answered.
        #expect((end...end + 15).contains(day.outages[1].start) && day.outages[1].end == nil)
    }

    @Test func aRoamIsNotANewNetwork() throws {
        let day = Day()
        day.play(until: start)
        day.network.pings = .silent
        day.play(for: 4)
        day.roam(to: "02:00:00:00:00:02")
        day.network.pings = .works
        day.play(until: start + 120)
        try #require(day.events.count == 1)
        guard case .roam(let roam) = day.events[0] else { Issue.record("\(day.events)"); return }
        #expect(roam.toBSSID == "02:00:00:00:00:02")
        let loss = day.points(start..<start + 30).compactMap(\.loss).max() ?? 0
        #expect(loss > 0.1 && loss < 0.6)
        #expect(day.points(start - 30..<start + 100).allSatisfy { $0.health != nil })
        #expect(day.alertLog == [])
        #expect(!day.places.map(\.place).contains(.offline))
    }

    @Test func aNetworkThatBlocksPingsHasLatencyAndNoLoss() throws {
        let day = Day(network: .init(pings: .silent))
        day.play(until: start)
        #expect(day.events == [] && day.alertLog == [])
        #expect(day.points(60..<start - 15).allSatisfy { $0.latencyMs == 60 && $0.loss == 0 && $0.health == 100 })
        day.network = Day.dead
        day.play(until: start + 180)
        day.network = .init(pings: .silent)
        day.play(until: start + 240)
        try #require(day.outages.count == 1)
        #expect((start - 10...start + 10).contains(day.outages[0].start))
        #expect((start + 180...start + 192).contains(try #require(day.outages[0].end)))
        #expect(day.points(start + 60..<start + 165).allSatisfy { $0.latencyMs == nil && $0.loss == 1 && $0.health == 0 })
    }

    @Test(arguments: [2.0, 8]) func anotherNetworkIsAChangeAndNoOutage(gap: TimeInterval) {
        var other = Day.home
        other.network = "Other Example"
        other.bssid = "02:00:00:00:00:09"
        let day = Day()
        day.play(until: start)
        day.loseLink()
        day.play(for: gap)
        day.joinAgain(other)
        day.play(until: start + 120)
        #expect(day.events == [.networkChanged(at: Day.launch.addingTimeInterval(start + gap), name: "Other Example")])
        #expect(day.alertLog == [])
        // Without Location access macOS gives no name, and then none is invented.
        var unnamed = Day.home
        unnamed.network = PortName.wifi; unnamed.bssid = nil; unnamed.router = "198.51.100.1"
        day.move(to: unnamed)
        #expect(day.events.last == .networkChanged(at: Day.launch.addingTimeInterval(start + 120), name: nil))
    }

    /// There is no network for a moment each time.
    @Test(arguments: ["USB LAN", "VPN"]) func aCableOrAVPNThatComesAndGoesIsNoDrop(name: String) {
        let day = Day(), other = name == "VPN" ? Day.vpn : Day.cable
        day.play(until: start)
        for _ in 0..<3 {
            for network in [other, Day.home] {
                day.loseLink()
                day.play(for: 6)
                day.joinAgain(network)
                day.play(for: 3 * minute)
            }
        }
        let names = day.events.map { if case .networkChanged(_, let name) = $0 { name } else { "\($0)" } }
        #expect(names == [name, "Example Network", name, "Example Network", name, "Example Network"])
        #expect(day.alertLog == [])
        // So a real outage is still the first one.
        day.network = Day.dead
        day.play(for: minute)
        #expect(day.alertKinds == [.outage])
    }

    /// After a lost link macOS often knows the IPv6 router first.
    @Test func theSameWiFiWithAnotherRouterIsNoChange() {
        var first = Day.home
        first.router = "fe80::1%en0"
        first.localRouter = LocalRouter(interface: "en0", address: "fe80::1%en0")
        let day = Day()
        day.play(until: start)
        day.loseLink()
        day.play(for: 3)
        day.joinAgain(first)
        day.play(for: 1)
        day.joinAgain()
        day.play(for: minute)
        #expect(day.events.count == 2)
        #expect(day.hasOutages((start, day.answer(from: start + 3), .offline)), "\(day.outages)")
    }

    @Test func sleepInAnOutageDoesNotEndIt() throws {
        let day = Day()
        day.play(until: start)
        day.network = Day.dead
        day.play(until: start + 120)
        day.sleep(for: 60 * minute)
        let woke = start + 120 + 60 * minute
        day.network = .init()
        day.play(for: 120)
        #expect(day.hasOutages((day.round(from: start), day.answer(from: woke), .internet)), "\(day.outages)")
        #expect(day.points(start + 120..<woke - 15).count == 0)
        #expect(day.alertKinds == [.outage, .recovery])
        #expect(day.alerts.last?.alert.body.contains("at least") == true)
    }

    /// - Parameter radioIsLate: without Wi-Fi events from macOS the radio is read after the Mac has an address.
    @Test(arguments: [false, true]) func sleepIsNoOutage(radioIsLate: Bool) {
        let day = Day()
        day.play(until: start)
        // The last pings before the sleep are never answered, and Wi-Fi needs a while afterwards.
        day.network = Day.dead
        day.play(for: 2)
        day.sleep(for: 60 * minute, work: 60)
        #expect(day.points(start + 10..<start + 60 * minute).count == 0)
        day.loseLink()
        day.play(for: 40)
        day.radioIsSilent = radioIsLate
        day.joinAgain()
        day.play(for: 6)
        day.radioIsSilent = false
        day.play(for: 114)
        #expect(day.events == [] && day.alertLog == [])
        #expect(day.points.allSatisfy { ($0.loss ?? 0) == 0 && ($0.health ?? 100) == 100 })
    }

    /// Wi-Fi joins again after each wake. One of the two notices can be missing.
    @Test(arguments: [(true, true), (true, false), (false, true)])
    func aWakeIsNotALostLink(sleepNotice: Bool, wakeNotice: Bool) {
        let day = Day()
        day.play(until: start)
        for length in [8, 25, 15 * minute, 60 * minute] {
            day.sleep(for: length, notices: (sleepNotice, wakeNotice))
            day.play(for: 0.5)
            day.loseLink()
            day.play(for: 4)
            day.joinAgain()
            // Without a wake notice Beacon waits for ten minutes.
            day.play(for: 11 * minute)
        }
        #expect(day.events == [] && day.alertLog == [])
        // So a real outage is still the first one.
        let dead = day.probes.now
        day.network = Day.dead
        day.play(for: 2 * minute)
        #expect(day.hasOutages((day.round(from: dead), nil, .internet)), "\(day.outages)")
        #expect(day.alertKinds == [.outage])
    }

    @Test func aSecondAttemptToJoinAfterAWakeIsNoDrop() {
        let day = Day()
        day.play(until: start)
        for _ in 0..<4 {
            day.sleep(for: 10 * minute)
            for pause in [2, 5 * minute] {
                day.loseLink()
                day.play(for: 3)
                day.joinAgain()
                day.play(for: pause)
            }
        }
        #expect(day.alertLog == [])
    }

    @Test func aWakeInAPlaceWithoutANetworkIsNoOutage() {
        let day = Day()
        day.play(until: start)
        day.sleep(for: 60 * minute)
        day.loseLink()
        day.play(for: 10 * minute)
        #expect(day.events == [] && day.alertLog == [])
        // A network that is there only for a moment counts, although nothing was measured.
        day.joinAgain()
        day.play(for: 4)
        day.loseLink()
        day.play(for: minute)
        #expect(day.alertKinds == [.outage] && day.outages.map(\.location) == [.offline])
    }

    @Test func aSpeedTestIsNotCounted() throws {
        let day = Day()
        day.play(until: start)
        day.rssi = -82
        day.play(for: 200)
        let place = day.places.last?.place
        day.speedTest(for: 40)
        #expect(day.places.last?.place == place)
        // The signal is still read, but nothing else is measured.
        #expect(day.points(start + 210..<start + 225).allSatisfy { $0.latencyMs == nil && $0.loss == nil && $0.health == nil && $0.rssi == -82 })
        #expect(day.alertLog == [])
        day.play(for: 3 * minute)
        #expect(day.alertKinds == [.weakWiFi])
        // Five minutes of weak signal, and the 40 seconds of the test on top.
        #expect((start + 338...start + 352).contains(try #require(day.alerts.first).at))
        #expect(day.events == [])
    }

    /// After the test the last failed website check is too old to count, and no new one has ended.
    @Test(arguments: [0.0, 3, 6, 9]) func aSpeedTestDoesNotEndAnOutage(later: TimeInterval) throws {
        let day = Day()
        day.play(until: start)
        day.network = Day.dead
        day.play(until: start + 60 + later)
        day.speedTest(for: 20)
        day.play(until: start + 150)
        day.network = .init()
        day.play(until: start + 210)
        #expect(day.hasOutages((day.round(from: start), day.answer(from: start + 150), .internet)), "\(day.outages)")
    }

    /// Where pings are blocked, a website is the first to show that the outage is over.
    @Test func anOutageCanEndDuringASpeedTest() throws {
        let day = Day(network: .init(pings: .silent))
        day.play(until: start)
        day.network = Day.dead
        day.play(until: start + 120)
        day.speedTest(for: 20) { day.network = .init(pings: .silent) }
        day.play(until: start + 200)
        let end = try #require(day.outages.first?.end)
        let website = try #require(day.probes.websiteRounds.first { $0 >= start + 140 })
        #expect(day.outages.count == 1 && abs(end - website) < 0.001, "\(day.outages)")
    }

    /// Without a link only failures follow the test, and the lost link must still be noticed.
    @Test func aLinkLostDuringASpeedTestIsAnOutage() {
        let day = Day()
        day.play(until: start)
        day.speedTest(for: 10) { day.loseLink() }
        day.play(until: start + 60)
        #expect(day.hasOutages((start + 5, nil, .offline)), "\(day.outages)")
        day.joinAgain()
        day.play(until: start + 120)
        #expect(day.hasOutages((start + 5, day.answer(from: start + 60), .offline)), "\(day.outages)")
    }

    @Test func aStartWithoutANetworkIsNoOutage() {
        let day = Day(identity: Day.offline, radio: .notJoined, network: .init(pings: .refused, websites: .refused, https: .refused))
        day.play(for: 3 * minute)
        #expect(day.points.count == 0)
        #expect(day.places.last?.place == .offline)
        day.joinAgain()
        day.play(for: 2 * minute)
        #expect(day.events == [] && day.alertLog == [])
        #expect(day.places.last?.place == FaultLocation.none)
    }

    @Test func aLoginPageAfterEachWakeIsNoDrop() {
        let day = Day()
        day.play(until: start)
        for _ in 0..<4 {
            day.sleep(for: 10 * minute)
            day.loseLink()
            day.play(for: 3)
            day.joinAgain()
            day.network = Day.loginPage
            day.play(for: 45)
            day.network = .init()
            day.play(for: 5 * minute)
        }
        #expect(day.places.map(\.place).filter { $0 == .loginPage }.count == 4)
        #expect(day.events == [] && day.alertLog == [])
        // The login ends while the Mac is awake.
        day.network = Day.loginPage
        day.play(for: 3 * minute)
        #expect(day.outages.map(\.location) == [.loginPage] && day.alertKinds == [.outage])
    }

    /// A click on the alert opens the history, so the outage must be there.
    @Test(arguments: [false, true]) func anOutageFromTheStartIsInTheHistoryOnceItIsAnnounced(isLoginPage: Bool) throws {
        let day = Day(network: isLoginPage ? Day.loginPage : Day.dead)
        day.play(for: 25)
        #expect(day.places.last?.place != FaultLocation.none && day.events == [] && day.alertLog == [])
        day.play(until: 3 * minute)
        #expect(day.alertKinds == [.outage] && day.outages.count == 1)
        day.network = .init()
        day.play(for: 2 * minute)
        #expect(day.alertKinds == [.outage, .recovery])
        #expect(day.hasOutages((0, day.answer(from: 3 * minute), isLoginPage ? .loginPage : .internet)), "\(day.outages)")
    }

    @Test func aMacThatNeedsAMomentToGetOnlineAfterAWakeHadNoOutage() {
        let day = Day()
        day.play(until: start)
        day.network = Day.dead
        day.sleep(for: 10 * minute)
        // Long enough for the first row of the menu, and too short for an alert.
        day.play(for: 50)
        day.network = .init()
        day.play(for: 2 * minute)
        #expect(day.places.map(\.place).contains(.internet))
        #expect(day.events == [] && day.alertLog == [])
    }

    // MARK: Dates of an outage

    @Test func theFirstPingAfterAnOutageIsNotItsEndIfWebsitesStillFail() throws {
        let day = Day()
        day.play(until: start)
        day.network = Day.dead
        day.play(until: start + 60)
        day.network = .init(namesResolve: false)
        day.play(until: start + 120)
        day.network = .init()
        day.play(until: start + 180)
        let loaded = day.probes.websiteRounds.first { $0 >= start + 120 }
        #expect(day.hasOutages((day.round(from: start), loaded, .internet)), "\(day.outages)")
    }

    @Test func aSecondOutageDoesNotBeginInTheFirst() throws {
        let day = Day()
        for begin in [start, start + 150] {
            day.play(until: begin)
            day.network = Day.dead
            day.play(until: begin + 60)
            day.network = .init()
        }
        day.play(until: start + 270)
        #expect(day.hasOutages((day.round(from: start), day.answer(from: start + 60), .internet),
                               (day.round(from: start + 150), day.answer(from: start + 210), .internet)), "\(day.outages)")
    }

    @Test func speedTestStateClearsOnSleepWakeAndNetworkChange() throws {
        let report = HealthReport(score: 100, loss: 0, jitterMs: 1, latencyMs: 20)
        let t0 = Day.launch

        var afterSleep = ConnectionWatch()
        _ = afterSleep.networkChanged(to: Day.home, at: t0)
        _ = afterSleep.update(identity: Day.home, internet: report, router: report, loginPage: false, allowed: [], at: t0)
        afterSleep.speedTest(isRunning: true, at: t0.addingTimeInterval(1))
        afterSleep.speedTest(isRunning: false, at: t0.addingTimeInterval(5))
        #expect(afterSleep.ping("ipv4-0", .wan(20), started: t0.addingTimeInterval(6), at: t0.addingTimeInterval(6)).points.isEmpty)
        _ = afterSleep.sleep()
        afterSleep.wake()
        _ = afterSleep.ping("ipv4-0", .wan(25), started: t0.addingTimeInterval(20), at: t0.addingTimeInterval(20))
        let sleepPoint = try #require(afterSleep.finish().points.first)
        #expect(sleepPoint.latencyMs == 25 && sleepPoint.loss == 0)

        var afterWake = ConnectionWatch()
        _ = afterWake.networkChanged(to: Day.home, at: t0)
        afterWake.speedTest(isRunning: true, at: t0.addingTimeInterval(1))
        afterWake.speedTest(isRunning: false, at: t0.addingTimeInterval(5))
        afterWake.wake()
        _ = afterWake.ping("ipv4-0", .wan(30), started: t0.addingTimeInterval(20), at: t0.addingTimeInterval(20))
        let wakePoint = try #require(afterWake.finish().points.first)
        #expect(wakePoint.latencyMs == 30 && wakePoint.loss == 0)

        var afterChange = ConnectionWatch()
        _ = afterChange.networkChanged(to: Day.home, at: t0)
        afterChange.speedTest(isRunning: true, at: t0.addingTimeInterval(1))
        afterChange.speedTest(isRunning: false, at: t0.addingTimeInterval(5))
        _ = afterChange.networkChanged(to: Day.cable, at: t0.addingTimeInterval(6))
        _ = afterChange.ping("ipv4-0", .wan(35), started: t0.addingTimeInterval(7), at: t0.addingTimeInterval(7))
        let changePoint = try #require(afterChange.finish().points.first)
        #expect(changePoint.latencyMs == 35 && changePoint.loss == 0)
    }

    @Test func httpsFallbackSuccessRecordsZeroLossAlongsideFailure() throws {
        let t0 = Day.launch
        var watch = ConnectionWatch()
        _ = watch.networkChanged(to: Day.home, at: t0)
        _ = watch.fallback(60, at: t0.addingTimeInterval(1))
        _ = watch.fallback(nil, at: t0.addingTimeInterval(4))
        _ = watch.fallback(60, at: t0.addingTimeInterval(7))
        _ = watch.fallback(60, at: t0.addingTimeInterval(10))
        let point = try #require(watch.finish().points.first)
        #expect(point.latencyMs == 60)
        #expect(abs((point.loss ?? -1) - 0.25) < 1e-9)
    }

    @Test func staleWiFiReadingDoesNotBlockOfflineOutage() throws {
        let day = Day()
        day.play(until: start)
        day.radioIsSilent = true
        day.play(for: 2 * minute)
        day.loseLink()
        day.play(for: 20)
        let outage = try #require(day.outages.first)
        #expect(day.outages.count == 1)
        #expect(outage.location == .offline && outage.end == nil)
        #expect(abs(outage.start - (start + 2 * minute)) < 0.001)
    }

    @Test func outageLogForgetClearsBackAt() {
        var checks = OutageLog.Checks()
        let t0 = Day.launch
        checks.failed(at: t0)
        checks.worked(at: t0.addingTimeInterval(5))
        #expect(checks.backAt == t0.addingTimeInterval(5))
        checks.forget(until: t0.addingTimeInterval(10))
        #expect(checks.backAt == nil)
        #expect(checks.failingSince == nil)
    }
}
