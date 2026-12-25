import Foundation
import Testing
@testable import Beacon

private typealias Row = FaultFinder.Row

// MARK: - Inputs

private let start = Date(timeIntervalSinceReferenceDate: 0)

/// Loss is from 0 to 1. A nil delay means that no probe was answered.
private func path(loss: Double = 0, ms: Double? = 20, jitter: Double? = 2, https: Bool = false) -> HealthReport {
    let jitter = ms == nil ? nil : jitter
    let score = Health.rawScore(loss: loss, jitterMs: jitter ?? 0, latencyMs: ms ?? 0)
    return HealthReport(score: Int(score.rounded()), loss: loss, jitterMs: jitter, latencyMs: ms,
                        latencySources: ms == nil ? [] : [https ? .http : .icmp])
}

/// Two website checks in a row failed.
private func down(loss: Double = 1, ms: Double? = nil, dns: Bool = false) -> HealthReport {
    var report = path(loss: loss, ms: ms)
    report.score = 0; report.internetReachable = false; report.dnsFailing = dns
    return report
}

/// The latest website check failed, and nothing confirms it yet.
private func failing(loss: Double = 0) -> HealthReport {
    var report = path(loss: loss)
    report.websitesFailing = true
    return report
}

private func onlyIPv6(loss: Double = 0, ms: Double? = 20) -> HealthReport {
    var report = path(loss: loss, ms: ms)
    report.ipv4Unavailable = true; report.ipv6Reachable = true
    return report
}

private func radio(_ state: WiFiLinkState) -> WiFiReading { WiFiReading(at: start, state: state) }
private func signal(_ rssi: Int?, noise: Int? = -92) -> WiFiReading {
    WiFiReading(at: start, state: .joined, sample: WiFiSample(at: start, interface: "en0", rssi: rssi, noise: noise))
}
private let good = signal(-52), fair = signal(-71), weak = signal(-82), noisy = signal(-60, noise: -70)

/// A healthy Wi-Fi connection, except for what a test changes.
private func input(_ wifi: WiFiReading? = good, type: String = NetType.wifi, router: HealthReport? = path(ms: 5),
                   internet: HealthReport? = path(), login: Bool? = false) -> DiagnosisInput {
    DiagnosisInput(connectionType: type, wifi: wifi, router: router, internet: internet, loginPage: login)
}
private func offline(_ wifi: WiFiReading?) -> DiagnosisInput { DiagnosisInput(connectionType: NetType.offline, wifi: wifi) }

// MARK: - The decision table

private struct Case {
    var when: String
    var input: DiagnosisInput
    var summary: String
    var evidence: [String]
}

private let strong = "Signal -52 dBm", low = "Signal -82 dBm"

