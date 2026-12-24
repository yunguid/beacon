import Foundation
import Testing
@testable import Beacon

/// What the app measures at one moment.
private struct Scene {
    var location = FaultLocation.none
    var internet: HealthReport? = HealthReport(score: 100, loss: 0, jitterMs: 2, latencyMs: 20)
    var wifi: WiFiReading? = joined(rssi: -60)
    var wifiInUse = true
    var hasNetwork = true

    static let good = Scene()
    /// The time after a network change in which the health tracker has no report yet.
    static let unmeasured = Scene(location: .unknown, internet: nil)
    static func dead(_ location: FaultLocation = .internet) -> Scene {
        Scene(location: location, internet: HealthReport(score: 0, loss: 1, latencyMs: nil, internetReachable: false))
    }
    static func noLink(_ radio: WiFiLinkState? = .notJoined) -> Scene {
        Scene(location: .offline, internet: nil, wifi: radio.map { WiFiReading(at: start, state: $0) }, wifiInUse: false, hasNetwork: false)
    }
    static func signal(_ rssi: Int, noise: Int? = -92) -> Scene { Scene(wifi: joined(rssi: rssi, noise: noise)) }

    func withSignal(_ rssi: Int) -> Scene {
        var scene = self
        scene.wifi = Scene.joined(rssi: rssi)
        return scene
    }

    static let start = Date(timeIntervalSince1970: 1_800_000_000)
    static func joined(rssi: Int, noise: Int? = -92) -> WiFiReading {
        WiFiReading(at: start, state: .joined, sample: WiFiSample(at: start, interface: "en0", rssi: rssi, noise: noise))
    }
}

/// Plays a written timeline to the policy and notes each alert with the time since the start.
private struct Timeline {
    var policy = AlertPolicy()
    /// Seconds between two updates.
    var every: TimeInterval = 5
    var allowed = Set(BeaconAlert.Kind.allCases)
    /// How far the clock of the Mac is wrong.
    var clockError: TimeInterval = 0
    /// Time since the first failed check.
    var failingFor: TimeInterval = 0
    private(set) var time: TimeInterval = 0
    private(set) var alerts: [(at: TimeInterval, alert: BeaconAlert)] = []

    init(every: TimeInterval = 5, config: AlertConfig = AlertConfig()) {
        policy = AlertPolicy(config: config)
        self.every = every
    }

    /// Updates from now on, as long as the end is not reached.
    mutating func play(_ scene: Scene, for duration: TimeInterval) {
        let end = time + duration
        while time < end {
            let sent = policy.update(diagnosis: Diagnosis(location: scene.location, summary: "Row: \(scene.location)"), internet: scene.internet,
                                     wifi: scene.wifi, wifiInUse: scene.wifiInUse, hasNetwork: scene.hasNetwork, failingFor: failingFor,
                                     allowed: allowed, at: Scene.start.addingTimeInterval(time + clockError))
            alerts += sent.map { (time, $0) }
            time += every
        }
        time = end
    }
    /// The same with a report from the health tracker in each second.
    mutating func play(_ line: inout Line, for duration: TimeInterval) {
        for _ in 0..<Int(duration) {
            let report = line.report(at: time)
            play(Scene(location: report == nil ? .unknown : report?.internetReachable == false ? .internet : .none, internet: report), for: 1)
        }
    }
    /// Time in which the app does not run.
    mutating func skip(_ duration: TimeInterval) { time += duration }
    mutating func settle(after interruption: AlertPolicy.Interruption) { policy.settle(after: interruption) }
    /// The link goes away and comes back. macOS reports a network change each time.
    mutating func loseLink(for duration: TimeInterval, radio: WiFiLinkState? = .notJoined, isAnother: Bool = false,
                           then scene: Scene, for rest: TimeInterval) {
        settle(after: .networkChange)
        play(.noLink(radio), for: duration)
        settle(after: .networkChange)
        policy.joined(isAnother: isAnother)
        play(scene, for: rest)
    }

    /// "0:02:15 outage", in the order in which they were sent.
    var log: [String] {
        alerts.map { "\(Int($0.at) / 3600):\(String(format: "%02d:%02d", Int($0.at) / 60 % 60, Int($0.at) % 60)) \($0.alert.kind)" }
    }
    var kinds: [BeaconAlert.Kind] { alerts.map(\.alert.kind) }
    var lastText: String? { alerts.last?.alert.body }
    func alert(_ index: Int, isIn range: ClosedRange<TimeInterval>) -> Bool {
        alerts.indices.contains(index) && range.contains(alerts[index].at)
    }
    var mostInOneHour: Int {
        alerts.map { first in alerts.filter { $0.at >= first.at && $0.at < first.at + 3600 }.count }.max() ?? 0
    }
}

/// A connection measured by the real health tracker, with the probe times of the app: a ping
/// every 3 seconds that is lost after 8, and website rounds that need 10 seconds to fail.
private struct Line {
    var health = LiveHealthTracker()
    var pingsAnswer = true
    var websitesOpen = true
    private var unanswered: [TimeInterval] = []
    private var round: (ends: TimeInterval, opens: Bool)?
    private var nextRound: TimeInterval = 0

