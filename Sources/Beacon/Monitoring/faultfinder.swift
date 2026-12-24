// Names the likely place of a problem: the Wi-Fi link, the router or the internet connection.
//
// Every internet probe also crosses the link to the router, so comparing the two paths decides:
//   1. The internet path is fine: no fault, even if the router answers its own probes badly.
//   2. Both paths are bad: the nearest one, because it hides what is behind it.
//   3. Only the internet path is bad: the fault is beyond the router.
// Anything else is `unknown`, because a wrong answer is worse than "not sure".
// The decision table is in the docs, and FaultFinderTests follows it row by row.

import Foundation

struct FaultFinderConfig: Equatable, Sendable {
    // MARK: Limits for one set of measurements

    /// Internet loss that counts as a problem. One lost ping reads as just under 3%.
    var internetLoss = 0.03
    /// Part of the health score that delay and jitter may take away before they count as a problem.
    var delayPenalty = 0.10
    /// A known problem ends at this part of the limit at which it starts. With one limit for both, a
    /// value near it would switch the line on and off.
    var endShare = 0.6
    /// Router loss that counts as a problem. One lost probe reads as 14% at first and as less than
    /// 10% after 7 seconds.
    var routerLoss = 0.10
    /// Every internet probe also crosses the link to the router, so the internet path must show at
    /// least this part of the router's loss. If it does not, the router drops only its own probes.
    /// It is less than a half because both values swing.
    var sharedLossShare = 0.4
    /// From here on a path hardly works at all. This much router loss explains an outage, and pings
    /// that get lost this often do not prove that only DNS is broken.
    var silentLoss = 0.5
    /// The router path is clean below this loss and below the larger of two delays: a fixed one,
    /// and a part of the delay of the whole internet path.
    var cleanRouterLoss = 0.03
    var cleanRouterDelayMs = 50.0
    var cleanDelayShare = 0.25
    /// The router path causes the delay if it makes up this part of it. A congested link makes up
    /// almost all of it. A router that is slow to answer only its own probes makes up less.
    var routerDelayShare = 0.6
    /// Many routers drop probes that are sent to them and forward everything else. While pings to the
    /// internet lose less than the first value, the link is clean, and router loss above the second
    /// value is such a case.
    var cleanInternetLoss = 0.01
    var ownRouterLoss = 0.05

    // MARK: Timing of the line in the menu, in seconds

    /// Loss or delay must point to one place this long before the place is named.
    var holdFor: TimeInterval = 10
    /// The longest time that a line stays after its problem has gone.
    var clearAfter: TimeInterval = 20
    /// Speed at which a place loses its evidence while there is trouble that does not point to it.
    /// It is slow because a lossy link looks clean for some seconds again and again.
    var drain = 0.25
    /// Loss multiplied by time, with a clean router, before loss is blamed on the internet. The
    /// router gets one probe where the internet gets five, so it can look clean by chance. At one
    /// probe every 3 seconds, 12 means that it should have lost four by now.
    var internetLossProof: TimeInterval = 12
    /// The same for loss on the way to the router. One or two lost probes are not enough. A weak
    /// signal is a second sign, so it needs no more than `holdFor`.
    var routerLossProof: TimeInterval = 3
    /// The same for loss that is the router's own. After that its loss names no place.
    var ownLossProof: TimeInterval = 20
    /// One lost probe raises the reported loss once, and then the value halves every 15 seconds.
    /// Trouble below this part of its peak is fading, so it does not prove a problem that lasts.
    var fadedShare = 0.75
    /// After a longer gap between updates the Mac was asleep, and nothing seen before it counts.
    var maxGap: TimeInterval = 30
    /// Older radio readings are not used.
    var readingMaxAge: TimeInterval = 30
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

// MARK: - One set of measurements

enum FaultFinder {
    /// The most likely place for one set of measurements. The menu shows the answer of
    /// `DiagnosisTracker`, which waits until a problem has lasted.
    static func diagnose(_ input: DiagnosisInput, config: FaultFinderConfig = Configuration.faultFinder) -> Diagnosis {
        describe(find(input, config: config).row, input)
    }