/// The rows of the table in the docs, in the same order.
private let table: [(row: Row, location: FaultLocation, cases: [Case])] = [
    (.wifiOff, .offline, [
        Case(when: "offline", input: offline(radio(.off)), summary: "Wi-Fi is off. Turn it on to connect.", evidence: []),
        Case(when: "the routes still show Wi-Fi", input: input(radio(.off)), summary: "Wi-Fi is off. Turn it on to connect.", evidence: [])
    ]),
    (.notJoined, .offline, [
        Case(when: "offline", input: offline(radio(.notJoined)),
             summary: "Wi-Fi is not connected to a network. Choose one to connect.", evidence: []),
        Case(when: "the routes still show Wi-Fi and nothing answers", input: input(radio(.notJoined), internet: down()),
             summary: "Wi-Fi is not connected to a network. Choose one to connect.", evidence: [])
    ]),
    (.noRoute, .offline, [
        Case(when: "joined without a way out", input: offline(good),
             summary: "Wi-Fi is connected, but the network gives no access. Turn Wi-Fi off and on.", evidence: [])
    ]),
    (.noConnection, .offline, [
        Case(when: "a Mac without Wi-Fi", input: offline(radio(.noAdapter)),
             summary: "No network connection. Check the cable.", evidence: []),
        Case(when: "radio not read", input: offline(nil), summary: "No network connection. Check Wi-Fi or the cable.", evidence: [])
    ]),
    (.loginPage, .loginPage, [
        Case(when: "websites are down", input: input(internet: down(), login: true),
             summary: "This network needs a login. Open a browser to sign in.",
             evidence: ["No website loads", "Internet loss 100%", "Router loss 0%", strong]),
        Case(when: "one website check failed", input: input(internet: failing(), login: true),
             summary: "This network needs a login. Open a browser to sign in.",
             evidence: ["Internet loss 0%", "Router loss 0%", strong]),
        Case(when: "nothing else is measured", input: input(router: nil, internet: nil, login: true),
             summary: "This network needs a login. Open a browser to sign in.", evidence: [strong]),
        Case(when: "the link is bad too", input: input(weak, router: path(loss: 0.6, ms: 5), internet: down(), login: true),
             summary: "This network needs a login. Open a browser to sign in.",
             evidence: ["No website loads", "Internet loss 100%", "Router loss 60%", low])
    ]),
    (.measuring, .unknown, [
        Case(when: "no reports", input: input(router: nil, internet: nil, login: nil), summary: "Checking the connection.", evidence: [strong]),
        Case(when: "router alone", input: input(internet: nil), summary: "Checking the connection.", evidence: ["Router loss 0%", strong]),
        Case(when: "bad router alone", input: input(weak, router: path(loss: 0.3, ms: 5), internet: nil),
             summary: "Checking the connection.", evidence: ["Router loss 30%", low])
    ]),
    (.onlyIPv6, .internet, [
        Case(when: "pings work", input: input(internet: onlyIPv6()),
             summary: "Only IPv6 works, so many websites do not open. Restart the router.",
             evidence: ["Websites load only over IPv6", "Internet loss 0%", "Router loss 0%", strong]),
        Case(when: "IPv4 is dead from the router on, and the signal is weak",
             input: input(weak, router: path(loss: 1, ms: 5), internet: onlyIPv6(loss: 1, ms: nil)),
             summary: "Only IPv6 works, so many websites do not open. Restart the router.",
             evidence: ["Websites load only over IPv6", "Internet loss 100%", "Router loss 100%", low]),
        Case(when: "VPN", input: input(type: NetType.vpn, internet: onlyIPv6()),
             summary: "Only IPv6 works, so many websites do not open. Try without the VPN.",
             evidence: ["Websites load only over IPv6", "Internet loss 0%", "Router loss 0%", strong])
    ]),
    (.namesFail, .dns, [
        Case(when: "addresses still answer", input: input(internet: down(loss: 0.02, ms: 20, dns: true)),
             summary: "DNS is not working, so websites do not open. Restart the router.",
             evidence: ["No website loads", "Internet loss 2%", "Router loss 0%", strong]),
        Case(when: "some pings get lost too", input: input(internet: down(loss: 0.05, ms: 20, dns: true)),
             summary: "DNS is not working, so websites do not open. Restart the router.",
             evidence: ["No website loads", "Internet loss 5%", "Router loss 0%", strong]),
        Case(when: "the router never answers", input: input(router: nil, internet: down(loss: 0, ms: 20, dns: true)),
             summary: "DNS is not working, so websites do not open. Restart the router.",
             evidence: ["No website loads", "Internet loss 0%", "Router not measured", strong]),
        Case(when: "VPN", input: input(type: NetType.vpn, internet: down(loss: 0, ms: 20, dns: true)),
             summary: "DNS is not working, so websites do not open. Try without the VPN.",
             evidence: ["No website loads", "Internet loss 0%", "Router loss 0%", strong])
    ]),
    (.internetDown, .internet, [
        Case(when: "the router answers", input: input(internet: down()),
             summary: "The internet connection is down. Restart the modem or ask your provider.",
             evidence: ["No website loads", "Internet loss 100%", "Router loss 0%", strong]),
        Case(when: "weak signal", input: input(weak, internet: down()),
             summary: "The internet connection is down. Restart the modem or ask your provider.",
             evidence: ["No website loads", "Internet loss 100%", "Router loss 0%", low]),
        Case(when: "the router answers slowly", input: input(router: path(ms: 500), internet: down()),
             summary: "The internet connection is down. Restart the modem or ask your provider.",
             evidence: ["No website loads", "Internet loss 100%", "Router loss 0%", strong]),
        Case(when: "pings still come back, so the router loses only its own probes",
             input: input(router: path(loss: 0.6, ms: 5), internet: down(loss: 0, ms: 20)),
             summary: "The internet connection is down. Restart the modem or ask your provider.",
             evidence: ["No website loads", "Internet loss 0%", "Router loss 60%", strong]),
        Case(when: "some pings still come back", input: input(internet: down(loss: 0.6, ms: 20)),
             summary: "The internet connection is down. Restart the modem or ask your provider.",
             evidence: ["No website loads", "Internet loss 60%", "Router loss 0%", strong]),
        Case(when: "a phone", input: input(type: NetType.tether, internet: down()),
             summary: "The phone has no internet access. Check its mobile signal.",
             evidence: ["No website loads", "Internet loss 100%", "Phone loss 0%"]),
        Case(when: "VPN", input: input(type: NetType.vpn, internet: down()),
             summary: "The internet connection or the VPN is down. Try without the VPN.",
             evidence: ["No website loads", "Internet loss 100%", "Router loss 0%", strong])
    ]),
    (.downUnclear, .unknown, [
        Case(when: "the router never answers", input: input(router: nil, internet: down()),
             summary: "The router or the internet connection is down. Restart the router.",
             evidence: ["No website loads", "Internet loss 100%", "Router not measured", strong]),
        Case(when: "some router loss", input: input(router: path(loss: 0.2, ms: 5), internet: down()),
             summary: "The router or the internet connection is down. Restart the router.",
             evidence: ["No website loads", "Internet loss 100%", "Router loss 20%", strong]),
        Case(when: "some router loss does not explain an outage, also with a weak signal",
             input: input(weak, router: path(loss: 0.2, ms: 5), internet: down()),
             summary: "The router or the internet connection is down. Restart the router.",
             evidence: ["No website loads", "Internet loss 100%", "Router loss 20%", low]),
        Case(when: "a phone", input: input(type: NetType.tether, router: nil, internet: down()),
             summary: "The phone or its internet access is down. Check its mobile signal.",
             evidence: ["No website loads", "Internet loss 100%", "Phone not measured"]),
        Case(when: "VPN", input: input(type: NetType.vpn, router: nil, internet: down()),
             summary: "The router, the internet connection or the VPN is down. Try without the VPN.",
             evidence: ["No website loads", "Internet loss 100%", "Router not measured", strong])
    ]),
    (.rechecking, .unknown, [
        Case(when: "one website check failed", input: input(internet: failing()),
             summary: "Websites did not load. Checking again.", evidence: ["Internet loss 0%", "Router loss 0%", strong]),
        Case(when: "the link loses packets", input: input(weak, router: path(loss: 0.3, ms: 5), internet: failing(loss: 0.3)),
             summary: "Websites did not load. Checking again.", evidence: ["Internet loss 30%", "Router loss 30%", low])
    ]),
    (.unanswered, .unknown, [
        Case(when: "neither pings nor HTTPS get an answer", input: input(internet: path(loss: 1, ms: nil)),
             summary: "The quality of this connection cannot be measured.", evidence: ["Pings get no answer"]),
        Case(when: "the router loses its probes", input: input(weak, router: path(loss: 0.3, ms: 5), internet: path(loss: 1, ms: nil)),
             summary: "The quality of this connection cannot be measured.", evidence: ["Pings get no answer"])
    ]),
    (.healthy, .none, [
        Case(when: "all is well", input: input(), summary: "No problem found.",
             evidence: ["Internet loss 0%", "Router loss 0%", strong]),
        Case(when: "weak signal without harm", input: input(weak), summary: "No problem found.",
             evidence: ["Internet loss 0%", "Router loss 0%", low]),
        Case(when: "the router never answers", input: input(router: nil), summary: "No problem found.",
             evidence: ["Internet loss 0%", "Router not measured", strong]),
        Case(when: "the router drops only its own probes", input: input(router: path(loss: 0.4, ms: 5)), summary: "No problem found.",
             evidence: ["Internet loss 0%", "Router loss 40%", strong]),
        Case(when: "the router is slow only on its own probes", input: input(router: path(ms: 500)), summary: "No problem found.",
             evidence: ["Internet loss 0%", "Router loss 0%", strong]),
        Case(when: "pings are blocked and HTTPS works", input: input(internet: path(https: true)), summary: "No problem found.",
             evidence: ["Internet loss 0%", "Router loss 0%", strong]),
        Case(when: "HTTPS is fast, so the router loses only its own probes",
             input: input(weak, router: path(loss: 0.3, ms: 5), internet: path(https: true)), summary: "No problem found.",
             evidence: ["Internet loss 0%", "Router loss 30%", low]),
        Case(when: "a login page was seen, but websites load", input: input(login: true), summary: "No problem found.",
             evidence: ["Internet loss 0%", "Router loss 0%", strong]),
        Case(when: "the radio says not joined, but websites load", input: input(radio(.notJoined)), summary: "No problem found.",
             evidence: ["Internet loss 0%", "Router loss 0%"])
    ]),
    (.weakSignal, .wifi, [
        Case(when: "loss", input: input(weak, router: path(loss: 0.12, ms: 5), internet: path(loss: 0.14)),
             summary: "The Wi-Fi signal is weak. Move closer to the router.", evidence: ["Internet loss 14%", "Router loss 12%", low]),
        Case(when: "delay", input: input(weak, router: path(ms: 300, jitter: 120), internet: path(ms: 330, jitter: 130)),
             summary: "The Wi-Fi signal is weak. Move closer to the router.", evidence: ["Internet delay 330 ms", "Router delay 300 ms", low]),
        Case(when: "jitter", input: input(weak, router: path(ms: 40, jitter: 180), internet: path(ms: 60, jitter: 200)),
             summary: "The Wi-Fi signal is weak. Move closer to the router.", evidence: ["Internet jitter 200 ms", "Router jitter 180 ms", low]),
        Case(when: "a strong signal that drowns in noise", input: input(noisy, router: path(loss: 0.12, ms: 5), internet: path(loss: 0.14)),
             summary: "The Wi-Fi signal is weak. Move closer to the router.",
             evidence: ["Internet loss 14%", "Router loss 12%", "Signal -60 dBm, noise -70 dBm"]),
        Case(when: "the router is silent and websites are down", input: input(weak, router: path(loss: 0.8, ms: 5), internet: down()),
             summary: "The Wi-Fi signal is weak. Move closer to the router.",
             evidence: ["No website loads", "Internet loss 100%", "Router loss 80%", low]),
        Case(when: "websites fail because of the loss", input: input(weak, router: path(loss: 0.3, ms: 5), internet: down(loss: 0.3, ms: 20)),
             summary: "The Wi-Fi signal is weak. Move closer to the router.",
             evidence: ["No website loads", "Internet loss 30%", "Router loss 30%", low]),
        Case(when: "VPN over Wi-Fi", input: input(weak, type: NetType.vpn, router: path(loss: 0.12, ms: 5), internet: path(loss: 0.14)),
             summary: "The Wi-Fi signal is weak. Move closer to the router.", evidence: ["Internet loss 14%", "Router loss 12%", low])
    ]),
    (.routerLink, .router, [
        Case(when: "loss", input: input(router: path(loss: 0.12, ms: 5), internet: path(loss: 0.14)),
             summary: "The Wi-Fi signal is good, but the router responds badly. Restart the router.",
             evidence: ["Internet loss 14%", "Router loss 12%", strong]),
        Case(when: "delay", input: input(router: path(ms: 400), internet: path(ms: 420)),
             summary: "The Wi-Fi signal is good, but the router responds badly. Restart the router.",
             evidence: ["Internet delay 420 ms", "Router delay 400 ms", strong]),
        Case(when: "the noise is not known", input: input(signal(-52, noise: nil), router: path(loss: 0.12, ms: 5), internet: path(loss: 0.14)),
             summary: "The Wi-Fi signal is good, but the router responds badly. Restart the router.",
             evidence: ["Internet loss 14%", "Router loss 12%", strong]),
        Case(when: "the noise leaves the signal good", input: input(signal(-52, noise: -85), router: path(loss: 0.12, ms: 5), internet: path(loss: 0.14)),
             summary: "The Wi-Fi signal is good, but the router responds badly. Restart the router.",
             evidence: ["Internet loss 14%", "Router loss 12%", strong]),
        Case(when: "the router is silent and websites are down", input: input(router: path(loss: 0.8, ms: 5), internet: down()),
             summary: "The Wi-Fi signal is good, but the router responds badly. Restart the router.",
             evidence: ["No website loads", "Internet loss 100%", "Router loss 80%", strong]),
        Case(when: "Ethernet, with a weak radio that carries nothing",
             input: input(weak, type: NetType.ethernet, router: path(loss: 0.12, ms: 5), internet: path(loss: 0.14)),
             summary: "The connection to the router is unstable. Check the cable, then restart the router.",
             evidence: ["Internet loss 14%", "Router loss 12%"]),
        Case(when: "a phone", input: input(weak, type: NetType.tether, router: path(loss: 0.12, ms: 5), internet: path(loss: 0.14)),
             summary: "The connection to the phone is unstable. Reconnect the phone.", evidence: ["Internet loss 14%", "Phone loss 12%"])
    ]),
    (.localUnclear, .unknown, [
        Case(when: "fair signal", input: input(fair, router: path(loss: 0.12, ms: 5), internet: path(loss: 0.14)),
             summary: "The problem is between this Mac and the router. Move closer to the router.",
             evidence: ["Internet loss 14%", "Router loss 12%", "Signal -71 dBm"]),
        Case(when: "no reading", input: input(nil, router: path(loss: 0.12, ms: 5), internet: path(loss: 0.14)),
             summary: "The problem is between this Mac and the router. Move closer to the router.",
             evidence: ["Internet loss 14%", "Router loss 12%"]),
        Case(when: "VPN, and the link under it is not known",
             input: input(nil, type: NetType.vpn, router: path(loss: 0.12, ms: 5), internet: path(loss: 0.14)),
             summary: "The problem is between this Mac and the router.", evidence: ["Internet loss 14%", "Router loss 12%"]),
        Case(when: "VPN, with a radio that has joined nothing",
             input: input(radio(.notJoined), type: NetType.vpn, router: path(loss: 0.12, ms: 5), internet: path(loss: 0.14)),
             summary: "The problem is between this Mac and the router.", evidence: ["Internet loss 14%", "Router loss 12%"])
    ]),
    (.internetPoor, .internet, [
        Case(when: "loss", input: input(internet: path(loss: 0.08)),
             summary: "The internet connection is poor. Pause large downloads and uploads.",
             evidence: ["Internet loss 8%", "Router loss 0%", strong]),
        Case(when: "loss and a weak signal", input: input(weak, internet: path(loss: 0.08)),
             summary: "The internet connection is poor. Pause large downloads and uploads.",
             evidence: ["Internet loss 8%", "Router loss 0%", low]),
        Case(when: "the link has a small part of the loss", input: input(weak, router: path(loss: 0.12, ms: 5), internet: path(loss: 0.5)),
             summary: "The internet connection is poor. Pause large downloads and uploads.",
             evidence: ["Internet loss 50%", "Router loss 12%", low]),
        Case(when: "delay", input: input(internet: path(ms: 620)),
             summary: "The internet connection is poor. Pause large downloads and uploads.",
             evidence: ["Internet delay 620 ms", "Router delay 5 ms", strong]),
        Case(when: "HTTPS only", input: input(internet: path(loss: 0.25, https: true)),
             summary: "The internet connection is poor. Pause large downloads and uploads.",
             evidence: ["Internet loss 25%", "Router loss 0%", strong]),
        Case(when: "a phone", input: input(type: NetType.tether, internet: path(ms: 620)),
             summary: "The phone's internet connection is poor. Check its mobile signal.",
             evidence: ["Internet delay 620 ms", "Phone delay 5 ms"]),
        Case(when: "VPN", input: input(type: NetType.vpn, internet: path(ms: 620)),
             summary: "The internet connection or the VPN is poor. Try without the VPN.",
             evidence: ["Internet delay 620 ms", "Router delay 5 ms", strong])
    ]),
    (.unclear, .unknown, [
        Case(when: "the router never answers", input: input(router: nil, internet: path(loss: 0.08)),
             summary: "The connection has problems. The cause is not clear yet.",
             evidence: ["Internet loss 8%", "Router not measured", strong]),
        Case(when: "HTTPS cannot confirm the router loss", input: input(router: path(loss: 0.3, ms: 5), internet: path(loss: 0.25, https: true)),
             summary: "The connection has problems. The cause is not clear yet.",
             evidence: ["Internet loss 25%", "Router loss 30%", strong]),
        Case(when: "a VPN can turn loss into delay", input: input(type: NetType.vpn, router: path(loss: 0.2, ms: 5), internet: path(ms: 620)),
             summary: "The connection has problems. The cause is not clear yet.",
             evidence: ["Internet delay 620 ms", "Router delay 5 ms", strong])
    ])
]