    mutating func changeNetwork(at now: TimeInterval) {
        self = Line(health: LiveHealthTracker(), pingsAnswer: pingsAnswer, websitesOpen: websitesOpen)
        health.settle(at: now)
        nextRound = now
    }

    /// Call it once a second.
    mutating func report(at now: TimeInterval) -> HealthReport? {
        if Int(now) % 3 == 0 {
            if pingsAnswer { health.recordTarget(slot: 0, verdict: .wan(20), started: now, at: now) } else { unanswered.append(now) }
        }
        for start in unanswered where now - start >= 8 { health.recordTarget(slot: 0, verdict: .noReply, started: start, at: now) }
        unanswered.removeAll { now - $0 >= 8 }
        if let done = round, now >= done.ends {
            var checks = IPWebsiteChecks()
            for site in Latency.InternetSite.allCases { checks.ipv4[site.rawValue] = done.opens; checks.ipv6[site.rawValue] = false }
            health.recordIPWeb(checks, at: now)
            round = nil
            nextRound = now + (done.opens ? 15 : 3)
        }
        if round == nil, now >= nextRound { round = (now + (websitesOpen ? 1 : 10), websitesOpen) }
        return health.report(now: now)
    }
}

private let minute: TimeInterval = 60
private let hour: TimeInterval = 3600

@Suite struct AlertPolicyTests {

    // MARK: Outage and recovery

    @Test(arguments: [(1.0, ["0:02:15 outage", "0:14:20 recovery"]), (3, ["0:02:15 outage", "0:14:21 recovery"]),
                      (5, ["0:02:15 outage", "0:14:20 recovery"]), (10, ["0:02:20 outage", "0:14:20 recovery"])])
    func outageIsAnnouncedOnceAndItsRecoveryTakesItsPlace(every: TimeInterval, expected: [String]) {
        var day = Timeline(every: every)
        day.play(.good, for: 2 * minute)
        day.play(.dead(), for: 12 * minute)
        day.play(.good, for: 10 * hour)
        #expect(day.log == expected)
        #expect(day.lastText == "The internet works again. It was down for about 12 minutes.")
        #expect(Set(day.alerts.map(\.alert.identifier)) == ["connection"])
        #expect(day.alerts.allSatisfy { !$0.alert.playsSound })
    }

    @Test func outageSaysWhatTheMenuSays() {
        for location in FaultLocation.allCases {
            var day = Timeline()
            day.play(.good, for: minute)
            day.play(location == .offline ? .noLink() : .dead(location), for: 3 * minute)
            let title = [.offline: "No network connection", .loginPage: "Login needed"][location] ?? "No internet connection"
            #expect(day.alerts.map(\.alert.title) == [title])
            #expect(day.lastText == "Row: \(location)")
        }
    }

    @Test func slowOrLossyConnectionIsNotAnOutage() {
        var slow = HealthReport(score: 3, loss: 0.4, jitterMs: 300, latencyMs: 2500)
        var day = Timeline()
        for location in FaultLocation.allCases where location != .offline {
            day.play(Scene(location: location, internet: slow), for: hour)
        }
        // One failed round of website checks is a doubt and not an outage.
        slow.websitesFailing = true
        day.play(Scene(location: .internet, internet: slow), for: hour)
        // Only IPv4 is gone, so a part of the internet still works.
        slow.websitesFailing = false; slow.ipv4Unavailable = true; slow.ipv6Reachable = true
        day.play(Scene(location: .internet, internet: slow), for: hour)
        #expect(day.log == [])
    }

    @Test func shortOutageIsNotWorthAnAlert() {
        var day = Timeline(every: 1)
        day.play(.good, for: minute)
        day.play(.dead(), for: 14)
        day.play(.good, for: hour)
        #expect(day.log == [])
    }

    @Test func recoveryWaitsUntilTheConnectionIsSteady() {
        var day = Timeline(every: 1)
        day.play(.good, for: minute)
        day.play(.dead(), for: 5 * minute)
        for _ in 0..<5 {
            day.play(.good, for: 19)
            day.play(.dead(), for: 10)
        }
        #expect(day.log == ["0:01:15 outage"])
        day.play(.good, for: minute)
        #expect(day.log == ["0:01:15 outage", "0:08:45 recovery"])
        // From the first to the last sign of it: 7:24, with the short moments in between.
        #expect(day.lastText == "The internet works again. It was down for about 7 minutes.")
    }

    @Test func theLengthBeginsWithTheFirstFailedCheck() {
        var day = Timeline()
        // The health tracker needs this time to confirm the outage.
        day.failingFor = 25
        day.play(.good, for: minute)
        day.play(.dead(), for: 45)
        day.play(.good, for: hour)
        #expect(day.log == ["0:01:15 outage", "0:02:05 recovery"])
        #expect(day.lastText == "The internet works again. It was down for about 1 minute.")

        // A failure from before the sleep says nothing about the night.
        day.settle(after: .sleep)
        day.skip(8 * hour)
        day.settle(after: .wake)
        day.failingFor = 8 * hour
        day.play(.dead(), for: 10 * minute)
        day.play(.good, for: minute)
        #expect(day.lastText == "The internet works again. It was down for at least 9 minutes.")
    }

