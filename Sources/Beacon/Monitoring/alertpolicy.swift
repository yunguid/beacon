import Foundation

// Decides when the connection is worth a notification. Everything here is plain values, so each
// rule can be tested with a written timeline. Sending is in UI/notifier.swift.

extension Configuration {
    /// Times and limits for notifications.
    static let alerts = AlertConfig()
}

/// Times are in seconds. When in doubt a value errs on the quiet side: an alert that cries wolf
/// gets turned off.
struct AlertConfig: Equatable, Sendable {
    /// No outage or weak Wi-Fi alert for this long after launch, wake or a network change. The
    /// health tracker ignores failures for the same time.
    var settleFor: TimeInterval = 30
    /// Once an outage is this old, a network change no longer starts the settling again. Otherwise
    /// a connection that keeps changing and never works would stay quiet forever.
    var longestSettle: TimeInterval = 60
    /// Two updates further apart than this were not watched in between: the Mac slept, the app
    /// hung or the clock was changed. The gap counts as this much time and not more.
    var longestGap: TimeInterval = 30
    /// A sleeping Mac wakes for short background work without a wake notice, so nothing is sent
    /// until that notice. After this much time without a gap the notice must have been missed.
    var sleepLimit: TimeInterval = 600

    /// How long an outage must last after the health tracker has confirmed it, which already takes
    /// 10 to 35 seconds.
    var outageAfter: TimeInterval = 15
    /// macOS opens its own login window, so this alert is for a user who closed or missed it.
    var loginPageAfter: TimeInterval = 120
    /// How long an outage must last when the connection already dropped once within `dropWindow`.
    /// Each further drop doubles it, up to `unstableDrops`: 3, 6, 12 and 24 minutes. Without this
    /// a connection that fails for ten minutes in every half hour sends almost 100 alerts a day.
    var repeatedOutageAfter: TimeInterval = 180
    /// How long the internet must work before an outage is over. This is longer than one round of
    /// website checks (10 seconds), because pings can answer where no website opens.
    var steadyAfter: TimeInterval = 20

    /// This many drops within `dropWindow` make a connection unstable.
    var unstableDrops = 4
    var dropWindow: TimeInterval = 2 * 3600

    /// Weak signal needed for an alert. Better moments count backwards, so a signal at the limit
    /// between two ratings stays quiet.
    var weakAfter: TimeInterval = 300
    /// Shortest time between two alerts about weak Wi-Fi, and between two about an unstable
    /// connection. It is about one working day.
    var repeatAfter: TimeInterval = 8 * 3600

    /// Most alerts within one hour. Only the recovery of an announced outage may go over it.
    var hourlyLimit = 4
}

// MARK: - Alerts

struct BeaconAlert: Equatable, Sendable {
    enum Kind: String, CaseIterable, Sendable { case outage, recovery, unstable, weakWiFi }

    var kind: Kind
    var title: String
    var body: String
    var playsSound = false

    /// A new notification replaces an older one with the same identifier. Notification Center
    /// therefore shows only the latest news about the connection, and the recovery takes the
    /// place of its outage.
    var identifier: String { kind == .weakWiFi ? "weak-wifi" : "connection" }
}

extension BeaconAlert {
    static func outage(_ location: FaultLocation) -> Self {
        let title = "No internet connection"
        switch location {
        case .offline:
            return Self(kind: .outage, title: "No network connection",
                        body: "This Mac lost its network and has not found another one.")
        case .loginPage:
            return Self(kind: .outage, title: "Login needed",
                        body: "This network wants you to log in before you can use the internet.")
        case .wifi:
            return Self(kind: .outage, title: title,
                        body: "Wi-Fi is the likely cause. Moving closer to the Wi-Fi router may help.")
        case .router:
            return Self(kind: .outage, title: title,
                        body: "The router does not answer. It may be off or restarting.")
        case .internet:
            return Self(kind: .outage, title: title,
                        body: "The router answers, but the internet behind it does not. The provider is the likely cause.")
        case .dns:
            return Self(kind: .outage, title: title,
                        body: "Website names cannot be looked up. The DNS server is the likely cause.")
        case .none, .unknown:
            return Self(kind: .outage, title: title, body: "The cause is not known yet.")
        }
    }