@Suite struct FaultFinderTableTests {
    @Test func eachRowGivesItsPlaceTextAndEvidence() {
        for (row, location, cases) in table {
            #expect(row.location == location)
            for c in cases {
                #expect(FaultFinder.find(c.input) == row, "\(row): \(c.when)")
                #expect(FaultFinder.diagnose(c.input) == Diagnosis(location: location, summary: c.summary, evidence: c.evidence),
                        "\(row): \(c.when)")
            }
        }
    }

    @Test func everyRowIsInTheTable() {
        #expect(table.map(\.row).count == Row.allCases.count)
        #expect(Set(table.map(\.row)) == Set(Row.allCases))
    }
}

// MARK: - Limits

@Suite struct FaultFinderLimitTests {
    private let config = Configuration.faultFinder
    private func row(_ input: DiagnosisInput) -> Row { FaultFinder.find(input) }
    private func blamed(_ wifi: WiFiReading) -> Row { row(input(wifi, router: path(loss: 0.2, ms: 5), internet: path(loss: 0.2))) }

    private func reading(_ rssi: Int, _ aboveNoise: Int) -> WiFiReading { signal(rssi, noise: rssi - aboveNoise) }

    @Test func signalStrengthAndNoise() {
        let limits = Configuration.signal
        // Strength, with little noise.
        #expect(blamed(reading(limits.goodRSSI, 60)) == .routerLink)
        #expect(blamed(reading(limits.goodRSSI - 1, 60)) == .localUnclear)
        #expect(blamed(reading(limits.fairRSSI, 60)) == .localUnclear)
        #expect(blamed(reading(limits.fairRSSI - 1, 60)) == .weakSignal)
        // Distance to the noise, with a strong signal.
        #expect(blamed(reading(-50, limits.goodSNR)) == .routerLink)
        #expect(blamed(reading(-50, limits.goodSNR - 1)) == .localUnclear)
        #expect(blamed(reading(-50, limits.fairSNR)) == .localUnclear)
        #expect(blamed(reading(-50, limits.fairSNR - 1)) == .weakSignal)
    }

    @Test func loss() {
        #expect(row(input(internet: path(loss: config.loss))) == .internetPoor)
        #expect(row(input(internet: path(loss: config.loss - 0.001))) == .healthy)
        // The part of the loss that the link must have.
        let part = 0.2 * config.share
        #expect(row(input(router: path(loss: part, ms: 5), internet: path(loss: 0.2))) == .routerLink)
        #expect(row(input(router: path(loss: part - 0.001, ms: 5), internet: path(loss: 0.2))) == .internetPoor)
        // In an outage the internet loses everything, whatever its report says so far.
        #expect(row(input(router: path(loss: config.share, ms: 5), internet: down())) == .routerLink)
        #expect(row(input(router: path(loss: config.share - 0.001, ms: 5), internet: down())) == .downUnclear)
        #expect(row(input(router: path(loss: config.loss, ms: 5), internet: down())) == .downUnclear)
        #expect(row(input(router: path(loss: config.loss - 0.001, ms: 5), internet: down())) == .internetDown)
    }

    @Test func delay() {
        // Delay and jitter take a tenth of the health score at 188 ms, counted as half the round trip plus jitter.
        #expect(row(input(internet: path(ms: 377, jitter: 0))) == .internetPoor)
        #expect(row(input(internet: path(ms: 375, jitter: 0))) == .healthy)
        #expect(row(input(internet: path(ms: 100, jitter: 139))) == .internetPoor)
        #expect(row(input(internet: path(ms: 100, jitter: 137))) == .healthy)
        #expect(row(input(router: path(ms: 800 * config.share, jitter: 0), internet: path(ms: 800, jitter: 0))) == .routerLink)
        #expect(row(input(router: path(ms: 800 * config.share - 1, jitter: 0), internet: path(ms: 800, jitter: 0))) == .internetPoor)
        // The router loses packets too, and a VPN could turn that loss into delay.
        #expect(row(input(router: path(loss: config.loss, ms: 5), internet: path(ms: 800))) == .unclear)
        #expect(row(input(router: path(loss: config.loss - 0.001, ms: 5), internet: path(ms: 800))) == .internetPoor)
    }