    /// The rows of the decision table.
    enum Row: CaseIterable {
        case wifiOff, notJoined, noRoute, noConnection
        case loginPage, healthy
        case weakSignal, noisySignal, routerLink, localUnclear
        case namesFail, onlyIPv6, internetDown, downUnclear
        case internetPoor, unclear
        case rechecking, unanswered, measuring

        var location: FaultLocation {
            switch self {
            case .wifiOff, .notJoined, .noRoute, .noConnection: return .offline
            case .loginPage: return .loginPage
            case .healthy: return .none
            case .weakSignal, .noisySignal: return .wifi
            case .routerLink: return .router
            case .namesFail: return .dns
            case .onlyIPv6, .internetDown, .internetPoor: return .internet
            case .localUnclear, .downUnclear, .unclear, .rechecking, .unanswered, .measuring: return .unknown
            }
        }

        /// The place that must be proven from loss and delay. `unknown` is the whole way to the router.
        var place: FaultLocation? {
            switch self {
            case .weakSignal, .noisySignal, .routerLink, .localUnclear, .internetPoor: return location
            default: return nil
            }
        }
        /// The fault is somewhere on the way to the router.
        var isLocal: Bool { place != nil && place != .internet }
    }

    enum Basis {
        /// macOS reports the state of the link, or there are no measurements to judge.
        case fact
        /// Websites do not load, and this is confirmed.
        case outage
        /// Something is missing for a moment, such as the check that confirms an outage. What is
        /// already proven can stay.
        case unconfirmed
        /// Calculated from the loss and delay of the last minute.
        case estimate
        case healthy
    }

    struct Finding {
        var row: Row
        var basis: Basis
        /// Shown until the finding has lasted. Without it a fact or an outage shows at once, and
        /// an estimate changes nothing yet.
        var meanwhile: Row? = nil
        /// Speed at which an estimate proves its place, from 0 to 1.
        var weight = 1.0
        /// Cost of the path that is blamed and of the whole path, in halvings of the health score.
        var strain = 0.0, trouble = 0.0
        /// The radio link that carries the traffic, if there is one and it was measured.
        var signal: SignalQuality? = nil
    }