    @Test func networkThatBlocksPingsCanRecover() {
        var day = Timeline()
        day.play(.good, for: minute)
        day.play(.dead(), for: 5 * minute)
        day.play(Scene(internet: HealthReport(score: 0, loss: 1, latencyMs: nil)), for: minute)
        #expect(day.log == ["0:01:15 outage", "0:06:20 recovery"])
    }

    @Test func missingMeasurementsAreNeitherGoodNorBad() {
        var day = Timeline()
        day.play(.good, for: minute)
        day.play(.unmeasured, for: hour)
        #expect(day.log == [])
        day.play(.dead(), for: minute)
        day.play(.unmeasured, for: hour)
        // Pings answer again, but the last round of website checks failed.
        var doubtful = Scene.good
        doubtful.internet?.websitesFailing = true
        day.play(doubtful, for: hour)
        #expect(day.log == ["1:01:15 outage"])
        day.play(.good, for: minute)
        #expect(day.log == ["1:01:15 outage", "3:02:20 recovery"])
    }

    @Test func loginPageWaitsForTheWindowThatMacOSOpens() {
        var page = Scene.unmeasured
        page.location = .loginPage
        var day = Timeline()
        day.play(.unmeasured, for: 10)
        day.play(page, for: 110)
        day.play(.good, for: hour)
        #expect(day.log == [])
        var ignored = Timeline()
        ignored.play(.unmeasured, for: 10)
        ignored.play(page, for: 10 * minute)
        ignored.play(.good, for: minute)
        #expect(ignored.log == ["0:02:10 outage", "0:10:30 recovery"])
        #expect(ignored.alerts.first?.alert.title == "Login needed")
    }

    @Test func reportsOfTheHealthTrackerGiveTheSameAlerts() {
        var line = Line()
        var day = Timeline(every: 1)
        day.play(&line, for: 5 * minute)
        line.pingsAnswer = false; line.websitesOpen = false
        day.play(&line, for: 10 * minute)
        // 10 to 35 seconds until the outage is confirmed, and 15 more.
        #expect(day.kinds == [.outage] && day.alert(0, isIn: 325...350))

        // On the next network pings answer at once, and only later it shows that no website opens.
        line.pingsAnswer = true
        for _ in 0..<5 {
            day.settle(after: .networkChange)
            line.changeNetwork(at: day.time)
            day.play(&line, for: 2 * minute)
        }
        #expect(day.kinds == [.outage])

        line.websitesOpen = true
        let back = day.time
        day.play(&line, for: 5 * minute)
        #expect(day.kinds == [.outage, .recovery] && day.alert(1, isIn: back + 20...back + 45))
    }

    // MARK: The link

    /// The radio and the link are read at different moments, so either can change first. Below a
    /// VPN the Wi-Fi interface is not known any more once the radio is off.
    @Test(arguments: ["link first", "radio first", "radio first, below a VPN"])
    func turningWiFiOffIsNotAnOutage(order: String) {
        var between = Scene.noLink(.joined)
        if order != "link first" {
            between = Scene(wifi: WiFiReading(at: Scene.start, state: .off), wifiInUse: order == "radio first")
        }
        var day = Timeline(every: 1)
        day.play(.good, for: minute)
        for _ in 0..<10 {
            day.play(between, for: 5)
            day.settle(after: .networkChange)
            day.play(.noLink(.off), for: 5 * minute)
            day.play(.noLink(.notJoined), for: 6)
            day.settle(after: .networkChange)
            day.play(.unmeasured, for: 6)
            day.play(.good, for: 2 * minute)
        }
        #expect(day.log == [])
    }

    @Test func turningWiFiOffDuringAnOutageMakesItsLengthAMinimum() {
        var day = Timeline()
        day.play(.good, for: minute)
        day.play(.dead(.router), for: 5.5 * minute)
        day.play(.noLink(.off), for: 3 * hour)
        day.play(.good, for: minute)
        #expect(day.log == ["0:01:15 outage", "3:06:50 recovery"])
        #expect(day.lastText == "The internet works again. It was down for at least 5 minutes.")

        // The outage goes on after the pause. Nobody knows about the time in between.
        day = Timeline()
        day.play(.good, for: minute)
        day.play(.dead(.router), for: 5.5 * minute)
        day.play(.noLink(.off), for: 3 * hour)
        day.play(.dead(.router), for: 2 * minute)
        day.play(.good, for: minute)
        #expect(day.log == ["0:01:15 outage", "3:08:50 recovery"])
        #expect(day.lastText == "The internet works again. It was down for at least 7 minutes.")
    }

    @Test(arguments: [WiFiLinkState.off, .noAdapter])
    func pulledCableIsAnOutageOnAMacWithoutWiFi(radio: WiFiLinkState) {
        var day = Timeline()
        var wired = Scene.good
        wired.wifi = WiFiReading(at: Scene.start, state: radio); wired.wifiInUse = false
        day.play(wired, for: minute)
        day.settle(after: .networkChange)
        day.play(.noLink(radio), for: 10 * minute)
        day.settle(after: .networkChange)
        day.play(wired, for: minute)
        #expect(day.log == ["0:01:30 outage", "0:11:20 recovery"])
        #expect(day.alerts.first?.alert.title == "No network connection")
    }