    @Test func limitsComeFromTheConfig() {
        var strict = config
        strict.loss = 0.5
        #expect(FaultFinder.diagnose(input(internet: path(loss: 0.2)), config: strict).location == .none)
        #expect(FaultFinder.diagnose(input(internet: path(loss: 0.2))).location == .internet)
    }
}

// MARK: - The traffic goes through one link

@Suite struct FaultFinderInputTests {
    private func identity(_ type: String, _ interface: String?, under physical: String? = nil) -> Identity {
        Identity(iface: interface, type: type, network: nil, bssid: nil, router: nil, rssi: nil, noise: nil, txRate: nil, channel: nil,
                 localRouter: physical.map { LocalRouter(interface: $0, address: "192.0.2.1") })
    }
    private func diagnose(_ identity: Identity, _ wifi: WiFiReading?) -> FaultLocation {
        FaultFinder.diagnose(DiagnosisInput(identity: identity, wifi: wifi, router: path(loss: 0.2, ms: 5),
                                            internet: path(loss: 0.2), loginPage: false)).location
    }

    @Test func aVPNOverACableDoesNotBlameTheRadio() {
        #expect(diagnose(identity(NetType.vpn, "utun4", under: "en0"), weak) == .wifi)
        #expect(diagnose(identity(NetType.vpn, "utun4", under: "en7"), weak) == .unknown)
        #expect(diagnose(identity(NetType.vpn, "utun4"), weak) == .unknown)
        #expect(diagnose(identity(NetType.vpn, "utun4", under: "en7"), radio(.off)) == .unknown)
    }

    @Test func aReadingFromAnotherAdapterIsNotUsed() {
        #expect(diagnose(identity(NetType.wifi, "en0"), weak) == .wifi)
        #expect(diagnose(identity(NetType.wifi, "en1"), weak) == .unknown)
        #expect(diagnose(identity(NetType.wifi, "en1"), radio(.off)) == .offline)
        #expect(diagnose(identity(NetType.ethernet, "en7"), weak) == .router)
    }
}

// MARK: - All combinations

/// The most that the evidence can support. It is written from the evidence, not from the rows.
private func isSupported(_ place: FaultLocation, by i: DiagnosisInput) -> Bool {
    let isVPN = i.connectionType == NetType.vpn
    let onWiFi = i.connectionType == NetType.wifi || (isVPN && i.wifi?.state == .joined)
    let sample = onWiFi ? i.wifi?.sample : nil
    func delay(_ report: HealthReport) -> Double { (report.latencyMs ?? 0) / 2 + (report.jitterMs ?? 0) }
    let isDown = i.internet.map { !$0.internetReachable || $0.ipv4Unavailable } ?? false
    let isLossy = i.internet.map { $0.loss >= 0.03 } ?? false, isSlow = i.internet.map { delay($0) >= 187 } ?? false
    let hasPings = i.internet?.latencySources == [.icmp], pingsWork = hasPings && !isLossy
    // Most of the harm is already there on the way to the router. Loss counts only if pings confirm it.
    let linkIsBad = i.internet.flatMap { internet in i.router.map { router in
        let hasMostLoss = isLossy && router.loss >= internet.loss / 2
        if isDown { return !pingsWork && (router.loss >= 0.5 || hasMostLoss) }
        return (hasPings && hasMostLoss) || (isSlow && delay(router) >= delay(internet) / 2)
    } } ?? false
    switch place {
    case .unknown: return true
    case .none:
        return i.connectionType != NetType.offline && !isDown && !isLossy && !isSlow && i.internet?.latencyMs != nil && i.internet?.websitesFailing == false
    case .offline:
        return i.connectionType == NetType.offline
            || (i.connectionType == NetType.wifi && (i.wifi?.state == .off || i.wifi?.state == .notJoined))
    case .loginPage:
        return i.loginPage == true && (isDown || i.internet?.latencyMs == nil || i.internet?.websitesFailing == true)
    case .wifi:
        guard let rssi = sample?.rssi else { return false }
        return linkIsBad && (rssi < -75 || sample?.noise.map { rssi - $0 < 15 } == true)
    case .router:
        guard onWiFi else { return linkIsBad && !isVPN }
        guard let rssi = sample?.rssi else { return false }
        return linkIsBad && rssi >= -67 && sample?.noise.map { rssi - $0 >= 25 } != false
    case .dns: return isDown && i.internet?.dnsFailing == true
    case .internet:
        guard let internet = i.internet else { return false }
        if internet.ipv4Unavailable, internet.ipv6Reachable { return true }
        guard let router = i.router else { return false }
        if isDown { return router.loss < 0.03 || pingsWork }
        return !linkIsBad && ((isLossy && router.loss < internet.loss / 2) || (isSlow && router.loss < 0.03))
    }
}

/// Every connection type with every kind of reading and report, also those that should not occur together.
private let everyInput: [DiagnosisInput] = {
    let types = [NetType.wifi, NetType.ethernet, NetType.tether, NetType.vpn, NetType.offline]
    let readings: [WiFiReading?] = [nil, radio(.noAdapter), radio(.off), radio(.notJoined), radio(.joined), signal(nil),
                                    good, fair, weak, noisy, signal(-52, noise: nil), signal(-82, noise: nil)]
    let routers: [HealthReport?] = [nil, path(ms: 5), path(loss: 0.05, ms: 5), path(loss: 0.14, ms: 5), path(loss: 0.45, ms: 5),
                                    path(loss: 1, ms: nil), path(ms: 250), path(ms: 500), path(ms: 30, jitter: 200), path(loss: 0.02, ms: nil)]
    let internets: [HealthReport?] = [nil, path(), path(loss: 0.05), path(loss: 0.3), path(ms: 620), path(loss: 0.3, ms: 620), path(ms: 60, jitter: 250),
                                      path(https: true), path(loss: 0.3, https: true), path(loss: 1, ms: nil), failing(), failing(loss: 0.3),
                                      down(), down(loss: 0), down(loss: 0, ms: 20), down(loss: 0.3, ms: 20),
                                      down(loss: 0, ms: 20, dns: true), down(loss: 0.3, ms: 20, dns: true), down(loss: 0.7, ms: 20, dns: true),
                                      onlyIPv6(), onlyIPv6(loss: 0.3), onlyIPv6(loss: 1, ms: nil)]
    var all: [DiagnosisInput] = []
    for type in types { for wifi in readings { for router in routers { for internet in internets { for login in [nil, false, true] {
        all.append(input(wifi, type: type, router: router, internet: internet, login: login))
    } } } } }
    return all
}()

@Suite struct FaultFinderSweepTests {
    /// The same input with one piece of evidence taken away.
    private func reductions(_ input: DiagnosisInput) -> [DiagnosisInput] {
        let removals: [(inout DiagnosisInput) -> Void] = [
            { $0.wifi = nil }, { $0.wifi?.sample = nil }, { $0.wifi?.sample?.rssi = nil }, { $0.wifi?.sample?.noise = nil },
            { $0.router = nil }, { $0.router?.latencyMs = nil; $0.router?.jitterMs = nil },
            { $0.internet = nil }, { $0.internet?.jitterMs = nil }, { $0.loginPage = nil }
        ]
        return removals.compactMap { remove in
            var reduced = input
            remove(&reduced)
            return reduced == input ? nil : reduced
        }
    }

    @Test func noAnswerGoesBeyondItsEvidence() {
        var seen: Set<FaultLocation> = []
        for input in everyInput {
            let place = FaultFinder.diagnose(input).location
            seen.insert(place)
            guard isSupported(place, by: input) else { #expect(Bool(false), "\(place) for \(input)"); return }
        }
        #expect(seen == Set(FaultLocation.allCases))
    }

    @Test func lessEvidenceNeverMakesTheAnswerGoBeyondTheRest() {
        for input in everyInput {
            for reduced in reductions(input) {
                let place = FaultFinder.diagnose(reduced).location
                guard isSupported(place, by: reduced) else { Issue.record("\(place) for \(reduced)"); return }
            }
        }
    }

    @Test func theTextIsShortAndShowsOnlyMeasuredValues() {
        for input in everyInput {
            let shown = FaultFinder.diagnose(input)
            let sentences = shown.summary.components(separatedBy: ". ")
            guard sentences.count <= 2, shown.summary.hasSuffix("."), shown.summary.count <= 90,
                  !shown.summary.contains(where: { "\u{2014};".contains($0) }) else { Issue.record("\(shown.summary)"); return }
            let router = input.router == nil ? shown.evidence.filter { $0.hasPrefix("Router") || $0.hasPrefix("Phone") } : []
            let internet = input.internet == nil ? shown.evidence.filter { !$0.hasPrefix("Router") && !$0.hasPrefix("Phone") && !$0.hasPrefix("Signal") } : []
            let hasSignal = input.wifi?.sample?.rssi != nil && ![NetType.ethernet, NetType.tether].contains(input.connectionType)
            let signal = hasSignal ? [] : shown.evidence.filter { $0.hasPrefix("Signal") }
            guard shown.evidence.count <= 4, Set(shown.evidence).count == shown.evidence.count,
                  router.allSatisfy({ $0.hasSuffix("not measured") }), internet.isEmpty, signal.isEmpty
            else { Issue.record("\(shown.evidence) for \(input)"); return }
        }
    }
}

// MARK: - The line in the menu

/// Feeds a tracker and notes each change of the line.
private struct Watch {
    var tracker = DiagnosisTracker()
    var time = 0.0
    private(set) var shown = Diagnosis(location: .unknown, summary: "")
    private(set) var changes: [(at: Double, shown: Diagnosis)] = []
    /// Seconds for which each place was shown.
    private(set) var seconds: [FaultLocation: Double] = [:]
    var places: [FaultLocation] { changes.map(\.shown.location) }

