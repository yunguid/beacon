// Names the likely place of a problem: the link to the router, or the internet connection beyond it.
//
// Every internet probe also crosses the link to the router, so comparing the two paths decides:
//   1. The internet path is fine: no fault, however badly the router answers its own probes.
//   2. At least half of the loss or delay is on the link: the fault is there.
//   3. Less than half is on the link: the fault is beyond the router.
// Without enough evidence the answer is `unknown`, because a wrong answer is worse than "not sure".
// The decision table is in the docs, and FaultFinderTests follows it row by row.

import Foundation

struct FaultFinderConfig: Equatable, Sendable {
    /// Loss that counts as a problem. One lost internet ping reads as just under 3%.
    var loss = 0.03
    /// Part of the health score that delay and jitter may take away before they count as a problem.
    var delayPenalty = 0.10
    /// A known problem ends at this part of the limit at which it starts. With one limit for both, a
    /// value near it would switch the line on and off.
    var endShare = 0.6
    /// The fault is on the link to the router if at least this part of the loss or delay is there.
    var share = 0.5
    /// How clear the loss must be before it names a place, in the unit of the reports. One lost router
    /// probe reads as 0.13. The router gets one probe where the internet gets five, so with a smaller
    /// value chance would decide too often. With a larger one the answer takes longer.
    var margin = 0.35
    /// Loss from which on lookups can fail because their packets get lost. With less it is DNS that
    /// fails: lookups are sent again after some seconds, and interruptions that long cost more pings.
    var lookupLoss = 0.10
    /// The usual loss of the router is an average in which older loss counts half after this time.
    var ownLossHalfLife: TimeInterval = 180
    /// An answer must be the same for this long before the line changes. Outages show at once.
    var holdFor: TimeInterval = 10
    /// After a longer gap between updates the Mac was asleep, and what happened before no longer
    /// counts. Radio readings that are older are not used either.
    var maxAge: TimeInterval = 30
}

extension Configuration {
    /// Limits and timing for naming the place of a problem.
    static let faultFinder = FaultFinderConfig()
}

extension DiagnosisInput {
    /// A Mac can have joined Wi-Fi while a cable carries the traffic, and a VPN hides which of the
    /// two it is. The reading of a joined radio is used only if the traffic goes through that radio.
    init(identity: Identity, wifi: WiFiReading?, router: HealthReport?, internet: HealthReport?, loginPage: Bool?) {
        let isVPN = identity.type == NetType.vpn
        let carrier = isVPN ? identity.localRouter?.interface : identity.iface
        let isOther = (isVPN || identity.type == NetType.wifi) && wifi?.state == .joined
            && wifi?.sample?.interface != carrier
        self.init(connectionType: identity.type, wifi: isOther ? nil : wifi, router: router,
                  internet: internet, loginPage: loginPage)
    }
}

// MARK: - The decision table

enum FaultFinder {
    /// The most likely place for one set of measurements, taken at its word. The menu shows the answer
    /// of `DiagnosisTracker`, which waits until a problem has lasted and the loss is clear.
    static func diagnose(_ input: DiagnosisInput, config: FaultFinderConfig = Configuration.faultFinder) -> Diagnosis {
        describe(find(input, config: config), input)
    }
    static func find(_ input: DiagnosisInput, config: FaultFinderConfig = Configuration.faultFinder) -> Row {
        let internet = input.internet?.loss ?? 0, router = input.router?.loss ?? 0
        let side: Side? = internet < config.loss ? nil : router >= internet * config.share ? .link : .beyond
        return find(input, lossSide: side, newLoss: internet, config: config)
    }

    /// The rows of the decision table.
    enum Row: CaseIterable {
        case wifiOff, notJoined, noRoute, noConnection, loginPage
        case onlyIPv6, namesFail, internetDown, downUnclear, rechecking
        case healthy, weakSignal, routerLink, localUnclear, internetPoor, unclear
        case unanswered, measuring