    /// `atLeast`: part of the outage was not watched, so its true length is not known.
    static func recovery(after length: TimeInterval, atLeast: Bool) -> Self {
        let duration: String?
        if length >= 60 {
            let minutes = Int((length / 60).rounded(atLeast ? .down : .toNearestOrAwayFromZero))
            duration = "\(atLeast ? "at least" : "about") \(spoken(minutes: minutes))"
        } else {
            duration = atLeast ? nil : "less than a minute"
        }
        return Self(kind: .recovery, title: "Back online",
                    body: "The internet works again." + (duration.map { " It was down for \($0)." } ?? ""))
    }

    static func unstable(drops: Int, within span: TimeInterval, weakWiFi: Bool) -> Self {
        Self(kind: .unstable, title: "Connection keeps dropping",
             body: "It was lost \(drops) times within \(spoken(minutes: max(1, Int((span / 60).rounded(.up)))))."
                + (weakWiFi ? " The weak Wi-Fi signal is the likely cause." : ""))
    }

    static func weakWiFi(_ sample: WiFiSample) -> Self {
        // Noise can only lower a rating. A signal that is weak without it is weak from distance or walls.
        let isFaint = SignalQuality.rate(rssi: sample.rssi, noise: nil) == .weak
        return Self(kind: .weakWiFi, title: "Weak Wi-Fi signal",
                    body: (isFaint ? "The signal is weak in this place." : "Radio noise is too strong in this place.")
                        + " Moving closer to the Wi-Fi router may help.")
    }

    /// "1 minute", "12 minutes", "2 hours 5 minutes".
    private static func spoken(minutes: Int) -> String {
        func count(_ n: Int, _ unit: String) -> String { "\(n) \(unit)\(n == 1 ? "" : "s")" }
        let hours = minutes / 60, rest = minutes % 60
        if hours == 0 { return count(minutes, "minute") }
        return count(hours, "hour") + (rest == 0 ? "" : " " + count(rest, "minute"))
    }
}

// MARK: - Policy

/// Turns measurements into alerts. Call `update` every 1 to 10 seconds, also while alerts are
/// turned off, and `settle` on sleep, wake and network changes.
struct AlertPolicy {
    enum Interruption: Sendable { case sleep, wake, networkChange }

    /// Losing something that was never there is not an outage, so a Mac that starts or wakes up
    /// without a network stays quiet.
    private enum Link { case notSeen, present, lost }

    /// The time without working internet that is going on now.
    private struct Outage {
        enum Notice { case pending, announced, turnedOff }
        var notice = Notice.pending
        /// Watched time since the first sign of it.
        var age: TimeInterval = 0
        /// Its age at the last sign of it. Time after that without a measurement is not counted,
        /// because the internet may already have worked.
        var length: TimeInterval = 0
        /// The start or another part of it was not watched, so the length is a minimum.
        var partlyUnseen: Bool
        /// Its end is no further drop.
        var countedAsDrop = false
    }

    /// Keeps an alert from being repeated while its problem goes on, or soon after.
    private struct RepeatGuard {
        /// The user knows about this problem, or had the alert turned off when it was due.
        var handled = false
        var sentAt: TimeInterval?
        mutating func note(sent: Bool, at now: TimeInterval) {
            handled = true
            if sent { sentAt = now }
        }
        func allows(at now: TimeInterval, after pause: TimeInterval) -> Bool {
            !handled && (sentAt.map { now - $0 >= pause } ?? true)
        }
    }

    private let config: AlertConfig

    /// Seconds since the first update. Setting the clock back cannot turn it back.
    private var now: TimeInterval = 0
    private var last: Date?
    /// The next update starts the quiet time.
    private var mustSettle = true
    private var quietUntil: TimeInterval = 0
    /// Time without a gap since the sleep notice. nil while awake.
    private var asleepFor: TimeInterval?