    /// A line that has said "No problem found" for some time. Its changes are not counted.
    static func afterAHealthyMinute(_ wifi: WiFiReading? = good, every step: Double = 1) -> Watch {
        var watch = Watch()
        watch.feed(input(wifi), for: 60, every: step)
        #expect(watch.shown.location == .none)
        watch.changes = []
        return watch
    }

    /// The radio reading is new each time, unless a test gives its age.
    mutating func feed(_ input: DiagnosisInput, every step: Double = 1, readingAge: Double = 0) {
        time += step
        let date = start.addingTimeInterval(time)
        var input = input
        input.wifi?.at = date.addingTimeInterval(-readingAge)
        let next = tracker.update(input, at: date)
        if next.summary != shown.summary { changes.append((time, next)) }
        shown = next
        seconds[next.location, default: 0] += step
    }

    mutating func feed(_ input: DiagnosisInput, for duration: Double, every step: Double = 1) {
        for _ in 0..<Int((duration / step).rounded(.up)) { feed(input, every: step) }
    }

    /// The first time after `time` at which a line for this place appeared.
    func first(_ place: FaultLocation, after time: Double = 0) -> Double? {
        changes.first { $0.at > time && $0.shown.location == place }?.at
    }
}

@Suite struct DiagnosisTrackerTests {
    private let config = Configuration.faultFinder
    /// The part of an old loss that the reports still show some seconds after its end.
    private func left(after seconds: Double) -> Double {
        let health = Configuration.health, oldest = exp2(-health.window / health.recencyHalfLife)
        return max(0, (exp2(-seconds / health.recencyHalfLife) - oldest) / (1 - oldest))
    }
    private func lossy(_ router: Double, _ internet: Double, _ wifi: WiFiReading = good, type: String = NetType.wifi) -> DiagnosisInput {
        input(wifi, type: type, router: path(loss: router, ms: 5), internet: path(loss: internet))
    }
    private let slow = input(internet: path(ms: 620))

    @Test func aClearOutageShowsAtOnceAndEndsSoon() {
        let outages: [(DiagnosisInput, FaultLocation)] = [
            (offline(radio(.off)), .offline), (input(radio(.off)), .offline), (offline(radio(.notJoined)), .offline), (offline(nil), .offline),
            (input(internet: down()), .internet), (input(router: path(loss: 0.8, ms: 5), internet: down()), .router),
            (input(weak, router: path(loss: 0.8, ms: 5), internet: down()), .wifi), (input(router: nil, internet: down()), .unknown),
            (input(internet: down(loss: 0, ms: 20, dns: true)), .dns), (input(internet: onlyIPv6()), .internet)
        ]
        for (outage, place) in outages {
            var watch = Watch.afterAHealthyMinute()
            watch.feed(outage)
            #expect(watch.shown == FaultFinder.diagnose(outage))
            watch.feed(outage, for: 60)
            #expect(watch.places == [place])
            // The place of a bad link must first be steady, because heavy loss makes many short outages.
            let isLink = place == .router || place == .wifi
            watch.feed(input(), for: isLink ? config.holdFor + 1 : 1)
            // Another connection is checked from the start.
            #expect(watch.shown.location == (outage.connectionType == NetType.offline ? .unknown : .none), "\(outage)")
        }
    }

    @Test func theLineFollowsTheRadioAlsoWhileNoWebsiteLoads() {
        func summary(_ link: WiFiReading, _ watch: inout Watch) -> String {
            var input = offline(link)
            input.internet = down()
            watch.feed(input)
            return watch.shown.summary
        }
        var watch = Watch.afterAHealthyMinute()
        watch.feed(input(internet: down()), for: 60)
        #expect(summary(radio(.off), &watch) == "Wi-Fi is off. Turn it on to connect.")
        #expect(summary(radio(.notJoined), &watch) == "Wi-Fi is not connected to a network. Choose one to connect.")
        // The radio has joined some seconds before the Mac has an address.
        #expect(summary(good, &watch) == "Checking the connection.")
    }

    @Test func theFirstReportsDoNotShowThatAllIsWell() throws {
        // The first lost pings are reported after 8 seconds. Until then the reports look clean.
        var watch = Watch()
        watch.feed(input(), for: 60)
        #expect(watch.places == [.unknown, .none])
        #expect(try #require(watch.first(.none)) > config.holdFor)
    }

    @Test func aMomentWithoutARouteIsNotAFault() {
        // Every join passes through this state. So does a login page before any website failed.
        for fact in [offline(good), input(router: nil, internet: nil, login: true)] {
            var watch = Watch()
            watch.feed(fact, for: config.holdFor)
            #expect(watch.places == [.unknown])
            watch.feed(fact, for: 2)
            #expect(watch.shown == FaultFinder.diagnose(fact))
        }
    }

    @Test(arguments: [1.0, 2, 5, 10]) func aSlowConnectionMustLast(step: Double) throws {
        for (problem, place) in [(slow, FaultLocation.internet), (input(router: path(ms: 400), internet: path(ms: 420)), .router)] {
            var watch = Watch.afterAHealthyMinute(every: step)
            watch.feed(problem, for: 60, every: step)
            #expect(watch.places == [place])
            let named = try #require(watch.first(place)) - 60
            #expect(named >= config.holdFor && named <= config.holdFor + 2 * step)
        }
    }

    @Test(arguments: [1.0, 5, 10]) func lossNamesAPlaceOnlyWhenItIsClear(step: Double) throws {
        // Steady loss reaches the margin after a time that depends on nothing but the loss.
        let perSecond = (1 - exp2(-step / Configuration.health.recencyHalfLife)) / step
        for loss in [0.1, 0.2, 0.4] {
            for (problem, place, share) in [(lossy(loss, loss), FaultLocation.router, 1 - config.share), (lossy(loss, loss, weak), .wifi, 1 - config.share),
                                            (lossy(0, loss), .internet, config.share)] {
                var watch = Watch.afterAHealthyMinute(problem.wifi, every: step)
                watch.feed(problem, for: 400, every: step)
                #expect(watch.places == [.unknown, place])
                let named = try #require(watch.first(place)) - 60, clear = config.margin / (loss * share * perSecond)
                // The first report brings all of its loss at once.
                #expect(named >= clear - 1 / perSecond && named <= clear + config.holdFor + 2 * step, "\(place) at \(loss): \(named) and \(clear)")
                #expect(named > config.holdFor)
            }
        }
    }

    @Test func aFewLostRouterProbesNameNothing() {
        // Two lost probes in a row while the internet loses one ping in five.
        var watch = Watch.afterAHealthyMinute()
        for second in 0..<30 { watch.feed(lossy(0.25 * left(after: Double(second)), 0.2 * (1 - left(after: Double(second))))) }
        #expect(!watch.places.contains(.router))
        watch.feed(lossy(0, 0.2), for: 200)
        #expect(watch.places == [.unknown, .internet])
    }

    @Test(arguments: [1.0, 2, 5, 10]) func theLineStaysForAWhileAfterTheProblem(step: Double) throws {
        var watch = Watch()
        watch.feed(slow, for: 100, every: step)
        #expect(watch.shown.location == .internet)
        watch.feed(input(), for: 60, every: step)
        #expect(watch.places == [.unknown, .internet, .none])
        let cleared = try #require(watch.first(.none)) - 100
        #expect(cleared >= config.holdFor && cleared <= config.holdFor + 2 * step)
    }