        var location: FaultLocation {
            switch self {
            case .wifiOff, .notJoined, .noRoute, .noConnection: return .offline
            case .loginPage: return .loginPage
            case .healthy: return .none
            case .weakSignal: return .wifi
            case .routerLink: return .router
            case .namesFail: return .dns
            case .onlyIPv6, .internetDown, .internetPoor: return .internet
            case .localUnclear, .downUnclear, .unclear, .rechecking, .unanswered, .measuring: return .unknown
            }
        }

        /// The answers that compare the two paths.
        var hasPlace: Bool { [.weakSignal, .routerLink, .localUnclear, .internetPoor].contains(self) }
        var isProblem: Bool { hasPlace || self == .unclear }
        /// What macOS reports about the link now.
        var isLinkState: Bool { [.wifiOff, .notJoined, .noConnection].contains(self) }
        /// What macOS or a website check reports now. These show at once.
        var isReported: Bool {
            isLinkState || [.onlyIPv6, .namesFail, .internetDown, .downUnclear, .rechecking].contains(self)
        }
    }

    enum Side { case link, beyond }

    /// The first row that fits.
    /// - Parameters:
    ///   - lossSide: where most packets get lost. nil while that is open.
    ///   - newLoss: internet loss since the last outage. What a report still holds from before is over.
    ///   - isKnown: the line already shows a problem.
    static func find(_ input: DiagnosisInput, lossSide: Side?, newLoss: Double, isKnown: Bool = false,
                     config: FaultFinderConfig = Configuration.faultFinder) -> Row {
        if let row = missingLink(input) { return row }
        let answers = input.internet.map { !$0.isDown && !$0.websitesFailing && $0.latencyMs != nil } ?? false
        // Some networks only change plain web pages, so a login page counts while nothing beyond it works.
        if input.loginPage == true, !answers { return .loginPage }
        guard let internet = input.internet else { return .measuring }
        if internet.isDown { return outage(input, internet, lossSide, config) }
        if internet.websitesFailing { return .rechecking }
        guard answers else { return .unanswered }

        let ease = isKnown ? config.endShare : 1
        let isLossy = min(internet.loss, newLoss) >= config.loss * ease
        let isSlow = internet.delayPenalty >= config.delayPenalty * ease
        guard isLossy || isSlow else { return internet.loss < config.loss ? .healthy : .measuring }
        guard let router = input.router else { return .unclear }
        // HTTPS sends lost packets again, so its loss does not confirm that of the router.
        let isLinkLossy = isLossy && lossSide == .link && internet.latencySources != [.http]
        let isLinkSlow = isSlow && router.delayMs >= internet.delayMs * config.share
        // The link comes first, because its fault hides what is behind it.
        if isLinkLossy || isLinkSlow { return localRow(input) }
        // Some VPNs send lost packets again too. Then loss on the link shows as delay behind it.
        let isBeyond = isLossy && lossSide == .beyond || isSlow && router.loss < config.loss
        return isBeyond ? .internetPoor : .unclear
    }

    private static func missingLink(_ input: DiagnosisInput) -> Row? {
        let state = input.wifi?.state
        if input.connectionType == NetType.offline {
            switch state {
            case .off: return .wifiOff
            case .notJoined: return .notJoined
            case .joined: return .noRoute
            case .noAdapter, nil: return .noConnection
            }
        }
        // The radio is read more often than the routes, so it can be the first to know.
        guard input.connectionType == NetType.wifi else { return nil }
        if state == .off { return .wifiOff }
        // Answers from the internet outweigh a radio that says it has not joined.
        let answered = input.internet.map { $0.internetReachable && $0.latencyMs != nil } ?? false
        return state == .notJoined && !answered ? .notJoined : nil
    }

    private static func outage(_ input: DiagnosisInput, _ internet: HealthReport, _ lossSide: Side?, _ config: FaultFinderConfig) -> Row {
        // Websites load over IPv6 through the same link and router.
        if internet.ipv4Unavailable, internet.ipv6Reachable { return .onlyIPv6 }
        // So do pings that still answer.
        if internet.dnsFailing, internet.loss < config.lookupLoss { return .namesFail }
        guard let router = input.router else { return .downUnclear }
        // Pings that still come back have crossed the link, so then the router loses only its own probes.
        let pingsWork = internet.latencySources == [.icmp] && internet.loss < config.loss
        if router.loss < config.loss || pingsWork { return .internetDown }
        // Nothing gets through to the internet, so its loss is 1 even before the report says so.
        return router.loss >= config.share || lossSide == .link ? localRow(input) : .downUnclear
    }