    private var link = Link.notSeen
    /// How long something else than Wi-Fi has carried the traffic, such as a cable.
    private var wiredFor: TimeInterval?
    private var hasWorked = false
    private var downFor: TimeInterval?
    private var upFor: TimeInterval?
    private var outage: Outage?
    private var weakFor: TimeInterval = 0

    /// Whether the internet worked at the last update. nil when nothing shows it, which counts
    /// neither as good nor as bad. The outages in the history follow the same answer.
    private(set) var internetWorks: Bool?
    /// No wake notice has come since the sleep notice.
    var isAsleep: Bool { asleepFor != nil }

    private var drops: [TimeInterval] = []
    private var sent: [TimeInterval] = []
    private var unstable = RepeatGuard()
    private var weak = RepeatGuard()

    init(config: AlertConfig = Configuration.alerts) { self.config = config }

    /// Makes the policy wait until the connection has had time to settle.
    mutating func settle(after interruption: Interruption) {
        switch interruption {
        case .sleep:
            asleepFor = 0
        case .wake:
            asleepFor = nil
            forget()
            mustSettle = true
        case .networkChange:
            guard (outage?.age ?? 0) < config.longestSettle else { return }
            downFor = nil
            mustSettle = true
        }
    }

    /// macOS has just reported a new link. Nothing about that one is from before a sleep.
    /// - Parameter isAnother: it belongs to another network than the last one, or to a cable or a
    ///   VPN. That is a change and not a drop.
    mutating func joined(isAnother: Bool) {
        if isAnother, link == .lost { forget() }
        if link == .notSeen { link = .present }
    }

    /// - Parameters:
    ///   - internet: the health report that the fault finder got. The diagnosis names the place of
    ///     a fault, which can also be a slow or lossy connection. Only the report says whether the
    ///     internet is confirmed unreachable.
    ///   - wifi: a reading of this moment, see `WiFiReading.ifRecent`.
    ///   - wifiInUse: Wi-Fi carries the traffic, see `Identity.usesWiFi`.
    ///   - hasNetwork: macOS names a network, so the Mac has an address and a route.
    ///   - allowed: `AlertSettings.allowed`. An alert that comes due while it is turned off is
    ///     dropped, so turning alerts on never replays an old one.
    mutating func update(diagnosis: Diagnosis, internet: HealthReport?, wifi: WiFiReading?, wifiInUse: Bool,
                         hasNetwork: Bool, allowed: Set<BeaconAlert.Kind>, at date: Date) -> [BeaconAlert] {
        let step = advance(to: date)
        internetWorks = nil
        guard isAwake(after: step) else { return [] }
        if mustSettle {
            mustSettle = false
            quietUntil = now + config.settleFor
        }

        let quality = wifiInUse ? wifi?.sample?.quality : nil
        let linkReturned = followLink(isThere: hasLink(diagnosis.location, internet, hasNetwork: hasNetwork), wifi,
                                      inUse: wifiInUse, step: step)
        let works = answer(diagnosis.location, internet)
        internetWorks = works
        let ended = followOutage(works, at: diagnosis.location, step: step)
        followSignal(quality, inUse: wifiInUse, step: step)

        guard let alert = dueAlert(works: works, linkReturned: linkReturned, ended: ended,
                                   location: diagnosis.location, quality: quality, sample: wifi?.sample) else { return [] }
        let isSent = allowed.contains(alert.kind)
        if isSent { sent.append(now) }
        switch alert.kind {
        case .outage: outage?.notice = isSent ? .announced : .turnedOff
        case .recovery: break
        case .unstable: unstable.note(sent: isSent, at: now)
        case .weakWiFi: weak.note(sent: isSent, at: now)
        }
        let blamesSignal = alert.kind == .outage ? diagnosis.location == .wifi : alert.kind == .unstable && quality == .weak
        if isSent, blamesSignal {
            // The user knows. A second alert that says the same needs a better signal in between.
            weak.note(sent: true, at: now)
            weakFor = config.weakAfter
        }
        return isSent ? [alert] : []
    }

    // MARK: Rules