    @Test func aProblemEndsAtALowerLimitThanItStarts() {
        let start = config.loss + 0.001, end = config.loss * config.endShare
        for (value, stays) in [(end + 0.001, true), (end - 0.001, false)] {
            var watch = Watch.afterAHealthyMinute()
            watch.feed(input(internet: path(loss: value)), for: 30)
            #expect(watch.places.isEmpty)
            watch.feed(input(internet: path(loss: start)), for: 30)
            watch.feed(input(internet: path(loss: value)), for: 60)
            #expect(watch.places == (stays ? [.unknown] : [.unknown, .none]))
        }
        // The same for delay: 340 ms is harmful only after 400 ms.
        var watch = Watch.afterAHealthyMinute()
        watch.feed(input(internet: path(ms: 340)), for: 30)
        #expect(watch.places.isEmpty)
        watch.feed(input(internet: path(ms: 400)), for: 30)
        watch.feed(input(internet: path(ms: 340)), for: 60)
        #expect(watch.places == [.internet])
    }

    @Test func aShortProblemChangesNothing() {
        var watch = Watch.afterAHealthyMinute()
        for i in 0..<20 {
            watch.feed(lossy(0.2, 0.2, i < 10 ? good : weak), for: config.holdFor - 1)
            watch.feed(input(), for: config.holdFor)
        }
        #expect(watch.places.isEmpty)
    }

    @Test(arguments: [1.0, 5, 10]) func valuesThatSwingDoNotMakeTheLineFlicker(step: Double) {
        let pairs = [(input(), slow), (input(), lossy(0.2, 0.2, weak)), (lossy(0.2, 0.2, weak), slow), (lossy(0.2, 0.2, weak), lossy(0.2, 0.2, fair)),
                     (lossy(0.2, 0.2), lossy(0, 0.2)), (input(internet: down()), input(router: path(loss: 0.2, ms: 5), internet: down()))]
        for (a, b) in pairs {
            var watch = Watch()
            for _ in 0..<150 { watch.feed(a, every: step); watch.feed(b, every: step) }
            #expect(watch.changes.count <= 4, "\(watch.changes)")
        }
    }

    @Test func aSignalAtTheLimitKeepsOnePlace() {
        // The rating changes with every reading, and the loss stays. Both ratings agree on the way to the router.
        var watch = Watch()
        for i in 0..<120 { watch.feed(lossy(0.2, 0.2, signal(i % 2 == 0 ? -67 : -68)), every: 5) }
        #expect(watch.changes.count <= 4, "\(watch.changes)")
        #expect([.router, .unknown].contains(watch.shown.location) && watch.places.allSatisfy { $0 == .router || $0 == .unknown })
    }

    @Test func movingCloserEndsTheWiFiLineAndDoesNotBlameTheRouter() throws {
        var watch = Watch()
        watch.feed(lossy(0.2, 0.2, weak), for: 120)
        #expect(watch.shown.location == .wifi)
        // The signal is good at once. The old loss leaves the reports slowly.
        for second in 0..<120 {
            let loss = 0.2 * left(after: Double(second))
            watch.feed(lossy(loss, loss))
        }
        #expect(try #require(watch.changes.first { $0.at > 120 }?.at) - 120 <= config.holdFor + 1)
        #expect(watch.places == [.unknown, .unknown, .wifi, .unknown, .none])
    }

    @Test func aFaultThatMovesIsNoticed() throws {
        var watch = Watch()
        watch.feed(lossy(0.3, 0.3), for: 600)
        #expect(watch.shown.location == .router)
        // The old answer first loses its certainty, and only then the new one appears.
        watch.feed(lossy(0, 0.3), for: 600)
        #expect(watch.places == [.unknown, .unknown, .router, .unknown, .internet])
        #expect(try #require(watch.first(.internet)) - 600 < 150)
    }

    @Test func thePlaceOfAnOutageMustBeSteady() {
        // The router recovers first. Its loss is still high when it already answers.
        var watch = Watch.afterAHealthyMinute()
        watch.feed(input(router: path(loss: 0.9, ms: 5), internet: down()), for: 60)
        watch.feed(input(router: path(loss: 0.2, ms: 5), internet: down()), for: config.holdFor)
        #expect(watch.places == [.router])
        watch.feed(input(router: path(loss: 0.2, ms: 5), internet: down()), for: 5)
        #expect(watch.places == [.router, .unknown])
        watch.feed(input(internet: down()), for: 20)
        #expect(watch.places == [.router, .unknown, .internet])
    }

    @Test func anOutageDoesNotHideAPlaceThatWasAlreadyNamed() {
        // Heavy loss makes some website checks fail too. The router loss swings around the limit for an outage.
        var watch = Watch.afterAHealthyMinute()
        watch.feed(lossy(0.4, 0.4), for: 60)
        #expect(watch.shown.location == .router)
        for loss in [0.45, 0.55, 0.4, 0.6] { watch.feed(input(router: path(loss: loss, ms: 5), internet: down(loss: 0.5, ms: 20)), for: 8) }
        watch.feed(input(router: path(loss: 0.4, ms: 5), internet: failing(loss: 0.4)), for: 5)
        #expect(watch.places == [.unknown, .router], "\(watch.changes)")
        watch.feed(lossy(0.4, 0.4), for: 60)
        #expect(watch.shown.location == .router && watch.places.count <= 4, "\(watch.changes)")
    }

    @Test func lossThatIsLeftFromAnOutageNamesNothing() {
        for (signal, routerLoss, place) in [(good, 1.0, FaultLocation.router), (weak, 1, .wifi), (good, 0, .internet)] {
            var watch = Watch.afterAHealthyMinute()
            watch.feed(input(signal, router: path(loss: routerLoss, ms: 5), internet: down()), for: 60)
            for second in 0..<90 {
                let loss = left(after: Double(second))
                watch.feed(lossy(loss * routerLoss, loss, signal))
            }
            #expect(watch.places == [place, .unknown, .none], "\(watch.changes)")
        }
    }

    @Test func pingsThatWereLostBeforeTheEndOfAnOutageNameNothing() {
        for (signal, routerLoss, place) in [(good, 0.0, FaultLocation.internet), (weak, 1, .wifi)] {
            var watch = Watch.afterAHealthyMinute(signal)
            watch.feed(input(signal, router: path(loss: routerLoss, ms: 5), internet: down()), for: 60)
            // A ping counts as lost only after eight seconds, so the loss stays high for that long.
            for second in 0..<8 { watch.feed(lossy(routerLoss * left(after: Double(second)), 1, signal)) }
            for second in 0..<90 { watch.feed(lossy(routerLoss * left(after: Double(second + 8)), left(after: Double(second)), signal)) }
            #expect(watch.places == [place, .unknown, .none], "\(watch.changes)")
        }
    }

    @Test func aPoorConnectionThatGoesDownIsPoorAgainAfterwards() {
        var watch = Watch.afterAHealthyMinute()
        watch.feed(lossy(0, 0.4), for: 60)
        for _ in 0..<2 {
            watch.feed(input(internet: down(loss: 0.4, ms: 20)), for: 12)
            watch.feed(lossy(0, 0.4), for: 60)
        }
        let poor = "The internet connection is poor. Pause large downloads and uploads.", checking = "Checking the connection."
        let down = "The internet connection is down. Restart the modem or ask your provider."
        #expect(watch.changes.dropFirst().map(\.shown.summary) == [poor, down, checking, poor, down, checking, poor])
    }

    @Test func decayingOutageLossDoesNotDriveNewLossNegativeAndMaskNewLoss() {
        var watch = Watch.afterAHealthyMinute()
        watch.feed(input(internet: down()), for: 60)
        #expect(watch.shown.location == .internet)
        // Old outage loss leaves the window faster than exponential decay, producing negative deltas.
        for second in 0..<55 {
            watch.feed(lossy(0, left(after: Double(second))))
        }
        watch.feed(input(), for: 15)
        #expect(watch.shown.location == .none)
        // Genuine new loss must be noticed within `holdFor`, not masked by a negative `newLoss`.
        watch.feed(lossy(0, 0.08), for: config.holdFor + 5)
        #expect(watch.shown.summary == "The connection has problems. The cause is not clear yet.")
        watch.feed(lossy(0, 0.08), for: 200)
        #expect(watch.shown.location == .internet)
    }