    /// `trustsRouter` is false if this router is known to drop probes that are sent to it.
    static func find(_ input: DiagnosisInput, trustsRouter: Bool = true,
                     config: FaultFinderConfig = Configuration.faultFinder) -> Finding {
        if let row = missingLink(input) {
            // Every join passes through a moment without a route.
            return Finding(row: row, basis: .fact, meanwhile: row == .noRoute ? .measuring : nil)
        }
        let internet = internetPath(input.internet, config: config)
        if input.loginPage == true, internet.mayBeBlocked {
            // The check got its answer from the login page, so a bad link does not explain it. Until
            // a website has failed too, the network may only be changing plain web pages.
            return internet == .failing || internet.isDown ? Finding(row: .loginPage, basis: .outage)
                : Finding(row: .loginPage, basis: .fact, meanwhile: .measuring)
        }
        let signal = signal(input)
        let trouble = (input.internet ?? input.router).map { PathCost($0).total } ?? 0
        func estimate(_ row: Row, strain: Double, weight: Double = 1) -> Finding {
            Finding(row: row, basis: .estimate, meanwhile: internet == .failing ? .rechecking : nil,
                    weight: weight, strain: strain, trouble: trouble, signal: signal)
        }
        // Both reports start empty on a new network. Later the internet report can be missing for a
        // moment, when it changes from pings to HTTPS probes.
        let measuring = Finding(row: .measuring, basis: input.router == nil ? .fact : .unconfirmed)
        switch (internet, localPath(input, internet: internet, trustsRouter: trustsRouter, config: config)) {
        // A router report alone proves nothing, because many routers neglect their own probes.
        case (.unmeasured, _) where signal != .weak: return measuring
        case (.unanswered, .slow) where signal != .weak: return Finding(row: .unanswered, basis: .fact, meanwhile: .measuring)
        case (.fine, .unconfirmed) where signal != .weak: return Finding(row: .unanswered, basis: .estimate, signal: signal)
        // Websites load over IPv6 through the same link, so a bad link does not explain this.
        case (.onlyIPv6, _): return Finding(row: .onlyIPv6, basis: .outage)
        case (_, .lossy(let loss)):
            let strain = PathCost(loss: loss).total
            guard internet.isDown else {
                let weight = signal == .weak ? 1 : min(1, loss * config.holdFor / config.routerLossProof)
                return estimate(localRow(input), strain: strain, weight: weight)
            }
            // Lost packets can make lookups fail, but one lost probe proves nothing.
            if internet == .namesFail { return Finding(row: localRow(input), basis: .outage, meanwhile: .namesFail, strain: strain) }
            if loss >= config.silentLoss { return Finding(row: localRow(input), basis: .outage, strain: strain) }
            // The router still answers, which does not explain an outage. A weak signal can, but one
            // lost probe can also coincide with a failure further away.
            return signal == .weak ? Finding(row: localRow(input), basis: .outage, meanwhile: .downUnclear, strain: strain)
                : Finding(row: .downUnclear, basis: .outage)
        // A weak signal is the second sign that the loss is real.
        case (_, .unconfirmed(let loss)) where signal == .weak: return estimate(localRow(input), strain: PathCost(loss: loss).total)
        case (.fine, _): return Finding(row: .healthy, basis: .healthy)
        // From here on the router answers. Slow answers are answers, so they do not explain an outage.
        case (.namesFail, _): return Finding(row: .namesFail, basis: .outage)
        case (.down, .unmeasured): return Finding(row: .downUnclear, basis: .outage)
        case (.down, _): return Finding(row: .internetDown, basis: .outage)
        case (_, .slow): return estimate(localRow(input), strain: trouble)
        case (.failing, _): return Finding(row: .rechecking, basis: .unconfirmed)
        case (.slow, .clean): return estimate(.internetPoor, strain: trouble)
        case (.lossy, .clean):
            let loss = input.internet?.loss ?? 0
            return estimate(.internetPoor, strain: trouble, weight: min(1, loss * config.holdFor / config.internetLossProof))
        case (.slow, _), (.lossy, _): return estimate(.unclear, strain: trouble)
        case (.unanswered, _): return Finding(row: .unanswered, basis: .fact, meanwhile: .measuring)
        case (.unmeasured, _): return measuring
        }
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

    // MARK: The two paths

    private enum InternetPath {
        case unmeasured
        /// Probes ran and none was answered, but no website has failed. Some networks block probes.
        case unanswered
        case fine, failing
        /// Loss without harmful delay, and harmful delay with or without loss.
        case lossy, slow
        case namesFail, onlyIPv6, down

        var isDown: Bool { self == .namesFail || self == .onlyIPv6 || self == .down }
        /// False once something beyond the local network answers and no website fails.
        var mayBeBlocked: Bool { self != .fine && self != .lossy && self != .slow }
    }

    private static func internetPath(_ report: HealthReport?, config: FaultFinderConfig) -> InternetPath {
        guard let report else { return .unmeasured }
        if report.ipv4Unavailable || !report.internetReachable {
            if report.ipv4Unavailable, report.ipv6Reachable { return .onlyIPv6 }
            return report.dnsFailing && report.loss < config.silentLoss ? .namesFail : .down
        }
        if report.websitesFailing { return .failing }
        guard report.latencyMs != nil else { return .unanswered }
        if PathCost(report).delayPenalty >= config.delayPenalty { return .slow }
        return report.loss >= config.internetLoss ? .lossy : .fine
    }

    private enum LocalPath {
        case unmeasured, clean, unclear, slow
        /// Loss that the internet path shows too, or that comes with an outage.
        case lossy(Double)
        /// Loss that only the router's own probes show, with nothing that could confirm or refute it.
        case unconfirmed(Double)
    }

    /// Loss and delay of the router count only as far as the internet path shows them too.
    private static func localPath(_ input: DiagnosisInput, internet: InternetPath, trustsRouter: Bool,
                                  config: FaultFinderConfig) -> LocalPath {
        guard let router = input.router else { return .unmeasured }
        // Without an answer from the internet there is nothing to compare with.
        let whole = input.internet.flatMap { $0.latencyMs == nil ? nil : $0 }
        let pings = whole.flatMap { $0.isHTTPSOnly ? nil : $0 }
        let losesNothing = pings.map { $0.loss < config.internetLoss } ?? false
        // HTTPS sends lost packets again. So do some VPNs, and then loss on the link makes them slow.
        let hidesLoss = !internet.isDown
            && (pings == nil || (losesNothing && internet != .fine && input.connectionType == NetType.vpn))
        let isShared = pings.map { internet == .down || $0.loss >= router.loss * config.sharedLossShare } ?? true
        let shared = PathCost(loss: losesNothing && !hidesLoss ? 0 : router.loss,
                              latencyMs: min(router.latencyMs ?? 0, whole?.latencyMs ?? .infinity),
                              jitterMs: min(router.jitterMs ?? 0, whole.map { $0.jitterMs ?? 0 } ?? .infinity))
        let wholeDelay = whole.map { PathCost($0).delayMs } ?? 0
        let isLossy = shared.loss >= config.routerLoss
        if isLossy, !trustsRouter { return .unmeasured }
        if isLossy, isShared, !hidesLoss { return .lossy(shared.loss) }
        if shared.delayPenalty >= config.delayPenalty
            || (internet == .slow && shared.delayMs >= wholeDelay * config.routerDelayShare) { return .slow }
        if isLossy, hidesLoss { return .unconfirmed(shared.loss) }
        guard router.latencyMs != nil, shared.loss < config.cleanRouterLoss,
              shared.delayMs < max(config.cleanRouterDelayMs, wholeDelay * config.cleanDelayShare) else { return .unclear }
        return .clean
    }

    /// Router loss that the link does not cause, because pings to the internet cross the same link and
    /// come back. nil if they cannot tell.
    static func ownLoss(_ input: DiagnosisInput, config: FaultFinderConfig) -> Double? {
        guard let router = input.router, let internet = input.internet, internet.latencyMs != nil, !internet.isHTTPSOnly,
              internet.loss < config.cleanInternetLoss, input.connectionType != NetType.vpn else { return nil }
        return router.loss - config.ownRouterLoss
    }

    /// Loss and delay of one path in the terms of the health score.
    private struct PathCost {
        var loss: Double
        var latencyMs = 0.0
        var jitterMs = 0.0

        init(loss: Double, latencyMs: Double = 0, jitterMs: Double = 0) {
            self.loss = loss; self.latencyMs = latencyMs; self.jitterMs = jitterMs
        }
        init(_ report: HealthReport) {
            self.init(loss: report.loss, latencyMs: report.latencyMs ?? 0, jitterMs: report.jitterMs ?? 0)
        }

        /// The part of the delay budget that depends on the network.
        var delayMs: Double { latencyMs / 2 + jitterMs }
        var delayCost: Double { Health.delayCost(latencyMs: latencyMs, jitterMs: jitterMs) }
        var delayPenalty: Double { 1 - exp2(-delayCost) }
        var lossCost: Double { max(0, loss - Health.freeLoss) / Health.lossHalfScale }
        var total: Double { lossCost + delayCost }
    }

    // MARK: The link to the router

    private enum Link {
        case wifi, phone, cable
        /// A VPN that does not run over Wi-Fi.
        case other
        case unknown
    }

    private static func link(_ input: DiagnosisInput) -> Link {
        switch input.connectionType {
        case NetType.wifi: return .wifi
        case NetType.tether: return .phone
        case NetType.ethernet: return .cable
        case NetType.vpn:
            guard let state = input.wifi?.state else { return .unknown }
            return state == .joined ? .wifi : .other
        default: return .unknown
        }
    }

    /// The rating of the radio link that carries the traffic. Noise can only lower a rating, so
    /// without a noise value a strong signal does not prove a good link.
    private static func signal(_ input: DiagnosisInput) -> SignalQuality? {
        guard link(input) == .wifi, let sample = input.wifi?.sample, let quality = sample.quality else { return nil }
        return quality >= .good && sample.noise == nil ? nil : quality
    }

    private static func localRow(_ input: DiagnosisInput) -> Row {
        let link = link(input)
        guard link == .wifi else { return link == .unknown ? .localUnclear : .routerLink }
        switch signal(input) {
        case .weak: return input.wifi?.sample.map(isNoisy) == true ? .noisySignal : .weakSignal
        // Fair is enough for a quiet channel, but not for a busy one. That leaves both causes open.
        case .fair, nil: return .localUnclear
        case .good, .excellent: return .routerLink
        }
    }

    /// Noise, not distance, sets the rating.
    private static func isNoisy(_ sample: WiFiSample) -> Bool {
        guard let quality = sample.quality, let strength = SignalQuality.rate(rssi: sample.rssi, noise: nil) else { return false }
        return quality < strength
    }

    // MARK: Text

    static func describe(_ row: Row, _ input: DiagnosisInput) -> Diagnosis {
        Diagnosis(location: row.location, summary: summary(row, input), evidence: Array(evidence(row, input).prefix(4)))
    }

    /// One sentence for the problem and, where there is an obvious one, one for the action.
    private static func summary(_ row: Row, _ input: DiagnosisInput) -> String {
        let link = link(input), isVPN = input.connectionType == NetType.vpn
        switch row {
        case .wifiOff: return "Wi-Fi is off. Turn it on to connect."
        case .notJoined: return "Wi-Fi has not joined a network. Choose one to connect."
        case .noRoute: return "Wi-Fi has joined, but the network gives no access. Turn Wi-Fi off and on."
        case .noConnection:
            return "No network connection. " + (input.wifi == nil ? "Check Wi-Fi or the cable." : "Check the cable.")
        case .loginPage: return "This network needs a login. Open a browser to sign in."
        case .healthy: return "No problem found."
        case .weakSignal: return "Weak Wi-Fi signal. Move closer to the router."
        case .noisySignal: return "Noisy Wi-Fi channel. Move closer to the router or change the channel."
        case .routerLink:
            switch link {
            case .wifi: return "Good signal, so the router or a busy channel is at fault. Restart the router."
            case .phone: return "The link to the phone is unstable. Reconnect the phone."
            case .cable: return "The router or its cable is at fault. Check the cable, then restart the router."
            case .other, .unknown: return "The router or the link to it is at fault. Restart the router."
            }
        case .localUnclear:
            let isClose = link != .wifi || (input.wifi?.sample?.quality ?? .fair) >= .good
            return "The problem is between this Mac and the router." + (isClose ? "" : " Try closer to the router.")
        case .namesFail: return "DNS is failing. " + (isVPN ? "Try without the VPN." : "Restart the router or use another DNS server.")
        case .onlyIPv6:
            return "Only IPv6 works, so some sites do not load. " + (isVPN ? "Try without the VPN." : "Restart the router.")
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
                : "The internet connection is poor. Pause large transfers or restart the modem."
        case .unclear: return "The connection has problems. The cause is not clear yet."
        case .rechecking: return "Websites did not load. Checking again."
        case .unanswered: return "The internet does not answer pings, so its quality is unknown."
        case .measuring: return "Checking the connection."
        }
    }

    /// The most important first. Comparing the two paths decides, so the main value of each path
    /// comes before the rest.
    private static func evidence(_ row: Row, _ input: DiagnosisInput) -> [String] {
        let nearest = link(input) == .phone ? "Phone" : "Router"
        // The internet path is the whole way. What costs it more health comes first for both paths.
        let delayFirst = (input.internet ?? input.router).map { PathCost($0) }.map { $0.delayCost > $0.lossCost } ?? false
        let internet = input.internet.map { internetLines($0, delayFirst: delayFirst) } ?? []
        let router = input.router.map { pathLines(nearest, $0, delayFirst: delayFirst) } ?? []
        let mainInternet = Array(internet.prefix(1)), mainRouter = Array(router.prefix(1))
        let rest = Array(internet.dropFirst() + router.dropFirst())
        let sample = link(input) == .wifi ? input.wifi?.sample : nil
        let signal = [sample?.rssi.map { "Signal \($0) dBm" }].compactMap { $0 }
        let clarity = [sample?.snr.map { "Signal \($0) dB above noise" }].compactMap { $0 }
        var weak: [String] = []
        if let sample, sample.quality == .weak { weak = isNoisy(sample) ? clarity : sample.rssi.map { ["Weak signal \($0) dBm"] } ?? [] }
        switch row {
        case .wifiOff, .notJoined, .noConnection: return []
        case .noRoute: return input.wifi?.sample?.rssi.map { ["Signal \($0) dBm"] } ?? []
        case .loginPage: return ["Login page detected"] + internet
        case .healthy: return weak + mainInternet + mainRouter + rest
        case .weakSignal: return signal + mainRouter + mainInternet + rest
        case .noisySignal: return clarity + signal + mainRouter + mainInternet + rest
        case .routerLink, .localUnclear: return mainRouter + signal + mainInternet + rest
        case .namesFail: return ["Names do not resolve", "Pings to addresses work"] + internet.dropFirst() + weak + router
        case .onlyIPv6: return internet + weak + router
        case .internetDown, .internetPoor: return mainInternet + mainRouter + weak + rest
        case .downUnclear, .unclear: return mainInternet + (router.isEmpty ? ["\(nearest) not measured"] : mainRouter) + signal + rest
        case .rechecking: return internet.dropFirst() + router
        // Pings that a network blocks do not count as lost.
        case .unanswered, .measuring: return input.internet?.latencyMs == nil ? router : mainInternet + mainRouter + rest
        }
    }

    private static func internetLines(_ report: HealthReport, delayFirst: Bool) -> [String] {
        guard report.ipv4Unavailable || !report.internetReachable else {
            return (report.websitesFailing ? ["The last website check failed"] : []) + pathLines("Internet", report, delayFirst: delayFirst)
        }
        // The only delay there is comes from before the outage. A report made before enough probes
        // ran holds a loss of zero that nobody measured.
        let loss = report.latencyMs != nil || report.loss > 0 ? lossLine("Internet", report) : []
        return (report.ipv4Unavailable && report.ipv6Reachable ? ["IPv4 websites fail", "IPv6 websites load"] : ["No website loads"]) + loss
    }

    /// Loss and delay, or jitter if it is the larger part of a harmful delay.
    private static func pathLines(_ name: String, _ report: HealthReport, delayFirst: Bool) -> [String] {
        let cost = PathCost(report), loss = lossLine(name, report)
        let isJitter = cost.delayCost > 0 && cost.jitterMs > cost.latencyMs / 2
        let delay = isJitter ? line("\(name) jitter", report.jitterMs, " ms") : line("\(name) delay", report.latencyMs, " ms")
        return delayFirst ? delay + loss : loss + delay
    }

    private static func lossLine(_ name: String, _ report: HealthReport) -> [String] {
        guard report.isHTTPSOnly else { return line("\(name) loss", report.loss * 100, "%") }
        return report.loss > 0 ? line("Failed HTTPS probes", report.loss * 100, "%") : []
    }

    private static func line(_ name: String, _ value: Double?, _ unit: String) -> [String] {
        value.flatMap { Int(exactly: $0.rounded()) }.map { ["\(name) \($0)\(unit)"] } ?? []
    }
}

private extension HealthReport {
    /// HTTPS sends lost packets again, so these reports cannot show that nothing gets lost.
    var isHTTPSOnly: Bool { latencySources == [.http] }
}

// MARK: - The line in the menu

/// Keeps the line steady. What macOS reports and a confirmed outage show at once. A place that is
/// calculated from loss and delay must first prove itself, and stays until its proof is used up.
struct DiagnosisTracker {
    private typealias Row = FaultFinder.Row
    private typealias Finding = FaultFinder.Finding