    @Test func cablePulledJustAfterAWakeIsNotAnOutage() {
        var wired = Scene.good
        wired.wifi = WiFiReading(at: Scene.start, state: .off); wired.wifiInUse = false
        var day = Timeline(every: 1)
        day.play(wired, for: hour)
        day.settle(after: .sleep)
        day.skip(hour)
        day.settle(after: .wake)
        // The hour before the sleep does not count, so this can also be Wi-Fi that was turned off.
        day.play(wired, for: 5)
        day.play(.noLink(.off), for: hour)
        #expect(day.log == [])
    }

    /// macOS can stop answering questions about the radio, and the Mac is without a network all the same.
    @Test func lostLinkIsAnOutageWithoutARadioReadingToo() {
        var day = Timeline()
        day.play(.good, for: minute)
        day.loseLink(for: 10 * minute, radio: nil, then: .good, for: minute)
        #expect(day.log == ["0:01:30 outage", "0:11:20 recovery"])
        // The answer is only late: Wi-Fi was turned off.
        day.settle(after: .networkChange)
        day.play(.noLink(nil), for: 25)
        day.play(.noLink(.off), for: hour)
        #expect(day.alerts.count == 2)
    }

    @Test func firstSecondsAfterTheStartAreQuiet() {
        var day = Timeline(every: 1)
        day.play(.good, for: 3)
        day.play(.noLink(), for: 25)
        day.play(.good, for: hour)
        #expect(day.log == [])
    }

    @Test func macThatNeverHadANetworkStaysQuiet() {
        var train = Timeline()
        train.play(.noLink(), for: 2 * hour)
        train.settle(after: .sleep)
        train.skip(hour)
        train.settle(after: .wake)
        train.play(.noLink(), for: 2 * hour)
        #expect(train.log == [])
        // Now it joins a network and loses it.
        train.play(.good, for: minute)
        train.play(.noLink(), for: 2 * minute)
        #expect(train.log == ["5:01:15 outage"])
    }

    // MARK: Unstable connection

    @Test(arguments: [1.0, 5]) func flappingLinkGivesOneAlert(every: TimeInterval) {
        var day = Timeline(every: every)
        day.play(.good, for: 2 * minute)
        for _ in 0..<720 { day.loseLink(for: 5, then: .unmeasured, for: 5) }
        day.play(.good, for: 12 * hour)
        #expect(day.log == ["0:02:35 unstable"])
        #expect(day.alerts.first?.alert.body == "It was lost 4 times within 1 minute.")
    }

    @Test func weakSignalIsNamedAsTheCauseOfAFlappingLink() {
        var day = Timeline()
        day.play(.signal(-80), for: 2 * minute)
        for _ in 0..<60 { day.loseLink(for: 5, then: .signal(-80), for: 25) }
        day.play(.signal(-80), for: 12 * hour)
        // The alert already names the signal, so there is no second one about weak Wi-Fi.
        #expect(day.log == ["0:03:35 unstable"])
        #expect(day.lastText == "It was lost 4 times within 2 minutes. The weak Wi-Fi signal is the likely cause.")

        // The same signal does not matter while a cable carries the traffic.
        var cable = Scene.signal(-80)
        cable.wifiInUse = false
        var wired = Timeline()
        wired.play(cable, for: 2 * minute)
        for _ in 0..<60 { wired.loseLink(for: 5, then: cable, for: 25) }
        #expect(wired.log == ["0:03:35 unstable"])
        #expect(wired.lastText == "It was lost 4 times within 2 minutes.")
    }

    @Test func announcedOutageIsFollowedByItsRecoveryAndNotByMoreBadNews() {
        var day = Timeline()
        day.play(.good, for: minute)
        day.loseLink(for: 2 * minute, then: .unmeasured, for: 5)
        // The link comes and goes for ten minutes before it holds.
        for _ in 0..<60 { day.loseLink(for: 5, then: .unmeasured, for: 5) }
        day.play(.good, for: hour)
        #expect(day.log == ["0:01:30 outage", "0:13:25 recovery"])
        #expect(day.lastText == "The internet works again. It was down for about 12 minutes.")
    }

    @Test func internetThatComesAndGoesFallsSilentAfterThreeAlerts() {
        var day = Timeline()
        day.play(.good, for: minute)
        for _ in 0..<200 {
            day.play(.dead(), for: 2 * minute)
            day.play(.good, for: 3 * minute)
        }
        #expect(day.log == ["0:01:15 outage", "0:03:20 recovery", "0:18:20 unstable"])
        #expect(day.lastText == "It was lost 4 times within 15 minutes.")
    }

    @Test func longOutageOfAnUnstableConnectionIsStillAnnounced() {
        var day = Timeline()
        day.play(.good, for: minute)
        for _ in 0..<8 { day.loseLink(for: 5, then: .good, for: 25) }
        day.play(.dead(), for: 2 * hour)
        day.play(.good, for: hour)
        // 24 minutes instead of 15 seconds, and not longer although there were eight drops before.
        #expect(day.log == ["0:02:35 unstable", "0:29:00 outage", "2:05:20 recovery"])
    }