    @Test func aReportThatIsMissingForAMomentKeepsTheEvidence() {
        var watch = Watch()
        watch.feed(lossy(0.2, 0.2, weak), for: 120)
        watch.feed(input(weak, router: path(loss: 0.2, ms: 5), internet: nil), for: config.holdFor)
        watch.feed(input(weak, router: nil, internet: path(loss: 0.2)), for: 3)
        watch.feed(lossy(0.2, 0.2, weak), for: 60)
        #expect(watch.places == [.unknown, .unknown, .wifi], "\(watch.changes)")
    }

    @Test func aRouterKnownToDropItsOwnProbesIsNotBlamed() {
        let own = input(router: path(loss: 0.3, ms: 5)), both = lossy(0.3, 0.2), vpn = lossy(0.3, 0.2, type: NetType.vpn)
        func places(after first: [(DiagnosisInput, Double)], sleep: Double? = nil, then problem: DiagnosisInput) -> Set<FaultLocation> {
            var watch = Watch()
            for (input, seconds) in first { watch.feed(input, for: seconds) }
            if let sleep { watch.feed(input(), every: sleep) }
            let before = watch.time
            watch.feed(problem, for: 300)
            return Set(watch.changes.filter { $0.at > before }.map(\.shown.location))
        }
        #expect(places(after: [(input(), 300)], then: both) == [.unknown, .router])
        #expect(places(after: [(own, 300)], then: both) == [.unknown])
        #expect(places(after: [(own, 300)], then: input(router: path(loss: 0.9, ms: 5), internet: down())) == [.unknown])
        // Sleep and a VPN keep the router, so what is known about it stays.
        #expect(!places(after: [(own, 300)], sleep: 3600, then: both).contains(.router))
        #expect(!places(after: [(own, 300)], then: vpn).contains(.router))
        // Some minutes with a clean router, and it counts again.
        #expect(places(after: [(own, 300), (input(), 900)], then: both) == [.unknown, .router])
        // A VPN can send lost packets again, so its pings do not show that the link is clean.
        var ownVPN = own
        ownVPN.connectionType = NetType.vpn
        #expect(places(after: [(ownVPN, 300)], then: vpn).contains(.router))
    }

    @Test func aFailedWebsiteCheckIsNeverShownAsHealthy() {
        var watch = Watch.afterAHealthyMinute()
        watch.feed(input(internet: failing()))
        #expect(watch.shown.summary == "Websites did not load. Checking again.")
        watch.feed(input())
        #expect(watch.shown.location == .none)
    }

    @Test func withoutAMeasurementNothingIsHealthy() {
        for missing in [input(internet: nil), input(internet: path(loss: 1, ms: nil))] {
            var watch = Watch.afterAHealthyMinute()
            watch.feed(missing)
            #expect(watch.shown.location == .unknown)
        }
    }

    @Test func aNetworkWithoutPingsGetsAnAnswer() {
        // HTTPS sends a lost packet again after 200 ms or more. It is fast, so the router drops only its own probes.
        var watch = Watch()
        watch.feed(input(router: path(loss: 0.3, ms: 5), internet: path(https: true)), for: 60)
        #expect(watch.places == [.unknown, .none])
    }

    @Test func aGapStartsFromScratch() {
        for gap: Double in [config.maxAge + 1, 8 * 3600, -5] {
            var watch = Watch()
            watch.feed(lossy(0, 0.2), for: 120)
            #expect(watch.shown.location == .internet)
            watch.feed(lossy(0, 0.2), every: gap)
            #expect(watch.shown.location == .unknown)
            watch.feed(lossy(0, 0.2), for: 40)
            #expect(watch.shown.location == .unknown)
            watch.feed(input(), every: gap)
            #expect(watch.shown.location == .unknown)
            watch.feed(input(), for: config.holdFor + 1)
            #expect(watch.shown.location == .none)
        }
        // The slowest pace of updates is not a gap.
        var watch = Watch()
        watch.feed(slow, for: 60)
        watch.feed(slow, every: config.maxAge)
        #expect(watch.shown.location == .internet)
    }

    @Test func anotherConnectionStartsFromScratch() {
        var watch = Watch()
        watch.feed(lossy(0.2, 0.2, weak), for: 120)
        #expect(watch.shown.location == .wifi)
        watch.feed(lossy(0.2, 0.2, weak, type: NetType.ethernet))
        #expect(watch.shown.location == .unknown)
        watch.feed(input(weak, type: NetType.ethernet), for: 30)
        #expect(watch.places == [.unknown, .unknown, .wifi, .unknown, .none])
    }

    @Test func anOldRadioReadingIsNotUsed() {
        var fresh = Watch(), old = Watch()
        for _ in 0..<120 {
            fresh.feed(lossy(0.2, 0.2, weak), readingAge: config.maxAge)
            old.feed(lossy(0.2, 0.2, weak), readingAge: config.maxAge + 1)
        }
        #expect(fresh.shown.location == .wifi)
        #expect(old.shown.location == .unknown && !old.places.contains(.wifi))
        var off = Watch()
        off.feed(input(radio(.off)), readingAge: config.maxAge + 1)
        #expect(off.shown.location != .offline)
    }

    @Test func steadyInputEndsAtTheAnswerOfTheTable() {
        for (row, _, cases) in table {
            for c in cases {
                var watch = Watch()
                watch.feed(c.input, for: 400, every: 5)
                #expect(watch.shown == FaultFinder.diagnose(c.input), "\(row): \(c.when)")
                #expect(watch.changes.count <= 3, "\(row): \(c.when)")
            }
        }
    }

    @Test func anyOrderOfInputsKeepsTheRules() {
        var dice = Dice(state: 1)
        for _ in 0..<40 {
            var watch = Watch()
            for _ in 0..<60 {
                let input = everyInput[Int(dice.roll() * Double(everyInput.count))]
                for _ in 0..<Int(1 + dice.roll() * 8) {
                    watch.feed(input, every: 1 + (dice.roll() * 9).rounded())
                    let internet = input.internet, place = watch.shown.location
                    let mayBeFine = input.connectionType != NetType.offline && internet?.internetReachable == true && internet?.latencyMs != nil
                        && internet?.websitesFailing == false && internet?.ipv4Unavailable == false
                    let isWiFi = input.connectionType == NetType.wifi || input.connectionType == NetType.vpn
                    let isOffline = input.connectionType == NetType.offline
                    guard place != .none || mayBeFine, place != .wifi || isWiFi, !isOffline || place == .offline || place == .unknown,
                          watch.shown.evidence.count <= 4 else { Issue.record("\(watch.shown) for \(input)"); return }
                }
            }
        }
    }
}

// MARK: - With the real health reports

/// A way to the router and the way beyond it, measured by the app's own health trackers at the
/// app's pace: probes every 3 seconds, and a ping counts as lost after 8 seconds.
private struct Simulation {
    struct Leg { var loss = 0.0, ms = 5.0 }
    var link: (Double) -> Leg = { _ in Leg() }
    var beyond: (Double) -> Leg = { _ in Leg(ms: 15) }
    /// What the router does only to its own probes.
    var ownProbes = Leg(ms: 0)
    var namesWork: (Double) -> Bool = { _ in true }
    var hasIPv6 = false, ipv4Works: (Double) -> Bool = { _ in true }
    var rssi: (Double) -> Int = { _ in -52 }

    private enum Event { case router(Double?), ping(slot: Int, sent: Double, Double?), websites(IPWebsiteChecks), https(Double?) }