    // MARK: The link to the router

    private enum Link { case wifi, phone, cable, unknown }

    private static func link(_ input: DiagnosisInput) -> Link {
        switch input.connectionType {
        case NetType.wifi: return .wifi
        case NetType.tether: return .phone
        case NetType.ethernet: return .cable
        case NetType.vpn: return input.wifi?.state == .joined ? .wifi : .unknown
        default: return .unknown
        }
    }

    private static func localRow(_ input: DiagnosisInput) -> Row {
        switch link(input) {
        case .phone, .cable: return .routerLink
        case .unknown: return .localUnclear
        case .wifi:
            switch input.wifi?.sample?.quality {
            case .weak: return .weakSignal
            // Fair is enough for a quiet channel, but not for a busy one. That leaves both causes open.
            case .fair, nil: return .localUnclear
            case .good, .excellent: return .routerLink
            }
        }
    }

    // MARK: Text

    static func describe(_ row: Row, _ input: DiagnosisInput) -> Diagnosis {
        Diagnosis(location: row.location, summary: summary(row, input), evidence: evidence(row, input))
    }

    /// One sentence for the problem and, where there is an obvious one, one for the action.
    private static func summary(_ row: Row, _ input: DiagnosisInput) -> String {
        let link = link(input), isVPN = input.connectionType == NetType.vpn
        switch row {
        case .wifiOff: return "Wi-Fi is off. Turn it on to connect."
        case .notJoined: return "Wi-Fi is not connected to a network. Choose one to connect."
        case .noRoute: return "Wi-Fi is connected, but the network gives no access. Turn Wi-Fi off and on."
        case .noConnection:
            return "No network connection. " + (input.wifi == nil ? "Check Wi-Fi or the cable." : "Check the cable.")
        case .loginPage: return "This network needs a login. Open a browser to sign in."
        case .healthy: return "No problem found."
        case .weakSignal: return "The Wi-Fi signal is weak. Move closer to the router."
        case .routerLink:
            switch link {
            case .phone: return "The connection to the phone is unstable. Reconnect the phone."
            case .cable: return "The connection to the router is unstable. Check the cable, then restart the router."
            case .wifi, .unknown: return "The Wi-Fi signal is good, but the router responds badly. Restart the router."
            }
        case .localUnclear:
            return "The problem is between this Mac and the router." + (link == .wifi ? " Move closer to the router." : "")
        case .namesFail: return "DNS is not working, so websites do not open. " + (isVPN ? "Try without the VPN." : "Restart the router.")
        case .onlyIPv6: return "Only IPv6 works, so many websites do not open. " + (isVPN ? "Try without the VPN." : "Restart the router.")
        case .internetDown:
            if isVPN { return "The internet connection or the VPN is down. Try without the VPN." }
            return link == .phone ? "The phone has no internet access. Check its mobile signal."
                : "The internet connection is down. Restart the modem or ask your provider."
        case .downUnclear:
            if isVPN { return "The router, the internet connection or the VPN is down. Try without the VPN." }
            return link == .phone ? "The phone or its internet access is down. Check its mobile signal."
                : "The router or the internet connection is down. Restart the router."
        case .internetPoor:
            if isVPN { return "The internet connection or the VPN is poor. Try without the VPN." }
            return link == .phone ? "The phone's internet connection is poor. Check its mobile signal."
                : "The internet connection is poor. Pause large downloads and uploads."
        case .unclear: return "The connection has problems. The cause is not clear yet."
        case .rechecking: return "Websites did not load. Checking again."
        case .unanswered: return "The quality of this connection cannot be measured."
        case .measuring: return "Checking the connection."
        }
    }