    private func dueAlert(works: Bool?, linkReturned: Bool, ended: Outage?, location: FaultLocation,
                          quality: SignalQuality?, sample: WiFiSample?) -> BeaconAlert? {
        if let ended, ended.notice == .announced {
            return .recovery(after: ended.length, atLeast: ended.partlyUnseen)
        }
        guard sent.count < config.hourlyLimit else { return nil }
        // During an announced outage the user waits for its end, not for more bad news.
        if linkReturned || ended != nil, outage?.notice != .announced, drops.count >= config.unstableDrops,
           unstable.allows(at: now, after: config.repeatAfter) {
            return .unstable(drops: drops.count, within: now - drops[0], weakWiFi: quality == .weak)
        }
        guard now >= quietUntil else { return nil }
        if works == false, outage?.notice == .pending, downFor.reached(patience(for: location)) {
            return .outage(location)
        }
        if quality == .weak, let sample, weakFor >= config.weakAfter, weak.allows(at: now, after: config.repeatAfter) {
            return .weakWiFi(sample)
        }
        return nil
    }

    /// How long an outage must last before it is announced.
    private func patience(for location: FaultLocation) -> TimeInterval {
        let earlierDrops = min(config.unstableDrops, drops.count - (outage?.countedAsDrop == true ? 1 : 0))
        guard earlierDrops > 0 else { return location == .loginPage ? config.loginPageAfter : config.outageAfter }
        return config.repeatedOutageAfter * pow(2, Double(earlierDrops - 1))
    }

    /// Returns the watched time since the last update.
    private mutating func advance(to date: Date) -> TimeInterval {
        let step = max(0, date.timeIntervalSince(last ?? date))
        last = date
        now += step
        // Copies, because the closures must not read `self` while a part of it changes.
        let now = now, dropWindow = config.dropWindow
        drops.removeAll { now - $0 >= dropWindow }
        sent.removeAll { now - $0 >= 3600 }
        if drops.isEmpty { unstable.handled = false }
        guard step > config.longestGap else { return step }
        outage?.partlyUnseen = true
        if asleepFor == nil { settle(after: .networkChange) } else { asleepFor = 0 }
        return config.longestGap
    }

    private mutating func isAwake(after step: TimeInterval) -> Bool {
        guard let watched = asleepFor else { return true }
        asleepFor = watched + step
        guard watched + step >= config.sleepLimit else { return false }
        settle(after: .wake)
        return true
    }

    /// nil when it is not known. Wi-Fi joins some seconds before the Mac has an address, and only
    /// then `joined` tells which network it is. Right after a wake macOS still names the network from
    /// before the sleep. That one may be gone until something is measured over it.
    private func hasLink(_ location: FaultLocation, _ internet: HealthReport?, hasNetwork: Bool) -> Bool? {
        if location == .offline { return false }
        let isKnown = link != .notSeen || internet != nil || location == .loginPage
        return hasNetwork && isKnown ? true : nil
    }

    /// Returns whether a lost link has just come back.
    private mutating func followLink(isThere: Bool?, _ wifi: WiFiReading?, inUse: Bool, step: TimeInterval) -> Bool {
        guard let isThere else { return false }
        if !isThere {
            if wifi?.state == .off, !wiredFor.reached(config.settleFor) {
                // Wi-Fi was turned off on purpose. The radio and the link are read at different
                // moments. So the link may already have been taken for lost, or the radio may
                // have been off for a moment while the link still seemed to be there.
                forget()
            } else if link == .present {
                // Without an answer about the radio too. An alert waits longer than any slow answer.
                link = .lost
            }
            return false
        }
        if inUse { wiredFor = nil } else { wiredFor.extend(by: step) }
        let returned = link == .lost
        link = .present
        if returned {
            // Each time without a link counts for itself. A link that comes and goes is then
            // unstable, and not one long outage.
            downFor = nil
            outage?.countedAsDrop = true
            // Wi-Fi can need more than one attempt after a wake. What did not work yet cannot drop.
            if hasWorked { drops.append(now) }
        }
        return returned
    }

    /// The table "Is the internet down" in the docs.
    private func answer(_ location: FaultLocation, _ internet: HealthReport?) -> Bool? {
        if location == .offline { return link == .lost ? false : nil }
        // Websites that load weigh more than a login page. Some networks only block the check for one.
        guard let internet else { return location == .loginPage ? false : nil }
        if !internet.internetReachable { return false }
        // A missing latency is no reason for doubt: some networks block pings and load websites.
        return internet.websitesFailing ? nil : true
    }