    /// Evidence for one answer in seconds. It fills while the measurements point to the answer and
    /// drains while they do not, so a few odd readings neither start nor end a line.
    private struct Proof {
        var row: Row
        var seconds = 0.0
        var isEnough = false
        var peak = 0.0

        /// `strain` is nil while the measurements do not point to this answer.
        mutating func add(_ rate: Double, for elapsed: TimeInterval, strain: Double?, config: FaultFinderConfig) {
            seconds = min(max(seconds + rate * elapsed, 0), config.clearAfter)
            if seconds == 0 { isEnough = false }
            peak = DiagnosisTracker.peak(after: peak, elapsed, strain ?? 0)
            if seconds >= config.holdFor, let strain, strain >= peak * config.fadedShare { isEnough = true }
        }
    }

    /// The highest value so far. It counts for less with time, because what is behind it leaves the
    /// reports within a minute.
    private static func peak(after old: Double, _ elapsed: TimeInterval, _ value: Double) -> Double {
        max(old * exp2(-elapsed / Health.window), value)
    }

    let config: FaultFinderConfig
    init(config: FaultFinderConfig = Configuration.faultFinder) { self.config = config }
    /// For how long there has been an internet report, up to the length of the reports.
    private var watched = 0.0
    private var last: (at: Date, connectionType: String, finding: Finding)?
    private var shown: (row: Row, diagnosis: Diagnosis)?
    /// The latest row that differs from the shown one, and since when.
    private var other: (row: Row, since: Date)?
    private var places: [FaultLocation: Proof] = [:]
    /// Proof that something is wrong, wherever it is.
    private var trouble = Proof(row: .unclear)
    /// Proof that the router drops probes that are sent to it, although the link is healthy. It is
    /// learned while all is well, because later the loss of both paths looks alike.
    private var ownLoss = Proof(row: .healthy)
    /// The place of the latest outage and its worst router loss. That loss stays in the reports for
    /// a minute, so after the outage the place counts only until the loss fades.
    private var outage: (row: Row, peak: Double)?