    /// What the answer rests on: the same kind of value for both paths, and the signal between them.
    private static func evidence(_ row: Row, _ input: DiagnosisInput) -> [String] {
        guard row.location != .offline else { return [] }
        var lines: [String] = []
        if let internet = input.internet {
            if internet.ipv4Unavailable, internet.ipv6Reachable { lines.append("Websites load only over IPv6") }
            else if internet.isDown { lines.append("No website loads") }
        }
        if row == .unanswered { return lines + ["Pings get no answer"] }
        // The value that costs the whole path the most health, for both paths. An outage is always loss.
        let whole = input.internet ?? input.router
        let isDelay = whole.map { !$0.isDown && $0.delayCost > $0.lossCost } ?? false
        let isJitter = whole.map { ($0.jitterMs ?? 0) > ($0.latencyMs ?? 0) / 2 } ?? false
        func value(_ report: HealthReport) -> String? {
            if isDelay { return number(isJitter ? report.jitterMs : report.latencyMs).map { "\(isJitter ? "jitter" : "delay") \($0) ms" } }
            // A report made before enough probes ran holds a loss of zero that nobody measured.
            return report.latencyMs == nil && report.loss == 0 ? nil : number(report.loss * 100).map { "loss \($0)%" }
        }
        let nearest = link(input) == .phone ? "Phone" : "Router"
        if let value = input.internet.flatMap(value) { lines.append("Internet \(value)") }
        if let router = input.router { if let value = value(router) { lines.append("\(nearest) \(value)") } }
        else if input.internet != nil { lines.append("\(nearest) not measured") }
        if link(input) == .wifi, let sample = input.wifi?.sample, let rssi = sample.rssi {
            lines.append("Signal \(rssi) dBm" + (sample.noise.map { ", noise \($0) dBm" } ?? ""))
        }
        return lines
    }

    /// Rounded like the rows below, which use "%.0f".
    private static func number(_ value: Double?) -> Int? { value.flatMap { Int(exactly: $0.rounded(.toNearestOrEven)) } }
}

private extension HealthReport {
    var isDown: Bool { ipv4Unavailable || !internetReachable }
    /// The part of the delay budget that depends on the network.
    var delayMs: Double { (latencyMs ?? 0) / 2 + (jitterMs ?? 0) }
    var delayCost: Double { Health.delayCost(latencyMs: latencyMs ?? 0, jitterMs: jitterMs ?? 0) }
    var delayPenalty: Double { 1 - exp2(-delayCost) }
    var lossCost: Double { max(0, loss - Health.freeLoss) / Health.lossHalfScale }
}

// MARK: - The line in the menu

/// Keeps the line steady. What macOS reports and an outage show at once. Any other answer must last,
/// and loss names a place only when it is clear on which side of the router the packets get lost.
struct DiagnosisTracker {
    private typealias Row = FaultFinder.Row

    let config: FaultFinderConfig
    init(config: FaultFinderConfig = Configuration.faultFinder) { self.config = config }

    private var last: (at: Date, input: DiagnosisInput)?
    private var shown = Row.measuring
    /// The latest answer that differs from the shown one, and since when.
    private var next: (row: Row, since: Date)?
    /// Router loss minus the `share` of the internet loss, added up. Above 0 the packets get lost on
    /// the link, below 0 beyond it. It stops at the margin, so a fault that moves is noticed soon.
    private var balance = 0.0
    /// The side that was clear last. It holds until the balance is on the other side.
    private var lossSide: FaultFinder.Side?
    /// Internet loss since the last outage or change of the signal.
    private var newLoss = 0.0
    private var restarted = Date.distantPast
    /// When there was loss last. A bit later the balance starts again from zero.
    private var lastLossy = Date.distantPast
    /// The usual loss of the router while the internet is fine. Some routers drop many probes that are
    /// sent to them. During a problem nothing can tell that from loss on the link.
    private var ownLoss = 0.0
    /// The signal that belongs to the balance. nil until it was clearly good or weak.
    private var isWeak: Bool?