    @Test func twoCalmHoursMakeTheNextOutageAFirstOneAgain() {
        var day = Timeline()
        for _ in 0..<3 {
            day.play(.good, for: 2 * hour + minute)
            day.play(.dead(), for: 2 * minute)
        }
        day.play(.good, for: hour)
        #expect(day.log == ["2:01:15 outage", "2:03:20 recovery", "4:04:15 outage", "4:06:20 recovery",
                            "6:07:15 outage", "6:09:20 recovery"])
        var shaky = Timeline()
        for _ in 0..<3 {
            shaky.play(.good, for: hour)
            shaky.play(.dead(), for: 2 * minute)
        }
        shaky.play(.good, for: hour)
        #expect(shaky.log == ["1:00:15 outage", "1:02:20 recovery"])
    }

    @Test func unstableConnectionIsToldAgainOnlyAfterCalmAndALongTime() {
        var day = Timeline()
        // It flaps for ten minutes in each hour. There are never two calm hours.
        for _ in 0..<24 {
            day.play(.good, for: 50 * minute)
            for _ in 0..<20 { day.loseLink(for: 5, then: .good, for: 25) }
        }
        #expect(day.log == ["0:51:35 unstable"])
        // Calm for two hours, but the eight hours count from the last alert, which is long ago.
        day.play(.good, for: 2 * hour)
        for _ in 0..<20 { day.loseLink(for: 5, then: .good, for: 25) }
        #expect(day.log == ["0:51:35 unstable", "26:01:35 unstable"])
        day.play(.good, for: 3 * hour)
        for _ in 0..<20 { day.loseLink(for: 5, then: .good, for: 25) }
        #expect(day.alerts.count == 2)
    }

    @Test func changingNetworksByHandIsNotADrop() {
        func afterSixLosses(isAnother: Bool) -> [String] {
            var day = Timeline()
            day.play(.good, for: minute)
            for _ in 0..<6 { day.loseLink(for: 5, isAnother: isAnother, then: .good, for: 5 * minute) }
            return day.log
        }
        #expect(afterSixLosses(isAnother: true) == [])
        #expect(afterSixLosses(isAnother: false) == ["0:16:20 unstable"])
    }

    // MARK: Limits

    /// A day of outages of one length with working time in between, each as a lost link and as a
    /// dead line behind a working router.
    @Test(arguments: [(1.0, 5.0), (2, 10), (3, 10), (5, 5), (5, 30), (10, 5), (10, 10), (10, 20), (10, 30), (20, 5), (2, 68)])
    func badDayStaysBelowTenAlerts(down: Double, up: Double) {
        for deadLine in [true, false] {
            var day = Timeline()
            while day.time < 24 * hour {
                day.play(.good, for: up * minute)
                if deadLine { day.play(.dead(), for: down * minute) } else { day.loseLink(for: down * minute, then: .good, for: 0) }
            }
            #expect((2...9).contains(day.alerts.count), "\(day.log)")
            #expect(day.mostInOneHour <= 5)
        }
    }

    @Test func hourlyLimitLetsOnlyARecoveryThrough() {
        // Drops are forgotten at once, so that only the limit is left.
        var config = AlertConfig()
        config.dropWindow = 1
        var day = Timeline(config: config)
        day.play(.signal(-80), for: 6 * minute)
        for _ in 0..<40 {
            day.play(.dead(), for: 2 * minute)
            day.play(.good, for: 3 * minute)
        }
        #expect(day.log.prefix(9) == ["0:05:00 weakWiFi", "0:06:15 outage", "0:08:20 recovery", "0:11:15 outage", "0:13:20 recovery",
                                      // The outage at 1:06:00 is due when only the first four are an hour old.
                                      "1:06:15 outage", "1:08:20 recovery", "1:11:15 outage", "1:13:20 recovery"])
        #expect(day.mostInOneHour == 5)
    }

    @Test func outageThatMeetsTheLimitIsToldWhenItStillLasts() {
        var config = AlertConfig()
        config.hourlyLimit = 1
        var day = Timeline(config: config)
        day.play(.good, for: minute)
        day.play(.dead(), for: 2 * minute)
        day.play(.good, for: 5 * minute)
        day.play(.dead(), for: 2 * hour)
        #expect(day.log == ["0:01:15 outage", "0:03:20 recovery", "1:03:20 outage"])
    }

    // MARK: Weak Wi-Fi

    @Test func dayInOneWeakSpotGivesOneAlert() {
        var day = Timeline()
        // The signal moves by a few dB all the time, also into the next better rating.
        var number: UInt64 = 1
        while day.time < 24 * hour {
            number = number &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            day.play(.signal(-79 + Int(number >> 33) % 9 - 4), for: 5)
        }
        #expect(day.kinds == [.weakWiFi] && day.alert(0, isIn: 5 * minute...10 * minute))
        #expect(day.lastText == "The signal is weak in this place. Moving closer to the Wi-Fi router may help.")
        #expect(day.alerts.first?.alert.identifier == "weak-wifi")
    }

    @Test func weakSpotWithBreaksStillGivesOneAlert() {
        var day = Timeline()
        for _ in 0..<24 {
            day.play(.signal(-80), for: 50 * minute)
            // The lid is closed for ten minutes.
            day.settle(after: .sleep)
            day.skip(10 * minute)
            day.settle(after: .wake)
            day.play(.noLink(), for: 5)
            day.play(.unmeasured.withSignal(-80), for: 10)
        }
        #expect(day.log == ["0:05:00 weakWiFi"])

        // Each short visit to the weak spot starts the wait again.
        var visits = Timeline()
        for _ in 0..<10 {
            visits.play(.signal(-80), for: 4 * minute)
            visits.settle(after: .sleep)
            visits.skip(hour)
            visits.settle(after: .wake)
        }
        #expect(visits.log == [])
    }

    @Test func weakWiFiRepeatsOnlyAfterALongTimeAndARealImprovement() {
        var day = Timeline()
        day.play(.signal(-80), for: hour)
        // Slightly better for hours is no improvement.
        day.play(.signal(-72), for: 9 * hour)
        day.play(.signal(-80), for: hour)
        #expect(day.log == ["0:05:00 weakWiFi"])
        day.play(.signal(-60), for: 10 * minute)
        day.play(.signal(-80), for: hour)
        // Each reading counts for the time since the one before, so the count starts at 11:09:55.
        #expect(day.log == ["0:05:00 weakWiFi", "11:14:55 weakWiFi"])
        // A real improvement alone is not enough either.
        for _ in 0..<5 {
            day.play(.signal(-60), for: 30 * minute)
            day.play(.signal(-80), for: 30 * minute)
        }
        #expect(day.alerts.count == 2)
    }

    @Test func signalAtTheLimitStaysQuiet() {
        var day = Timeline()
        while day.time < 24 * hour {
            day.play(.signal(-76), for: 5)
            day.play(.signal(-75), for: 5)
        }
        #expect(day.log == [])
    }

    @Test func weakWiFiCountsOnlyWhileItCarriesTheTraffic() {
        var cable = Scene.signal(-85)
        cable.wifiInUse = false
        var day = Timeline()
        day.play(cable, for: 5 * hour)
        day.play(.signal(-85), for: 4 * minute)
        day.play(cable, for: 5 * hour)
        day.play(.signal(-85), for: 4 * minute)
        #expect(day.log == [])
        // A radio that gives no signal value shows neither a weak nor a good signal.
        var silent = Timeline()
        silent.play(Scene(wifi: WiFiReading(at: Scene.start, state: .joined, sample: WiFiSample(at: Scene.start, interface: "en0"))), for: hour)
        #expect(silent.log == [])
    }

    @Test func noiseIsNamedWhenTheSignalItselfIsStrong() {
        var day = Timeline()
        day.play(.signal(-50, noise: -60), for: 6 * minute)
        #expect(day.log == ["0:05:00 weakWiFi"])
        #expect(day.lastText == "Radio noise is too strong in this place. Moving closer to the Wi-Fi router may help.")
    }

    @Test func outageCoversTheWeakSignal() {
        var weakAndDead = Scene.dead(.wifi).withSignal(-85)
        var day = Timeline()
        day.play(.signal(-85), for: 3 * minute)
        day.play(weakAndDead, for: hour)
        day.play(.signal(-85), for: 5 * hour)
        // The outage already blamed the signal.
        #expect(day.log == ["0:03:15 outage", "1:03:20 recovery"])

        var elsewhere = Timeline()
        weakAndDead.location = .internet
        elsewhere.play(.signal(-85), for: 3 * minute)
        elsewhere.play(weakAndDead, for: hour)
        elsewhere.play(.signal(-85), for: 5 * hour)
        // Another cause, so the signal is told too, a full wait after the recovery.
        #expect(elsewhere.log == ["0:03:15 outage", "1:03:20 recovery", "1:08:15 weakWiFi"])
    }

    // MARK: Sleep, wake and network changes

    @Test func nightOfSleepIsSilent() {
        var night = Timeline(every: 1)
        night.play(.good, for: hour)
        night.settle(after: .sleep)
        night.play(.good, for: 3)
        // The Mac wakes about every 20 minutes for background work, without a wake notice.
        for scene in [Scene.noLink(), .unmeasured, .dead(), .good, .noLink(.off), .noLink(.joined), .dead(.router), .good] {
            for seconds in [5.0, 45, 170] {
                night.skip(20 * minute)
                night.settle(after: .networkChange)
                night.play(scene, for: seconds)
            }
        }
        night.skip(20 * minute)
        night.settle(after: .wake)
        night.play(.noLink(.notJoined), for: 8)
        night.settle(after: .networkChange)
        night.play(.unmeasured, for: 40)
        night.play(.good, for: 3 * hour)
        #expect(night.log == [])
    }

    @Test func outageFromTheEveningRecoversInTheMorning() {
        var night = Timeline()
        night.play(.good, for: hour)
        night.play(.dead(.router), for: 9.5 * minute)
        night.settle(after: .sleep)
        for _ in 0..<20 {
            night.skip(20 * minute)
            // The internet is already back during the night, but nobody is there to read it.
            night.play(.good, for: minute)
        }
        #expect(night.log == ["1:00:15 outage"])
        night.settle(after: .wake)
        night.play(.unmeasured, for: 20)
        night.play(.good, for: hour)
        #expect(night.log == ["1:00:15 outage", "8:10:10 recovery"])
        #expect(night.lastText == "The internet works again. It was down for at least 9 minutes.")
    }

    @Test func outageFoundAfterAWakeIsAnnounced() {
        var day = Timeline()
        day.play(.good, for: hour)
        day.settle(after: .sleep)
        day.skip(8 * hour)
        day.settle(after: .wake)
        day.play(.noLink(), for: 5)
        day.play(.unmeasured, for: 40)
        day.play(.dead(), for: 10 * minute)
        day.play(.good, for: minute)
        #expect(day.log == ["9:01:00 outage", "9:11:05 recovery"])
        // Nobody saw when it began.
        #expect(day.lastText == "The internet works again. It was down for at least 9 minutes.")
    }

    @Test func missedWakeNoticeDoesNotSilenceBeaconForLong() {
        var day = Timeline()
        day.play(.good, for: hour)
        day.settle(after: .sleep)
        day.play(.good, for: hour)
        day.play(.dead(), for: 5 * minute)
        #expect(day.log == ["2:00:15 outage"])
        // The network was there before the sleep and not after it. Nobody saw it go.
        var train = Timeline()
        train.play(.good, for: hour)
        train.settle(after: .sleep)
        train.skip(hour)
        train.play(.noLink(), for: 2 * hour)
        #expect(train.log == [])
    }

    @Test func shortSleepAlsoNeedsTimeToSettle() {
        var day = Timeline(every: 1)
        day.play(.good, for: minute)
        day.settle(after: .sleep)
        day.skip(20)
        day.settle(after: .wake)
        day.play(.dead(), for: 25)
        day.play(.good, for: hour)
        #expect(day.log == [])
    }

    /// macOS still names the network from before the sleep, and the line in the menu can keep its
    /// place for some seconds. Neither shows that there is a link that can be lost.
    @Test(arguments: [FaultLocation.unknown, .wifi]) func networkFromBeforeTheSleepCannotBeLost(shown: FaultLocation) {
        var day = Timeline(every: 1)
        day.play(.good, for: minute)
        for _ in 0..<5 {
            day.settle(after: .sleep)
            day.skip(9)
            day.settle(after: .wake)
            day.play(Scene(location: shown, internet: nil), for: 1)
            day.loseLink(for: 2 * minute, then: .good, for: 10 * minute)
        }
        #expect(day.log == [])
        day.play(.dead(), for: minute)
        #expect(day.log == ["1:02:05 outage"])
    }

    @Test func outageThatStartsDuringANetworkChangeIsToldOnceAfterSettling() {
        var day = Timeline(every: 1)
        day.play(.good, for: 2 * minute)
        day.loseLink(for: 3, then: .unmeasured, for: 37)
        day.play(.dead(.router), for: 5 * minute)
        day.settle(after: .networkChange)
        day.play(.unmeasured, for: 8)
        day.play(.good, for: hour)
        #expect(day.log == ["0:02:55 outage", "0:08:08 recovery"])
        #expect(day.lastText == "The internet works again. It was down for about 6 minutes.")

        // The old connection was already failing. That says nothing about the new one, neither
        // while it settles nor after that.
        for wait in [0.0, 35] {
            var change = Timeline(every: 1)
            change.play(.good, for: 2 * minute)
            change.play(.dead(), for: 14)
            change.settle(after: .networkChange)
            change.play(.unmeasured, for: wait)
            change.play(.dead(), for: 14)
            change.play(.good, for: hour)
            #expect(change.log == [])
        }
    }

    @Test func networkChangesAloneAreSilentButCannotHideAnOutageForever() {
        var day = Timeline(every: 1)
        for _ in 0..<360 {
            day.settle(after: .networkChange)
            day.play(.good, for: 10)
        }
        #expect(day.log == [])
        for _ in 0..<60 {
            day.settle(after: .networkChange)
            day.play(.dead(), for: 10)
        }
        // The changes stop counting once the outage is a minute old. The last one then still has
        // its 30 seconds.
        #expect(day.log == ["1:01:30 outage"])
    }

    @Test func appThatMacOSSlowsDownStillGivesAlerts() {
        // Each step is longer than the longest gap.
        var day = Timeline(every: 45)
        day.play(.good, for: hour)
        day.play(.dead(), for: hour)
        day.play(.good, for: hour)
        #expect(day.kinds == [.outage, .recovery] && day.alert(0, isIn: hour...hour + 3 * minute))
    }

    // MARK: Clock

    @Test(arguments: [-365 * 24 * hour, -3 * hour, -5, 5, 3 * hour, 365 * 24 * hour])
    func clockJumpsNeitherCauseNorBlockAlerts(jump: TimeInterval) {
        var calm = Timeline()
        for _ in 0..<10 {
            calm.play(.signal(-80), for: 2 * minute)
            calm.play(.good, for: 10 * minute)
            calm.clockError += jump
        }
        #expect(calm.log == [])

        var day = Timeline()
        day.play(.good, for: minute)
        day.play(.dead(), for: 10)
        day.clockError += jump
        day.play(.dead(), for: 5 * minute)
        day.clockError += jump
        day.play(.good, for: hour)
        // Due after 15 seconds. A small jump forward shortens that, a large one starts it again.
        #expect(day.kinds == [.outage, .recovery] && day.alert(0, isIn: 70...115) && day.alert(1, isIn: 390...415))
        // A jump never makes an outage of five minutes look like one of hours.
        #expect(day.lastText?.contains("hour") == false)
        #expect(day.lastText?.contains("at least") == (jump > 30))
    }

    // MARK: Settings

    @Test func alertsThatWereOffAreNeverReplayed() {
        var day = Timeline()
        day.allowed = []
        day.play(.signal(-80), for: hour)
        day.play(.dead(), for: 10 * minute)
        day.allowed = Set(BeaconAlert.Kind.allCases)
        // The outage goes on, ends without news, and the weak spot is the same as before.
        day.play(.dead(), for: 10 * minute)
        day.play(.good, for: minute)
        #expect(day.log == [])
        // The silent outage was a drop. Three more make the connection unstable.
        for _ in 0..<3 { day.loseLink(for: 5, then: .good, for: 25) }
        #expect(day.log == ["1:22:05 unstable"])
        day.play(.good, for: 3 * hour)
        day.play(.dead(), for: 10 * minute)
        day.play(.good, for: hour)
        #expect(day.log == ["1:22:05 unstable", "4:22:45 outage", "4:32:50 recovery"])
    }

    @Test func turningAlertsOffAndOnDoesNotRepeatAnOutage() {
        var day = Timeline()
        day.play(.good, for: minute)
        day.play(.dead(), for: 10 * minute)
        day.allowed = []
        day.play(.dead(), for: 10 * minute)
        day.allowed = Set(BeaconAlert.Kind.allCases)
        day.play(.dead(), for: 10 * minute)
        #expect(day.log == ["0:01:15 outage"])
        day.play(.good, for: minute)
        #expect(day.log == ["0:01:15 outage", "0:31:20 recovery"])
    }

    @Test func weakWiFiCanBeTurnedOffAlone() throws {
        var day = Timeline()
        day.allowed = [.outage, .recovery, .unstable]
        day.play(.signal(-80), for: hour)
        day.play(.dead().withSignal(-80), for: 5 * minute)
        #expect(day.log == ["1:00:15 outage"])
        // Turned on in the same weak spot: nothing. In the next one: an alert, without a long wait.
        day.allowed.insert(.weakWiFi)
        day.play(.signal(-80), for: hour)
        #expect(day.log == ["1:00:15 outage", "1:05:20 recovery"])
        day.play(.good, for: 10 * minute)
        day.play(.signal(-80), for: hour)
        #expect(day.log == ["1:00:15 outage", "1:05:20 recovery", "2:19:55 weakWiFi"])
    }

    @Test func settingsAreOnUntilTurnedOffAndSurviveARestart() throws {
        let name = "AlertPolicyTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = AlertSettings(defaults: defaults)
        #expect(settings.alerts && settings.weakWiFi)
        #expect(settings.allowed == Set(BeaconAlert.Kind.allCases))
        settings.weakWiFi = false
        #expect(AlertSettings(defaults: defaults).allowed == [.outage, .recovery, .unstable])
        settings.alerts = false
        settings.weakWiFi = true
        #expect(AlertSettings(defaults: defaults).allowed == [])
        settings.alerts = true
        #expect(AlertSettings(defaults: defaults).allowed == Set(BeaconAlert.Kind.allCases))
    }

    // MARK: Around the policy

    @Test func wiFiBelowAVPNCarriesTheTraffic() {
        func identity(_ type: String, router: String? = nil) -> Identity {
            Identity(iface: nil, type: type, network: nil, bssid: nil, router: nil, rssi: nil, noise: nil, txRate: nil, channel: nil,
                     localRouter: router.map { LocalRouter(interface: $0, address: "192.0.2.1") })
        }
        let wifi = Scene.joined(rssi: -60)
        #expect(identity(NetType.wifi).usesWiFi(nil))
        #expect(identity(NetType.vpn, router: "en0").usesWiFi(wifi))
        #expect(!identity(NetType.vpn, router: "en7").usesWiFi(wifi))
        #expect(!identity(NetType.vpn).usesWiFi(WiFiReading(at: Scene.start, state: .notJoined)))
        #expect(!identity(NetType.ethernet, router: "en0").usesWiFi(wifi))
    }

    @Test func notificationsNeedAnAppBundle() {
        let app = URL(fileURLWithPath: "/Applications/Beacon.app")
        #expect(AlertDelivery.isPossible(bundle: app, identifier: "com.example.app"))
        #expect(!AlertDelivery.isPossible(bundle: app, identifier: nil))
        // The test runner has an identifier too, and a command line build is a bare file in a folder.
        #expect(!AlertDelivery.isPossible(bundle: URL(fileURLWithPath: "/usr/bin/xctest"), identifier: "com.apple.dt.xctest.tool"))
        #expect(!AlertDelivery.isPossible(bundle: Bundle.main.bundleURL, identifier: Bundle.main.bundleIdentifier))
        // The whole address: macOS 15 does not split one without slashes into its parts.
        #expect(AlertDelivery.settingsPage(for: "com.example.app")?.absoluteString
            == "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=com.example.app")
    }

    #if canImport(UserNotifications)
    /// Only a Mac can run this. The test runner has no app bundle, where the framework would end the process.
    @Test func notifierIsSafeWithoutAnAppBundleAndHasTheNamesThatMacOSCalls() {
        let notifier = Notifier()
        notifier.requestPermission()
        notifier.send(.outage(Diagnosis(location: .internet, summary: "The internet connection is down.")))
        #expect(notifier.permission == .unknown)
        for name in ["userNotificationCenter:willPresentNotification:withCompletionHandler:",
                     "userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:"] {
            #expect(notifier.responds(to: Selector(name)), "\(name)")
        }
    }
    #endif
}