    /// The diagnosis to show. Call it with every new report or reading, every 1 to 10 seconds.
    mutating func update(_ input: DiagnosisInput, at now: Date) -> Diagnosis {
        var input = input
        if let reading = input.wifi, abs(now.timeIntervalSince(reading.at)) > config.readingMaxAge { input.wifi = nil }
        var elapsed = last.map { now.timeIntervalSince($0.at) } ?? 0
        if last?.connectionType != input.connectionType || !(0...config.maxGap).contains(elapsed) {
            self = Self(config: config)
            elapsed = 0
        }
        watched = input.internet == nil ? 0 : min(watched + elapsed, Health.window)
        if input.router == nil, input.internet == nil { ownLoss = Proof(row: .healthy) }
        if let loss = FaultFinder.ownLoss(input, config: config) {
            ownLoss.add(loss * config.holdFor / config.ownLossProof, for: elapsed, strain: 1, config: config)
        }
        let finding = FaultFinder.find(input, trustsRouter: !ownLoss.isEnough, config: limits)
        weigh(finding, for: elapsed)
        let row = choose(finding, at: now, elapsed: elapsed)
        // While a line only waits for its end, it keeps the measurements that led to it.
        let isCurrent = row == finding.row || row == finding.meanwhile || row == .measuring
            || (row == .unclear && finding.trouble > 0)
        var diagnosis = shown.flatMap { $0.row == row && !isCurrent ? $0.diagnosis : nil } ?? FaultFinder.describe(row, input)
        // The advice must not come and go while a signal swings around a limit.
        if let shown, shown.row == row, row.place != nil { diagnosis.summary = shown.diagnosis.summary }
        shown = (row, diagnosis)
        last = (now, input.connectionType, finding)
        return diagnosis
    }