    /// The diagnosis to show. Call it with every new report or reading, every 1 to 10 seconds.
    mutating func update(_ input: DiagnosisInput, at now: Date) -> Diagnosis {
        var input = input
        if let reading = input.wifi, abs(now.timeIntervalSince(reading.at)) > config.maxAge { input.wifi = nil }
        var elapsed = last.map { now.timeIntervalSince($0.at) } ?? 0
        if last?.input.connectionType != input.connectionType || !(0...config.maxAge).contains(elapsed) {
            // The router can still be the same one, for example after sleep or behind a VPN.
            let usual = ownLoss
            self = Self(config: config)
            ownLoss = usual
            // A lost router probe is known before a lost ping, so the first ones must count too.
            lastLossy = now
            elapsed = 0
        }
        weigh(input, for: elapsed, at: now)

        var trusted = input
        if ownLoss >= config.loss { trusted.router = nil }
        let row = FaultFinder.find(trusted, lossSide: lossSide, newLoss: newLoss, isKnown: shown.isProblem, config: config)
        choose(row, input.internet, at: now)

        // Only pings show all loss. HTTPS and some VPNs hide it.
        if row == .healthy, let router = input.router, input.internet?.latencySources == [.icmp], input.connectionType != NetType.vpn {
            ownLoss += (router.loss - ownLoss) * (1 - exp2(-elapsed / config.ownLossHalfLife))
        }
        last = (now, input)
        return FaultFinder.describe(shown, input)
    }

    /// The shown answer with these reports as its evidence. nil until the first update.
    func diagnosis(internet: HealthReport?, router: HealthReport?) -> Diagnosis? {
        guard var input = last?.input else { return nil }
        input.internet = internet; input.router = router
        return FaultFinder.describe(shown, input)
    }

    /// Adds the loss since the last update to the balance.
    private mutating func weigh(_ input: DiagnosisInput, for elapsed: TimeInterval, at now: Date) {
        if let quality = input.wifi?.sample?.quality, quality != .fair {
            // Loss with another signal says nothing about this one, for example after moving closer.
            if isWeak == (quality != .weak) { balance = 0; lossSide = nil; newLoss = 0; restarted = now }
            isWeak = quality == .weak
        }
        guard let internet = input.internet else { return }
        if internet.isDown { newLoss = 0; restarted = now }
        // A ping counts as lost only after eight seconds, so the first news is still about the time before.
        guard internet.isDown || now.timeIntervalSince(restarted) >= config.holdFor else { return }
        // A report covers the last minute, and older loss counts half after 15 seconds. The rest is new.
        func new(_ loss: Double, _ before: Double?) -> Double { loss - (before ?? 0) * exp2(-elapsed / Health.recencyHalfLife) }
        let lost = new(internet.loss, last?.input.internet?.loss)
        if !internet.isDown {
            newLoss += lost
            // Loss that has ended says nothing about the next one. So a lost packet now and then never adds up.
            if min(internet.loss, newLoss) >= config.loss * config.endShare { lastLossy = now }
            if now.timeIntervalSince(lastLossy) >= config.holdFor { balance = 0; lossSide = nil; return }
        }
        guard let router = input.router else { return }
        balance += new(router.loss, last?.input.router?.loss) - lost * config.share
        balance = min(max(balance, -config.margin), config.margin)
        if balance == config.margin { lossSide = .link }
        else if balance == -config.margin { lossSide = .beyond }
        else if lossSide == (balance < 0 ? .link : .beyond) { lossSide = nil }
    }

    private mutating func choose(_ row: Row, _ internet: HealthReport?, at now: Date) {
        if row == shown { next = nil; return }
        if next?.row != row { next = (row, now) }
        if let next, now.timeIntervalSince(next.since) >= config.holdFor {
            shown = row
        } else if row.isLinkState || shown.isLinkState {
            // The Wi-Fi row changes at the same moment and must not contradict this one.
            shown = row.isReported || row == .healthy ? row : .measuring
        } else if internet?.isDown == true {
            // An outage shows at once. After that its place must be steady before it changes.
            if last?.input.internet?.isDown != true { shown = row }
        } else if row.isReported {
            // One failed website check does not replace a known place.
            if row != .rechecking || !shown.hasPlace { shown = row }
        } else if shown.isReported || shown == .loginPage || shown == .healthy && internet?.latencyMs == nil {
            // Websites load again, or nothing is measured that could show that all is well.
            shown = row == .healthy ? .healthy : .measuring
        }
    }
}