    /// Feeds one update each second.
    func run(_ seconds: Int, seed: UInt64) -> Watch {
        var watch = Watch(), dice = Dice(state: seed), health = LiveHealthTracker(), local = LocalHealthTracker()
        var queue: [(at: Double, event: Event)] = []
        var slotFree = [Double](repeating: 0, count: 5), websitesFree = 0.0, nextWebsites = 0.0, websitesWork = false
        var lastPing = -2.0, lastLoss = -60.0, httpsFree = 0.0
        func cross(_ leg: Leg) -> Double? { dice.roll() < leg.loss ? nil : leg.ms * (0.7 + 0.6 * dice.roll()) }
        for second in 0..<seconds {
            let now = Double(second), a = link(now), b = beyond(now)
            let loss = 1 - (1 - a.loss) * (1 - b.loss)
            if second % 3 == 0 {
                let reply = cross(a).flatMap { ms in cross(ownProbes).map { ms + $0 } }
                queue.append((now + (reply ?? 1000) / 1000, .router(reply)))
                for slot in 0..<5 where slotFree[slot] <= now {
                    let reply = cross(a).flatMap { ms in cross(b).map { ms + $0 } }
                    slotFree[slot] = now + (reply ?? 8000) / 1000
                    queue.append((slotFree[slot], .ping(slot: slot, sent: now, reply)))
                }
            }
            if now >= nextWebsites, now >= websitesFree {
                // Lost packets are sent again, so a page fails only under heavy loss. Half of them fail at 50%.
                let connects = dice.roll() >= 1 / (1 + exp((0.5 - loss) / 0.06)), names = connects && namesWork(now)
                let ipv4 = names && ipv4Works(now), ipv6 = names && hasIPv6
                let sites = Latency.InternetSite.allCases.map(\.rawValue)
                let checks = IPWebsiteChecks(ipv4: Dictionary(uniqueKeysWithValues: sites.map { ($0, ipv4) }),
                                             ipv6: hasIPv6 ? Dictionary(uniqueKeysWithValues: sites.map { ($0, ipv6) }) : [:],
                                             unresolved: connects && !names ? Set(sites) : [])
                websitesFree = now + (ipv4 || ipv6 ? 0.3 : connects ? 5 : 12)
                queue.append((websitesFree, .websites(checks)))
                nextWebsites = now + (websitesWork && now - lastLoss > 15 ? 15 : 3)
            }
            if now - lastPing > 10, now >= httpsFree {
                let reply = dice.roll() >= pow(loss, 4) ? a.ms + b.ms : nil
                httpsFree = now + (reply == nil ? 15 : 0.2)
                queue.append((httpsFree, .https(reply)))
            }
            for item in queue.filter({ $0.at < now + 1 }).sorted(by: { $0.at < $1.at }) {
                switch item.event {
                case .router(let ms): local.record(ms.map { .reply(.init(ms: $0, hops: 1)) } ?? .lost, at: item.at)
                case .ping(let slot, let sent, let ms):
                    health.recordTarget(slot: slot, verdict: ms.map { .wan($0) } ?? .noReply, started: sent, at: item.at)
                    if ms == nil { lastLoss = item.at; nextWebsites = min(nextWebsites, now + 3) } else { lastPing = item.at }
                case .websites(let checks):
                    health.recordIPWeb(checks, at: item.at)
                    websitesWork = checks.status(for: .ipv4) == .reachable
                case .https(let ms): health.recordFallback(ms, at: item.at)
                }
            }
            queue.removeAll { $0.at < now + 1 }
            watch.feed(input(signal(rssi(now)), router: local.report(now: now + 1), internet: health.report(now: now + 1)))
        }
        return watch
    }
}

@Suite struct FaultFinderSimulationTests {
    private typealias Leg = Simulation.Leg
    private let seeds: ClosedRange<UInt64> = 1...3
    /// Nothing gets through from 60 to 150 seconds.
    private func outage(_ leg: Leg) -> (Double) -> Leg { { (60...150).contains($0) ? Leg(loss: 1) : leg } }

    /// Nothing else is wrong, so any other place is a false answer.
    private func expect(_ watch: Watch, onlyNames named: Set<FaultLocation>, _ seed: UInt64) {
        #expect(Set(watch.places).subtracting([.none, .unknown]) == named, "seed \(seed): \(watch.changes)")
    }

    @Test func aWorkingConnectionNamesNothing() {
        let simulations = [Simulation(beyond: { _ in Leg(loss: 0.003, ms: 15) }),
                           // The router answers its own probes badly and forwards everything.
                           Simulation(ownProbes: Leg(loss: 0.4, ms: 250)),
                           // Six seconds without any traffic.
                           Simulation(link: { (62...67).contains($0) ? Leg(loss: 1) : Leg() })]
        for seed in seeds {
            for simulation in simulations {
                let watch = simulation.run(600, seed: seed)
                expect(watch, onlyNames: [], seed)
                #expect(watch.seconds[.none] ?? 0 > 500, "seed \(seed)")
            }
        }
    }

    @Test func anOutageIsNamedAndThenCleared() throws {
        let simulations: [(Simulation, FaultLocation)] = [
            (Simulation(beyond: outage(Leg(ms: 15))), .internet), (Simulation(link: outage(Leg())), .router),
            (Simulation(link: outage(Leg()), rssi: { _ in -84 }), .wifi),
            (Simulation(namesWork: { !(60...150).contains($0) }), .dns),
            (Simulation(hasIPv6: true, ipv4Works: { !(60...150).contains($0) }), .internet)
        ]
        for seed in seeds {
            for (simulation, place) in simulations {
                let watch = simulation.run(260, seed: seed)
                expect(watch, onlyNames: [place], seed)
                #expect(try #require(watch.first(place)) <= 90)
                // The old loss needs a minute to leave the reports. The place is not named that long.
                #expect(try #require(watch.changes.last { $0.shown.location == .none }?.at) <= 210)
                #expect(watch.seconds[place] ?? 0 <= 100 && watch.shown.location == .none)
            }
        }
    }

    @Test func aWeakLinkIsNamedUntilTheMacMovesCloser() throws {
        for seed in seeds {
            let simulation = Simulation(link: { $0 < 300 ? Leg(loss: 0.3, ms: 8) : Leg() }, rssi: { $0 < 300 ? -84 : -50 })
            let watch = simulation.run(420, seed: seed)
            expect(watch, onlyNames: [.wifi], seed)
            #expect(try #require(watch.first(.wifi)) <= 120)
            let end = try #require(watch.changes.last { $0.shown.location == .wifi }?.at)
            #expect(try #require(watch.changes.first { $0.at > end }?.at) <= 330)
            #expect(watch.shown.location == .none)
        }
    }

    /// The trouble starts after a minute and lasts nine. Loss comes by chance, so the time limit holds
    /// for nearly all of many runs. A wrong place must not appear in any of them.
    private func expect(_ simulation: Simulation, names place: FaultLocation, within limit: Double, _ comment: Comment) {
        let runs = (1...10).map { simulation.run(600, seed: $0) }
        let delays = runs.map { ($0.first(place, after: 60) ?? .infinity) - 60 }.sorted()
        let wrong = runs.filter { !Set($0.places).isSubset(of: [.none, .unknown, place]) }
        #expect(wrong.isEmpty, comment)
        #expect(delays[8] <= limit, "\(comment): \(delays)")
        // Once it is named, the place stays most of the time.
        let share = runs.compactMap { run in run.first(place, after: 60).map { (run.seconds[place] ?? 0) / (600 - $0) } }.sorted()
        #expect(share[share.count / 2] >= 0.7, "\(comment): \(share)")
    }

    @Test func aLossyRouterIsNamedAndStaysNamed() {
        for (loss, limit) in [(0.2, 200.0), (0.4, 120), (0.85, 45)] {
            expect(Simulation(link: { $0 < 60 ? Leg() : Leg(loss: loss) }), names: .router, within: limit, "loss \(loss)")
        }
    }

    @Test func aPoorInternetConnectionIsNamed() {
        for (beyond, limit) in [(Leg(loss: 0.2, ms: 15), 240.0), (Leg(loss: 0.4, ms: 15), 120), (Leg(ms: 600), 60)] {
            // A normal link also loses a packet now and then.
            expect(Simulation(link: { _ in Leg(loss: 0.01) }, beyond: { $0 < 60 ? Leg(ms: 15) : beyond }), names: .internet, within: limit, "\(beyond)")
        }
    }

    @Test func aRouterThatDropsItsOwnProbesIsNotBlamedForThePoorInternet() {
        for own in [0.2, 0.4] {
            for seed in seeds {
                let watch = Simulation(beyond: { $0 < 300 ? Leg(ms: 15) : Leg(loss: 0.2, ms: 15) }, ownProbes: Leg(loss: own, ms: 0)).run(900, seed: seed)
                #expect(!watch.places.contains(.router) && !watch.places.contains(.wifi), "loss \(own), seed \(seed): \(watch.changes)")
            }
        }
    }

    @Test func aFlakyLinkIsNotTakenForSuchARouter() {
        // A lost router probe is reported after one second and a lost ping after eight.
        for seed in seeds {
            let link: (Double) -> Leg = { $0 < 900 ? Leg(loss: $0.truncatingRemainder(dividingBy: 100) < 5 ? 1 : 0) : Leg(loss: 0.3) }
            let watch = Simulation(link: link).run(1100, seed: seed)
            #expect(watch.first(.router, after: 900) != nil, "seed \(seed): \(watch.changes)")
        }
    }
}

/// SplitMix64, so that every run rolls the same numbers.
private struct Dice {
    var state: UInt64
    mutating func roll() -> Double {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return Double((z ^ (z >> 31)) >> 11) * 0x1p-53
    }
}