    /// The limits depend on what is already known.
    private var limits: FaultFinderConfig {
        var limits = config
        // The first reports hold few router probes, which can all come back by chance.
        limits.internetLossProof *= Health.window / max(watched, 1)
        if trouble.seconds > 0 || (last?.finding.trouble ?? 0) > 0 {
            limits.internetLoss *= config.endShare
            limits.delayPenalty *= config.endShare
        }
        if shown?.row.isLocal == true { limits.silentLoss *= config.endShare }
        return limits
    }

    private mutating func weigh(_ finding: Finding, for elapsed: TimeInterval) {
        switch finding.basis {
        case .fact, .outage:
            // A connection that was poor before it went down is still poor when it comes back.
            places = finding.row == .internetDown ? places.filter { $0.key == .internet && $0.value.isEnough } : [:]
            trouble = Proof(row: .unclear)
        case .unconfirmed, .estimate, .healthy:
            // The mean of both ends of the interval, because one reading alone has not lasted.
            let before = last?.finding ?? finding
            if let place = finding.row.place {
                places[place, default: Proof(row: finding.row)].row = finding.row
                // Wi-Fi and the router are both on the way to the router, which is `unknown` here.
                if finding.row.isLocal { places[.unknown, default: Proof(row: .localUnclear)].row = .localUnclear }
            }
            for key in Array(places.keys) {
                let rate = finding.rate(for: key, drain: config.drain)
                places[key]?.add((before.rate(for: key, drain: config.drain) + rate) / 2, for: elapsed,
                                 strain: rate > 0 ? finding.strain : nil, config: config)
            }
            trouble.add((before.troubleRate(drain: config.drain) + finding.troubleRate(drain: config.drain)) / 2, for: elapsed,
                        strain: finding.trouble > 0 ? finding.trouble : nil, config: config)
        }
    }