    /// Returns the outage that has just ended.
    private mutating func followOutage(_ works: Bool?, at location: FaultLocation, step: TimeInterval) -> Outage? {
        if link != .notSeen { outage?.age += step }
        switch works {
        case true?:
            hasWorked = true
            downFor = nil
            upFor.extend(by: step)
        case false?:
            upFor = nil
            downFor.extend(by: step)
            // Some networks ask for a new login after each sleep. Nothing has dropped then.
            var current = outage ?? Outage(partlyUnseen: !hasWorked, countedAsDrop: !hasWorked && location == .loginPage)
            current.length = current.age
            outage = current
        case nil:
            break
        }
        guard upFor.reached(config.steadyAfter), let ended = outage else { return nil }
        outage = nil
        if !ended.countedAsDrop { drops.append(now) }
        return ended
    }

    private mutating func followSignal(_ quality: SignalQuality?, inUse: Bool, step: TimeInterval) {
        if !weak.handled, !inUse || outage != nil {
            // During an outage the signal is not the news. Afterwards it gets a new full wait.
            weakFor = 0
            return
        }
        switch quality {
        case nil: break
        case .weak?: weakFor = min(config.weakAfter, weakFor + step)
        // Only a really better signal makes a second alert possible.
        case .fair? where weak.handled: break
        case .fair?, .good?, .excellent?: weakFor = max(0, weakFor - step)
        }
        if weakFor == 0 { weak.handled = false }
    }

    /// Nothing seen so far counts any more. An announced outage stays open for its recovery.
    private mutating func forget() {
        link = .notSeen
        wiredFor = nil
        hasWorked = false
        downFor = nil
        upFor = nil
        if !weak.handled { weakFor = 0 }
        if outage?.notice == .announced { outage?.partlyUnseen = true } else { outage = nil }
    }
}

private extension Optional where Wrapped == TimeInterval {
    /// Counts from the first update that shows something. The time before it is not known.
    mutating func extend(by step: TimeInterval) { self = map { $0 + step } ?? 0 }
    func reached(_ limit: TimeInterval) -> Bool { map { $0 >= limit } ?? false }
}

extension Identity {
    /// Whether Wi-Fi carries the traffic, also below a VPN.
    func usesWiFi(_ wifi: WiFiReading?) -> Bool {
        if type == NetType.wifi { return true }
        guard type == NetType.vpn, let interface = wifi?.sample?.interface else { return false }
        return localRouter?.interface == interface
    }
}

// MARK: - Settings

/// The user's choices. Alerts are on until they are turned off.
struct AlertSettings {
    var defaults: UserDefaults = .standard

    /// All alerts, with weak Wi-Fi among them.
    var alerts: Bool {
        get { defaults.object(forKey: "showAlerts") as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: "showAlerts") }
    }
    var weakWiFi: Bool {
        get { defaults.object(forKey: "showWeakWiFiAlerts") as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: "showWeakWiFiAlerts") }
    }
    var allowed: Set<BeaconAlert.Kind> {
        guard alerts else { return [] }
        return Set(BeaconAlert.Kind.allCases).subtracting(weakWiFi ? [] : [.weakWiFi])
    }
}

// MARK: - Delivery

/// What the user allowed in macOS. `unknown` until macOS has answered.
enum AlertPermission: Sendable { case unknown, notAsked, allowed, blocked }

enum AlertDelivery {
    /// `UNUserNotificationCenter.current()` raises an exception, and so ends the process, without
    /// an app bundle. A bundle identifier is not enough as a test, because `xctest` has one too.
    static func isPossible(bundle: URL, identifier: String?) -> Bool {
        identifier != nil && bundle.pathExtension == "app"
    }

    /// The Notifications page of System Settings, opened at this app. Apple does not document this
    /// address, so a later macOS may open another page.
    static func settingsPage(for identifier: String) -> URL? {
        URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(identifier)")
    }
}