    private mutating func choose(_ finding: Finding, at now: Date, elapsed: TimeInterval) -> Row {
        let row = finding.row
        let peak = Self.peak(after: outage?.peak ?? 0, elapsed, finding.strain)
        let goesOn = finding.basis == .outage || (row == outage?.row && finding.strain >= peak * config.fadedShare)
        outage = goesOn ? (row, peak) : nil
        if row == shown?.row { other = nil } else if other?.row != row { other = (row, now) }
        let isSteady = other.map { now.timeIntervalSince($0.since) >= config.holdFor } ?? true

        switch finding.basis {
        case .fact: return isSteady ? row : finding.meanwhile ?? row
        case .outage:
            // The outage shows at once. After that its place must be steady before it changes. So must
            // the doubt about a place that is already named.
            let isNamed = row == .downUnclear && shown?.row.isLocal == true
            if let shown, !isSteady, isNamed || last?.finding.basis == .outage { return shown.row }
            return isSteady ? row : finding.meanwhile ?? row
        case .healthy:
            // The first pings that get lost are not in the reports yet, because each has 8 seconds to come back.
            guard let shown, watched >= config.holdFor else { return .measuring }
            // This keeps a line until its proof is used up, but it never starts one.
            let proof = shown.row == .unclear ? trouble : shown.row.place.flatMap { places[$0] }
            return proof?.isEnough == true ? shown.row : row
        case .unconfirmed, .estimate:
            // The nearest place first, because it hides the others.
            let order: [FaultLocation] = [.wifi, .router, .unknown, .internet]
            if let proven = order.compactMap({ places[$0] }).first(where: \.isEnough)?.row {
                // Another wording for the same place must be steady too.
                guard let shown, shown.row.place == proven.place, !(isSteady && row == proven) else { return proven }
                return shown.row
            }
            if outage != nil || finding.basis == .unconfirmed { return row }
            if let meanwhile = finding.meanwhile { return meanwhile }
            if trouble.isEnough { return .unclear }
            // It names no place, so there is nothing to prove.
            if row == .unanswered, isSteady { return row }
            return shown?.row == .healthy ? .healthy : .measuring
        }
    }
}

private extension FaultFinder.Finding {
    /// Speed at which this fills or drains the proof for a place.
    func rate(for place: FaultLocation, drain: Double) -> Double {
        if basis == .estimate, row.place == place || (row.isLocal && place == .unknown) { return weight }
        // The signal is measured directly, so it can rule out a place by itself.
        if place == .wifi, let signal, signal >= .good { return -1 }
        if place == .router, signal == .weak { return -1 }
        if row == .localUnclear, place != .internet { return 0 }
        return basis == .healthy ? -1 : -drain
    }

    func troubleRate(drain: Double) -> Double {
        trouble > 0 ? 1 : basis == .healthy ? -1 : -drain
    }
}
