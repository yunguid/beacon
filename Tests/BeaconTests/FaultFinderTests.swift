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

/// The rows of the table in the docs, in the same order.
private let table: [(row: Row, location: FaultLocation, cases: [Case])] = [
    (.wifiOff, .offline, [
        Case(when: "offline", input: offline(radio(.off)), summary: "Wi-Fi is off. Turn it on to connect.", evidence: []),
        Case(when: "the routes still show Wi-Fi", input: input(radio(.off)),
             summary: "Wi-Fi is off. Turn it on to connect.", evidence: [])
    ]),
    (.notJoined, .offline, [
        Case(when: "offline", input: offline(radio(.notJoined)),
             summary: "Wi-Fi has not joined a network. Choose one to connect.", evidence: []),
        Case(when: "the routes still show Wi-Fi and nothing answers", input: input(radio(.notJoined), internet: down()),
             summary: "Wi-Fi has not joined a network. Choose one to connect.", evidence: [])
    ]),
    (.noRoute, .offline, [
        Case(when: "joined without a way out", input: offline(good),
             summary: "Wi-Fi has joined, but the network gives no access. Turn Wi-Fi off and on.", evidence: ["Signal -52 dBm"])
    ]),
    (.noConnection, .offline, [
        Case(when: "a Mac without Wi-Fi", input: offline(radio(.noAdapter)),
             summary: "No network connection. Check the cable.", evidence: []),
        Case(when: "radio not read", input: offline(nil),
             summary: "No network connection. Check Wi-Fi or the cable.", evidence: [])
    ]),
    (.loginPage, .loginPage, [
        Case(when: "websites are down", input: input(internet: down(), login: true),
             summary: "This network needs a login. Open a browser to sign in.",
             evidence: ["Login page detected", "No website loads", "Internet loss 100%"]),
        Case(when: "one website check failed", input: input(internet: failing(), login: true),
             summary: "This network needs a login. Open a browser to sign in.",
             evidence: ["Login page detected", "The last website check failed", "Internet loss 0%", "Internet delay 20 ms"]),
        Case(when: "nothing else is measured", input: input(router: nil, internet: nil, login: true),
             summary: "This network needs a login. Open a browser to sign in.", evidence: ["Login page detected"]),
        Case(when: "the link is bad too", input: input(weak, router: path(loss: 0.6, ms: 5), internet: down(), login: true),
             summary: "This network needs a login. Open a browser to sign in.",
             evidence: ["Login page detected", "No website loads", "Internet loss 100%"])
    ]),
    (.measuring, .unknown, [
        Case(when: "no reports", input: input(router: nil, internet: nil, login: nil),
             summary: "Checking the connection.", evidence: []),
        Case(when: "router alone", input: input(internet: nil),
             summary: "Checking the connection.", evidence: ["Router loss 0%", "Router delay 5 ms"]),
        Case(when: "bad router alone, good signal", input: input(router: path(loss: 0.3, ms: 5), internet: nil),
             summary: "Checking the connection.", evidence: ["Router loss 30%", "Router delay 5 ms"])
    ]),
    (.unanswered, .unknown, [
        Case(when: "the network blocks pings", input: input(internet: path(loss: 1, ms: nil)),
             summary: "The internet does not answer pings, so its quality is unknown.",
             evidence: ["Router loss 0%", "Router delay 5 ms"]),
        Case(when: "a slow router alone", input: input(router: path(ms: 500), internet: path(loss: 1, ms: nil)),
             summary: "The internet does not answer pings, so its quality is unknown.",
             evidence: ["Router loss 0%", "Router delay 500 ms"]),
        Case(when: "HTTPS cannot check the router loss", input: input(router: path(loss: 0.3, ms: 5), internet: path(https: true)),
             summary: "The internet does not answer pings, so its quality is unknown.",
             evidence: ["Internet delay 20 ms", "Router loss 30%", "Router delay 5 ms"]),
        Case(when: "no ping can check the router loss", input: input(router: path(loss: 0.3, ms: 5), internet: path(loss: 1, ms: nil)),
             summary: "The internet does not answer pings, so its quality is unknown.",
             evidence: ["Router loss 30%", "Router delay 5 ms"])
    ]),
    (.onlyIPv6, .internet, [
        Case(when: "pings work", input: input(internet: onlyIPv6()),
             summary: "Only IPv6 works, so some sites do not load. Restart the router.",
             evidence: ["IPv4 websites fail", "IPv6 websites load", "Internet loss 0%", "Router loss 0%"]),
        Case(when: "IPv4 is dead from the router on, and the signal is weak",
             input: input(weak, router: path(loss: 1, ms: 5), internet: onlyIPv6(loss: 1, ms: nil)),
             summary: "Only IPv6 works, so some sites do not load. Restart the router.",
             evidence: ["IPv4 websites fail", "IPv6 websites load", "Internet loss 100%", "Weak signal -82 dBm"]),
        Case(when: "VPN", input: input(type: NetType.vpn, internet: onlyIPv6()),
             summary: "Only IPv6 works, so some sites do not load. Try without the VPN.",
             evidence: ["IPv4 websites fail", "IPv6 websites load", "Internet loss 0%", "Router loss 0%"])
    ]),
    (.weakSignal, .wifi, [
        Case(when: "loss", input: input(weak, router: path(loss: 0.12, ms: 5), internet: path(loss: 0.14)),
             summary: "Weak Wi-Fi signal. Move closer to the router.",
             evidence: ["Signal -82 dBm", "Router loss 12%", "Internet loss 14%", "Internet delay 20 ms"]),
        Case(when: "delay", input: input(weak, router: path(ms: 300, jitter: 120), internet: path(ms: 330, jitter: 130)),
             summary: "Weak Wi-Fi signal. Move closer to the router.",
             evidence: ["Signal -82 dBm", "Router delay 300 ms", "Internet delay 330 ms", "Internet loss 0%"]),
        Case(when: "the internet connection is bad too", input: input(weak, router: path(loss: 0.12, ms: 5), internet: path(loss: 0.5)),
             summary: "Weak Wi-Fi signal. Move closer to the router.",
             evidence: ["Signal -82 dBm", "Router loss 12%", "Internet loss 50%", "Internet delay 20 ms"]),
        Case(when: "the router is silent and websites are down", input: input(weak, router: path(loss: 0.8, ms: 5), internet: down()),
             summary: "Weak Wi-Fi signal. Move closer to the router.",
             evidence: ["Signal -82 dBm", "Router loss 80%", "No website loads", "Internet loss 100%"]),
        Case(when: "some router loss and websites are down", input: input(weak, router: path(loss: 0.2, ms: 5), internet: down()),
             summary: "Weak Wi-Fi signal. Move closer to the router.",
             evidence: ["Signal -82 dBm", "Router loss 20%", "No website loads", "Internet loss 100%"]),
        Case(when: "names fail too", input: input(weak, router: path(loss: 0.3, ms: 5), internet: down(loss: 0.3, ms: 20, dns: true)),
             summary: "Weak Wi-Fi signal. Move closer to the router.",
             evidence: ["Signal -82 dBm", "Router loss 30%", "No website loads", "Internet loss 30%"]),
        Case(when: "one website check failed", input: input(weak, router: path(loss: 0.3, ms: 5), internet: failing(loss: 0.3)),
             summary: "Weak Wi-Fi signal. Move closer to the router.",
             evidence: ["Signal -82 dBm", "Router loss 30%", "The last website check failed", "Internet loss 30%"]),
        Case(when: "no internet report", input: input(weak, router: path(loss: 0.3, ms: 5), internet: nil),
             summary: "Weak Wi-Fi signal. Move closer to the router.",
             evidence: ["Signal -82 dBm", "Router loss 30%", "Router delay 5 ms"]),
        Case(when: "HTTPS only", input: input(weak, router: path(loss: 0.3, ms: 5), internet: path(https: true)),
             summary: "Weak Wi-Fi signal. Move closer to the router.",
             evidence: ["Signal -82 dBm", "Router loss 30%", "Internet delay 20 ms", "Router delay 5 ms"]),
        Case(when: "VPN over Wi-Fi", input: input(weak, type: NetType.vpn, router: path(loss: 0.12, ms: 5), internet: path(loss: 0.14)),
             summary: "Weak Wi-Fi signal. Move closer to the router.",
             evidence: ["Signal -82 dBm", "Router loss 12%", "Internet loss 14%", "Internet delay 20 ms"]),
        Case(when: "a VPN that sends lost packets again", input: input(weak, type: NetType.vpn, router: path(loss: 0.2, ms: 5), internet: path(ms: 620)),
             summary: "Weak Wi-Fi signal. Move closer to the router.",
             evidence: ["Signal -82 dBm", "Router delay 5 ms", "Internet delay 620 ms", "Internet loss 0%"])
    ]),
    (.noisySignal, .wifi, [
        Case(when: "loss", input: input(noisy, router: path(loss: 0.12, ms: 5), internet: path(loss: 0.14)),
             summary: "Noisy Wi-Fi channel. Move closer to the router or change the channel.",
             evidence: ["Signal 10 dB above noise", "Signal -60 dBm", "Router loss 12%", "Internet loss 14%"])
    ]),
    (.routerLink, .router, [
        Case(when: "loss", input: input(router: path(loss: 0.12, ms: 5), internet: path(loss: 0.14)),
             summary: "Good signal, so the router or a busy channel is at fault. Restart the router.",
             evidence: ["Router loss 12%", "Signal -52 dBm", "Internet loss 14%", "Internet delay 20 ms"]),
        Case(when: "delay", input: input(router: path(ms: 400), internet: path(ms: 420)),
             summary: "Good signal, so the router or a busy channel is at fault. Restart the router.",
             evidence: ["Router delay 400 ms", "Signal -52 dBm", "Internet delay 420 ms", "Internet loss 0%"]),
        Case(when: "the router is silent and websites are down", input: input(router: path(loss: 0.8, ms: 5), internet: down()),
             summary: "Good signal, so the router or a busy channel is at fault. Restart the router.",
             evidence: ["Router loss 80%", "Signal -52 dBm", "No website loads", "Internet loss 100%"]),
        Case(when: "Ethernet, with a weak radio that carries nothing",
             input: input(weak, type: NetType.ethernet, router: path(loss: 0.12, ms: 5), internet: path(loss: 0.14)),
             summary: "The router or its cable is at fault. Check the cable, then restart the router.",
             evidence: ["Router loss 12%", "Internet loss 14%", "Internet delay 20 ms", "Router delay 5 ms"]),
        Case(when: "a phone", input: input(weak, type: NetType.tether, router: path(loss: 0.12, ms: 5), internet: path(loss: 0.14)),
             summary: "The link to the phone is unstable. Reconnect the phone.",
             evidence: ["Phone loss 12%", "Internet loss 14%", "Internet delay 20 ms", "Phone delay 5 ms"]),
        Case(when: "VPN, with a radio that has joined nothing",
             input: input(radio(.notJoined), type: NetType.vpn, router: path(loss: 0.12, ms: 5), internet: path(loss: 0.14)),
             summary: "The router or the link to it is at fault. Restart the router.",
             evidence: ["Router loss 12%", "Internet loss 14%", "Internet delay 20 ms", "Router delay 5 ms"])
    ]),
    (.localUnclear, .unknown, [
        Case(when: "fair signal", input: input(fair, router: path(loss: 0.12, ms: 5), internet: path(loss: 0.14)),
             summary: "The problem is between this Mac and the router. Try closer to the router.",
             evidence: ["Router loss 12%", "Signal -71 dBm", "Internet loss 14%", "Internet delay 20 ms"]),
        Case(when: "no reading", input: input(nil, router: path(loss: 0.12, ms: 5), internet: path(loss: 0.14)),
             summary: "The problem is between this Mac and the router. Try closer to the router.",
             evidence: ["Router loss 12%", "Internet loss 14%", "Internet delay 20 ms", "Router delay 5 ms"]),
        Case(when: "strong signal, but the noise is not known",
             input: input(signal(-52, noise: nil), router: path(loss: 0.12, ms: 5), internet: path(loss: 0.14)),
             summary: "The problem is between this Mac and the router.",
             evidence: ["Router loss 12%", "Signal -52 dBm", "Internet loss 14%", "Internet delay 20 ms"]),
        Case(when: "VPN, and the link under it is not known",
             input: input(nil, type: NetType.vpn, router: path(loss: 0.12, ms: 5), internet: path(loss: 0.14)),
             summary: "The problem is between this Mac and the router.",
             evidence: ["Router loss 12%", "Internet loss 14%", "Internet delay 20 ms", "Router delay 5 ms"])
    ]),
    (.healthy, .none, [
        Case(when: "all is well", input: input(), summary: "No problem found.",
             evidence: ["Internet loss 0%", "Router loss 0%", "Internet delay 20 ms", "Router delay 5 ms"]),
        Case(when: "weak signal without harm", input: input(weak), summary: "No problem found.",
             evidence: ["Weak signal -82 dBm", "Internet loss 0%", "Router loss 0%", "Internet delay 20 ms"]),
        Case(when: "noise without harm", input: input(noisy), summary: "No problem found.",
             evidence: ["Signal 10 dB above noise", "Internet loss 0%", "Router loss 0%", "Internet delay 20 ms"]),
        Case(when: "the router never answers", input: input(router: nil), summary: "No problem found.",
             evidence: ["Internet loss 0%", "Internet delay 20 ms"]),
        Case(when: "the router drops only its own probes", input: input(router: path(loss: 0.4, ms: 5)), summary: "No problem found.",
             evidence: ["Internet loss 0%", "Router loss 40%", "Internet delay 20 ms", "Router delay 5 ms"]),
        Case(when: "the router is slow only on its own probes", input: input(router: path(ms: 500)), summary: "No problem found.",
             evidence: ["Internet loss 0%", "Router loss 0%", "Internet delay 20 ms", "Router delay 500 ms"]),
        Case(when: "pings are blocked and HTTPS works", input: input(internet: path(https: true)), summary: "No problem found.",
             evidence: ["Internet delay 20 ms", "Router loss 0%", "Router delay 5 ms"]),
        Case(when: "a login page was seen, but websites load", input: input(login: true), summary: "No problem found.",
             evidence: ["Internet loss 0%", "Router loss 0%", "Internet delay 20 ms", "Router delay 5 ms"]),
        Case(when: "the radio says not joined, but websites load", input: input(radio(.notJoined)), summary: "No problem found.",
             evidence: ["Internet loss 0%", "Router loss 0%", "Internet delay 20 ms", "Router delay 5 ms"])
    ]),
    (.namesFail, .dns, [
        Case(when: "addresses still answer", input: input(internet: down(loss: 0.02, ms: 20, dns: true)),
             summary: "DNS is failing. Restart the router or use another DNS server.",
             evidence: ["Names do not resolve", "Pings to addresses work", "Internet loss 2%", "Router loss 0%"]),
        Case(when: "the router never answers", input: input(router: nil, internet: down(loss: 0, ms: 20, dns: true)),
             summary: "DNS is failing. Restart the router or use another DNS server.",
             evidence: ["Names do not resolve", "Pings to addresses work", "Internet loss 0%"]),
        Case(when: "VPN", input: input(type: NetType.vpn, internet: down(loss: 0, ms: 20, dns: true)),
             summary: "DNS is failing. Try without the VPN.",
             evidence: ["Names do not resolve", "Pings to addresses work", "Internet loss 0%", "Router loss 0%"])
    ]),
    (.downUnclear, .unknown, [
        Case(when: "the router never answers", input: input(router: nil, internet: down()),
             summary: "The router or the internet connection is down. Restart the router.",
             evidence: ["No website loads", "Router not measured", "Signal -52 dBm", "Internet loss 100%"]),
        Case(when: "some router loss and a good signal", input: input(router: path(loss: 0.2, ms: 5), internet: down()),
             summary: "The router or the internet connection is down. Restart the router.",
             evidence: ["No website loads", "Router loss 20%", "Signal -52 dBm", "Internet loss 100%"]),
        Case(when: "a phone", input: input(type: NetType.tether, router: nil, internet: down()),
             summary: "The phone or its internet access is down. Check its mobile signal.",
             evidence: ["No website loads", "Phone not measured", "Internet loss 100%"]),
        Case(when: "VPN", input: input(type: NetType.vpn, router: nil, internet: down()),
             summary: "The router, the internet connection or the VPN is down. Try without the VPN.",
             evidence: ["No website loads", "Router not measured", "Signal -52 dBm", "Internet loss 100%"])
    ]),
    (.internetDown, .internet, [
        Case(when: "the router answers", input: input(internet: down()),
             summary: "The internet connection is down. Restart the modem or ask your provider.",
             evidence: ["No website loads", "Router loss 0%", "Internet loss 100%", "Router delay 5 ms"]),
        Case(when: "weak signal", input: input(weak, internet: down()),
             summary: "The internet connection is down. Restart the modem or ask your provider.",
             evidence: ["No website loads", "Router loss 0%", "Weak signal -82 dBm", "Internet loss 100%"]),
        Case(when: "the router answers slowly", input: input(router: path(ms: 500), internet: down()),
             summary: "The internet connection is down. Restart the modem or ask your provider.",
             evidence: ["No website loads", "Router loss 0%", "Internet loss 100%", "Router delay 500 ms"]),
        Case(when: "names fail, and so do most pings", input: input(internet: down(loss: 0.6, ms: 20, dns: true)),
             summary: "The internet connection is down. Restart the modem or ask your provider.",
             evidence: ["No website loads", "Router loss 0%", "Internet loss 60%", "Router delay 5 ms"]),
        Case(when: "a phone", input: input(type: NetType.tether, internet: down()),
             summary: "The phone has no internet access. Check its mobile signal.",
             evidence: ["No website loads", "Phone loss 0%", "Internet loss 100%", "Phone delay 5 ms"]),
        Case(when: "VPN", input: input(type: NetType.vpn, internet: down()),
             summary: "The internet connection or the VPN is down. Try without the VPN.",
             evidence: ["No website loads", "Router loss 0%", "Internet loss 100%", "Router delay 5 ms"])
    ]),
    (.rechecking, .unknown, [
        Case(when: "one website check failed", input: input(internet: failing()),
             summary: "Websites did not load. Checking again.",
             evidence: ["Internet loss 0%", "Internet delay 20 ms", "Router loss 0%", "Router delay 5 ms"])
    ]),
    (.internetPoor, .internet, [
        Case(when: "loss", input: input(internet: path(loss: 0.08)),
             summary: "The internet connection is poor. Pause large transfers or restart the modem.",
             evidence: ["Internet loss 8%", "Router loss 0%", "Internet delay 20 ms", "Router delay 5 ms"]),
        Case(when: "loss and a weak signal", input: input(weak, internet: path(loss: 0.08)),
             summary: "The internet connection is poor. Pause large transfers or restart the modem.",
             evidence: ["Internet loss 8%", "Router loss 0%", "Weak signal -82 dBm", "Internet delay 20 ms"]),
        Case(when: "delay", input: input(internet: path(ms: 620)),
             summary: "The internet connection is poor. Pause large transfers or restart the modem.",
             evidence: ["Internet delay 620 ms", "Router delay 5 ms", "Internet loss 0%", "Router loss 0%"]),
        Case(when: "jitter", input: input(internet: path(ms: 60, jitter: 200)),
             summary: "The internet connection is poor. Pause large transfers or restart the modem.",
             evidence: ["Internet jitter 200 ms", "Router delay 5 ms", "Internet loss 0%", "Router loss 0%"]),
        Case(when: "HTTPS only", input: input(internet: path(loss: 0.25, https: true)),
             summary: "The internet connection is poor. Pause large transfers or restart the modem.",
             evidence: ["Failed HTTPS probes 25%", "Router loss 0%", "Internet delay 20 ms", "Router delay 5 ms"]),
        Case(when: "a phone", input: input(type: NetType.tether, internet: path(ms: 620)),
             summary: "The phone's internet connection is poor. Check its mobile signal.",
             evidence: ["Internet delay 620 ms", "Phone delay 5 ms", "Internet loss 0%", "Phone loss 0%"]),
        Case(when: "VPN", input: input(type: NetType.vpn, internet: path(ms: 620)),
             summary: "The internet connection or the VPN is poor. Try without the VPN.",
             evidence: ["Internet delay 620 ms", "Router delay 5 ms", "Internet loss 0%", "Router loss 0%"])
    ]),
    (.unclear, .unknown, [
        Case(when: "the router never answers", input: input(router: nil, internet: path(loss: 0.08)),
             summary: "The connection has problems. The cause is not clear yet.",
             evidence: ["Internet loss 8%", "Router not measured", "Signal -52 dBm", "Internet delay 20 ms"]),
        Case(when: "a little router loss", input: input(weak, router: path(loss: 0.05, ms: 5), internet: path(loss: 0.08)),
             summary: "The connection has problems. The cause is not clear yet.",
             evidence: ["Internet loss 8%", "Router loss 5%", "Signal -82 dBm", "Internet delay 20 ms"]),
        Case(when: "the router loses far more than the internet path", input: input(router: path(loss: 0.3, ms: 5), internet: path(loss: 0.04)),
             summary: "The connection has problems. The cause is not clear yet.",
             evidence: ["Internet loss 4%", "Router loss 30%", "Signal -52 dBm", "Internet delay 20 ms"]),
        Case(when: "the router makes up a part of the delay", input: input(router: path(ms: 250), internet: path(ms: 620)),
             summary: "The connection has problems. The cause is not clear yet.",
             evidence: ["Internet delay 620 ms", "Router delay 250 ms", "Signal -52 dBm", "Internet loss 0%"]),
        Case(when: "HTTPS cannot check the router loss", input: input(router: path(loss: 0.3, ms: 5), internet: path(loss: 0.25, https: true)),
             summary: "The connection has problems. The cause is not clear yet.",
             evidence: ["Failed HTTPS probes 25%", "Router loss 30%", "Signal -52 dBm", "Internet delay 20 ms"]),
        Case(when: "a VPN can hide loss", input: input(type: NetType.vpn, router: path(loss: 0.2, ms: 5), internet: path(ms: 620)),
             summary: "The connection has problems. The cause is not clear yet.",
             evidence: ["Internet delay 620 ms", "Router delay 5 ms", "Signal -52 dBm", "Internet loss 0%"])
    ])
]

@Suite struct FaultFinderTableTests {
    @Test func eachRowGivesItsPlaceTextAndEvidence() {
        for (row, location, cases) in table {
            #expect(row.location == location)
            for c in cases {
                #expect(FaultFinder.find(c.input).row == row, "\(row): \(c.when)")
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
    private func row(_ input: DiagnosisInput) -> Row { FaultFinder.find(input).row }

    @Test func signalStrength() {
        let limits = Configuration.signal
        func blamed(_ rssi: Int) -> Row {
            row(input(signal(rssi, noise: rssi - 60), router: path(loss: 0.2, ms: 5), internet: path(loss: 0.2)))
        }
        #expect(blamed(limits.goodRSSI) == .routerLink)
        #expect(blamed(limits.goodRSSI - 1) == .localUnclear)
        #expect(blamed(limits.fairRSSI) == .localUnclear)
        #expect(blamed(limits.fairRSSI - 1) == .weakSignal)
    }

    @Test func signalAboveNoise() {
        let limits = Configuration.signal
        func blamed(_ snr: Int, rssi: Int = -50) -> Row {
            row(input(signal(rssi, noise: rssi - snr), router: path(loss: 0.2, ms: 5), internet: path(loss: 0.2)))
        }
        #expect(blamed(limits.goodSNR) == .routerLink)
        #expect(blamed(limits.goodSNR - 1) == .localUnclear)
        #expect(blamed(limits.fairSNR) == .localUnclear)
        #expect(blamed(limits.fairSNR - 1) == .noisySignal)
        // Too weak even without the noise, so moving closer is the advice.
        #expect(blamed(limits.fairSNR - 1, rssi: limits.fairRSSI - 1) == .weakSignal)
    }

    @Test func routerLoss() {
        func blamed(_ loss: Double, internet: HealthReport) -> Row { row(input(router: path(loss: loss, ms: 5), internet: internet)) }
        let lossy = path(loss: 0.2)
        #expect(blamed(config.routerLoss, internet: lossy) == .routerLink)
        #expect(blamed(config.routerLoss - 0.001, internet: lossy) == .unclear)
        #expect(blamed(config.cleanRouterLoss, internet: lossy) == .unclear)
        #expect(blamed(config.cleanRouterLoss - 0.001, internet: lossy) == .internetPoor)
        #expect(blamed(config.silentLoss, internet: down()) == .routerLink)
        #expect(blamed(config.silentLoss - 0.001, internet: down()) == .downUnclear)
        #expect(blamed(config.routerLoss - 0.001, internet: down()) == .internetDown)
        // Little loss proves its place slowly. A weak signal is a second sign.
        func weight(_ wifi: WiFiReading) -> Double { FaultFinder.find(input(wifi, router: path(loss: 0.15, ms: 5), internet: path(loss: 0.15))).weight }
        #expect(abs(weight(good) - 0.15 * config.holdFor / config.routerLossProof) < 1e-9 && weight(fair) == weight(good) && weight(weak) == 1)
    }

    @Test func aRouterThatDropsItsOwnProbes() {
        func row(_ router: HealthReport, _ internet: HealthReport, _ wifi: WiFiReading = good) -> Row {
            FaultFinder.find(input(wifi, router: router, internet: internet), trustsRouter: false).row
        }
        #expect(row(path(loss: 0.3, ms: 5), path(loss: 0.2)) == .unclear)
        #expect(row(path(loss: 0.3, ms: 5), path(loss: 0.2), weak) == .unclear)
        #expect(row(path(loss: 0.9, ms: 5), down()) == .downUnclear)
        #expect(row(path(loss: 0.3, ms: 5), down(loss: 0.3, ms: 20, dns: true)) == .namesFail)
        #expect(row(path(loss: 0.3, ms: 5), path(https: true)) == .healthy)
        // Its answers still count.
        #expect(row(path(ms: 5), path(loss: 0.2)) == .internetPoor && row(path(ms: 5), down()) == .internetDown)
        #expect(row(path(ms: 400), path(ms: 420)) == .routerLink)
    }

    @Test func internetLoss() {
        #expect(row(input(internet: path(loss: config.internetLoss))) == .internetPoor)
        #expect(row(input(internet: path(loss: config.internetLoss - 0.001))) == .healthy)
        // The internet path must show at least this part of the router's loss.
        let shared = 0.3 * config.sharedLossShare
        #expect(row(input(router: path(loss: 0.3, ms: 5), internet: path(loss: shared + 0.001))) == .routerLink)
        #expect(row(input(router: path(loss: 0.3, ms: 5), internet: path(loss: shared - 0.001))) == .unclear)
        #expect(row(input(internet: down(loss: config.silentLoss - 0.001, ms: 20, dns: true))) == .namesFail)
        #expect(row(input(internet: down(loss: config.silentLoss, ms: 20, dns: true))) == .internetDown)
    }

    @Test func delay() {
        // Delay and jitter take a tenth of the health score at 188 ms, counted as half the round trip plus jitter.
        #expect(row(input(internet: path(ms: 377, jitter: 0))) == .internetPoor)
        #expect(row(input(internet: path(ms: 375, jitter: 0))) == .healthy)
        #expect(row(input(internet: path(ms: 100, jitter: 139))) == .internetPoor)
        #expect(row(input(internet: path(ms: 100, jitter: 137))) == .healthy)
        // The part of the router in a delay of 200 ms and in one of 400 ms.
        func share(_ part: Double, of whole: Double) -> Row {
            row(input(router: path(ms: part * whole * 2, jitter: 0), internet: path(ms: whole * 2, jitter: 0)))
        }
        #expect(share(config.routerDelayShare + 0.001, of: 200) == .routerLink)
        #expect(share(config.routerDelayShare - 0.001, of: 200) == .unclear)
        #expect(share(config.cleanDelayShare + 0.001, of: 400) == .unclear)
        #expect(share(config.cleanDelayShare - 0.001, of: 400) == .internetPoor)
        // Harmful by itself, even if the rest of the path is much slower.
        #expect(row(input(router: path(ms: 380), internet: path(ms: 2000))) == .routerLink)
    }

    @Test func aFixedDelayIsCleanOnAFastLine() {
        let lossy = path(loss: 0.2)
        #expect(row(input(router: path(ms: 2 * config.cleanRouterDelayMs - 1, jitter: 0), internet: lossy)) == .internetPoor)
        #expect(row(input(router: path(ms: 2 * config.cleanRouterDelayMs + 1, jitter: 0), internet: path(loss: 0.2, ms: 150))) == .unclear)
    }

    @Test func limitsComeFromTheConfig() {
        var strict = config
        strict.internetLoss = 0.5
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
        #expect(diagnose(identity(NetType.vpn, "utun4", under: "en7"), radio(.off)) == .router)
    }

    @Test func aReadingFromAnotherAdapterIsNotUsed() {
        #expect(diagnose(identity(NetType.wifi, "en0"), weak) == .wifi)
        #expect(diagnose(identity(NetType.wifi, "en1"), weak) == .unknown)
        #expect(diagnose(identity(NetType.wifi, "en1"), radio(.off)) == .offline)
        #expect(diagnose(identity(NetType.ethernet, "en7"), weak) == .router)
    }
}

// MARK: - All combinations

/// The most that the evidence can support. It is written from the evidence, not from the rules.
private func isSupported(_ place: FaultLocation, by i: DiagnosisInput) -> Bool {
    let isVPN = i.connectionType == NetType.vpn
    let onWiFi = i.connectionType == NetType.wifi || (isVPN && i.wifi?.state == .joined)
    let sample = onWiFi ? i.wifi?.sample : nil
    let websitesFail = i.internet.map { !$0.internetReachable || $0.ipv4Unavailable } ?? false
    func delay(_ report: HealthReport) -> Double { (report.latencyMs ?? 0) / 2 + (report.jitterMs ?? 0) }
    let internetIsBad = i.internet.map { websitesFail || $0.loss >= 0.03 || delay($0) >= 187 } ?? false
    // Pings that reach the internet without harm have also crossed the link to the router without harm.
    let linkIsFine = i.internet.map { !internetIsBad && !$0.websitesFailing && $0.latencyMs != nil && $0.latencySources != [.http] } ?? false
    let routerIsBad = !linkIsFine && i.router.map { $0.loss >= 0.1 || delay($0) >= 110 } ?? false
    // HTTPS and some VPNs send lost packets again, so only pings that get lost confirm loss on the link.
    let isConfirmed = websitesFail || i.internet.map { ($0.latencySources == [.icmp] && $0.loss >= 0.03) || delay($0) >= 187 } ?? false
    switch place {
    case .unknown: return true
    case .none:
        return i.connectionType != NetType.offline && !internetIsBad && i.internet?.latencyMs != nil && i.internet?.websitesFailing == false
    case .offline:
        return i.connectionType == NetType.offline
            || (i.connectionType == NetType.wifi && (i.wifi?.state == .off || i.wifi?.state == .notJoined))
    case .loginPage:
        return i.loginPage == true && (websitesFail || i.internet?.latencyMs == nil || i.internet?.websitesFailing == true)
    case .wifi:
        guard let rssi = sample?.rssi else { return false }
        return routerIsBad && (rssi < -75 || sample?.noise.map { rssi - $0 < 15 } == true)
    case .router:
        guard onWiFi else { return routerIsBad && isConfirmed && (!isVPN || i.wifi != nil) }
        guard let rssi = sample?.rssi, let noise = sample?.noise else { return false }
        return routerIsBad && isConfirmed && rssi >= -67 && rssi - noise >= 25
    case .dns: return websitesFail && i.internet?.dnsFailing == true && (i.internet?.loss ?? 1) < 0.5
    case .internet:
        guard let internet = i.internet else { return false }
        if internet.ipv4Unavailable, internet.ipv6Reachable { return true }
        guard let router = i.router, internetIsBad else { return false }
        // Pings to the internet cross the link to the router. If they all come back, or come back
        // fast, then the link is not what loses or delays the router's own probes.
        let losesNothing = internet.latencyMs != nil && internet.latencySources != [.http] && internet.loss < 0.03 && (websitesFail || !isVPN)
        let link = path(ms: min(router.latencyMs ?? 0, internet.latencyMs ?? 0), jitter: min(router.jitterMs ?? 0, internet.jitterMs ?? 0))
        return (router.loss < 0.1 || losesNothing) && (websitesFail || delay(link) <= max(50, delay(internet) / 4))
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
            guard isSupported(place, by: input) else { Issue.record("\(place) for \(input)"); return }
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
            let internet = input.internet == nil ? shown.evidence.filter { $0.contains("Internet") || $0.contains("site") } : []
            let hasSignal = input.wifi?.sample?.rssi != nil && ![NetType.ethernet, NetType.tether].contains(input.connectionType)
            let signal = hasSignal ? [] : shown.evidence.filter { $0.lowercased().contains("signal") }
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
    static func afterAHealthyMinute(every step: Double = 1) -> Watch {
        var watch = Watch()
        watch.feed(input(), for: 60, every: step)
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
    private let slow = input(internet: path(ms: 620)), weakAndLossy = input(weak, router: path(loss: 0.2, ms: 5), internet: path(loss: 0.2))

    @Test func aClearOutageShowsAtOnceAndEndsAtOnce() {
        let outages: [(DiagnosisInput, FaultLocation)] = [
            (offline(radio(.off)), .offline), (input(radio(.off)), .offline), (offline(radio(.notJoined)), .offline), (offline(nil), .offline),
            (input(internet: down()), .internet), (input(router: path(loss: 0.8, ms: 5), internet: down()), .router),
            (input(weak, router: path(loss: 0.8, ms: 5), internet: down()), .wifi), (input(router: nil, internet: down()), .unknown),
            (input(internet: down(loss: 0, ms: 20, dns: true)), .dns), (input(internet: onlyIPv6()), .internet),
            (input(internet: down(), login: true), .loginPage)
        ]
        for (outage, place) in outages {
            var watch = Watch.afterAHealthyMinute()
            watch.feed(outage)
            #expect(watch.shown == FaultFinder.diagnose(outage))
            watch.feed(outage, for: 60)
            #expect(watch.places == [place])
            watch.feed(input())
            // Another connection is checked from the start.
            #expect(watch.shown.location == (outage.connectionType == NetType.offline ? .unknown : .none))
        }
    }

    @Test func theFirstReportsDoNotShowThatAllIsWell() throws {
        // The first lost pings are reported after 8 seconds. Until then the reports look clean.
        var watch = Watch()
        watch.feed(input(), for: 60)
        #expect(watch.places == [.unknown, .none])
        #expect(try #require(watch.first(.none)) > config.holdFor)
        // The first router probes can all come back by chance, so the internet is blamed for loss later than usual.
        let lossy = input(internet: path(loss: 0.3))
        var atStart = Watch(), later = Watch.afterAHealthyMinute()
        atStart.feed(lossy, for: 200)
        later.feed(lossy, for: 200)
        #expect(try #require(atStart.first(.internet)) > #require(later.first(.internet)) - 60 + 20)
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

    @Test(arguments: [1.0, 2, 5, 10]) func aQualityProblemMustLast(step: Double) throws {
        for (problem, place) in [(slow, FaultLocation.internet), (weakAndLossy, .wifi), (input(router: path(ms: 400), internet: path(ms: 420)), .router)] {
            var watch = Watch.afterAHealthyMinute(every: step)
            watch.feed(problem, for: 60, every: step)
            #expect(watch.places == [place])
            let named = try #require(watch.first(place)) - 60
            #expect(named >= config.holdFor && named <= config.holdFor + 2 * step)
        }
    }

    @Test(arguments: [1.0, 2, 5, 10]) func theLineStaysForAWhileAfterTheProblem(step: Double) throws {
        var watch = Watch()
        watch.feed(slow, for: 100, every: step)
        #expect(watch.shown.location == .internet)
        let evidence = watch.shown.evidence
        watch.feed(input(), for: 60, every: step)
        #expect(watch.places == [.unknown, .internet, .none])
        let cleared = try #require(watch.first(.none)) - 100
        #expect(cleared >= config.holdFor && cleared <= config.clearAfter + 2 * step)
        // Until then the line keeps the values that led to it.
        var waiting = Watch()
        waiting.feed(slow, for: 100, every: step)
        waiting.feed(input(), every: step)
        #expect(waiting.shown.location == .internet && waiting.shown.evidence == evidence)
    }

    @Test func aProblemEndsAtALowerLimitThanItStarts() {
        let start = config.internetLoss + 0.001, end = config.internetLoss * config.endShare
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
        for _ in 0..<20 {
            watch.feed(weakAndLossy, for: config.holdFor - 1)
            watch.feed(input(), for: config.holdFor)
        }
        #expect(watch.places.isEmpty)
    }

    @Test(arguments: [1.0, 5, 10]) func valuesThatSwingDoNotMakeTheLineFlicker(step: Double) {
        let pairs = [(input(), slow), (input(), weakAndLossy), (weakAndLossy, slow), (weakAndLossy, input(fair, router: path(loss: 0.2, ms: 5), internet: path(loss: 0.2))),
                     (input(router: path(loss: 0.2, ms: 5), internet: path(loss: 0.2)), input(internet: path(loss: 0.2))),
                     (input(internet: down()), input(router: path(loss: 0.2, ms: 5), internet: down()))]
        for (a, b) in pairs {
            var watch = Watch()
            for _ in 0..<150 { watch.feed(a, every: step); watch.feed(b, every: step) }
            #expect(watch.changes.count <= 4, "\(watch.changes)")
        }
    }

    @Test func aSignalAtTheLimitKeepsOnePlace() {
        // The rating changes with every reading, and the loss stays. Both ratings agree on the way to the router.
        var watch = Watch()
        for i in 0..<120 {
            watch.feed(input(signal(i % 2 == 0 ? -67 : -68), router: path(loss: 0.2, ms: 5), internet: path(loss: 0.2)), every: 5)
        }
        #expect(watch.changes.count <= 4, "\(watch.changes)")
        #expect([.router, .unknown].contains(watch.shown.location) && watch.places.allSatisfy { $0 != .wifi && $0 != .internet && $0 != .none })
    }

    @Test func movingCloserEndsTheWiFiLine() throws {
        var watch = Watch()
        watch.feed(weakAndLossy, for: 120)
        #expect(watch.shown.location == .wifi)
        // The signal is good at once. The old loss leaves the reports slowly.
        for second in 0..<120 {
            let loss = 0.2 * left(after: Double(second))
            watch.feed(input(router: path(loss: loss, ms: 5), internet: path(loss: loss)))
        }
        let end = try #require(watch.changes.first { $0.at > 120 }?.at) - 120
        #expect(end <= config.clearAfter + 1)
        #expect(watch.places.suffix(1) == [.none] && !watch.places.contains(.router))
    }

    @Test func thePlaceOfAnOutageMustBeSteady() {
        // The router recovers first. Its loss is still high when it already answers.
        var watch = Watch.afterAHealthyMinute()
        watch.feed(input(router: path(loss: 0.9, ms: 5), internet: down()), for: 60)
        // Half of the probes named the router. Less than that keeps it named.
        watch.feed(input(router: path(loss: 0.35, ms: 5), internet: down()), for: 60)
        watch.feed(input(router: path(loss: 0.2, ms: 5), internet: down()), for: config.holdFor)
        #expect(watch.places == [.router])
        watch.feed(input(router: path(loss: 0.2, ms: 5), internet: down()), for: 5)
        #expect(watch.places == [.router, .unknown])
        watch.feed(input(internet: down()), for: 20)
        #expect(watch.places == [.router, .unknown, .internet])
    }

    @Test func anOutageDoesNotHideAPlaceThatWasAlreadyNamed() {
        // Heavy loss makes some website checks fail too. The router loss swings around the limit for an outage.
        let lossy = input(router: path(loss: 0.4, ms: 5), internet: path(loss: 0.4))
        var watch = Watch.afterAHealthyMinute()
        watch.feed(lossy, for: 60)
        #expect(watch.shown.location == .router)
        for loss in [0.45, 0.55, 0.4, 0.6] { watch.feed(input(router: path(loss: loss, ms: 5), internet: down(loss: 0.5, ms: 20)), for: 8) }
        watch.feed(lossy, for: 60)
        #expect(watch.places.filter { $0 != .router }.count <= 1 && watch.places.count <= 3, "\(watch.changes)")
        #expect(watch.shown.location == .router)
    }

    @Test func lossThatIsLeftFromAnOutageNamesNothing() {
        for (signal, routerLoss, place) in [(good, 1.0, FaultLocation.router), (weak, 1, .wifi), (good, 0, .internet)] {
            var watch = Watch.afterAHealthyMinute()
            watch.feed(input(signal, router: path(loss: routerLoss, ms: 5), internet: down()), for: 60)
            for second in 0..<90 {
                let loss = left(after: Double(second))
                watch.feed(input(signal, router: path(loss: loss * routerLoss, ms: 5), internet: path(loss: loss)))
            }
            #expect(watch.places == [place, .unknown, .none], "\(watch.changes)")
        }
    }

    @Test func aPoorConnectionThatGoesDownIsPoorAgainAfterwards() {
        var watch = Watch.afterAHealthyMinute()
        for _ in 0..<3 {
            watch.feed(input(internet: path(loss: 0.4)), for: 60)
            watch.feed(input(internet: down(loss: 0.4, ms: 20)), for: 12)
        }
        #expect(watch.changes.dropFirst().map(\.shown.summary) == [
            "The internet connection is poor. Pause large transfers or restart the modem.",
            "The internet connection is down. Restart the modem or ask your provider.",
            "The internet connection is poor. Pause large transfers or restart the modem.",
            "The internet connection is down. Restart the modem or ask your provider.",
            "The internet connection is poor. Pause large transfers or restart the modem.",
            "The internet connection is down. Restart the modem or ask your provider."
        ])
    }

    @Test func aReportThatIsMissingForAMomentKeepsAProvenPlace() {
        var watch = Watch()
        watch.feed(weakAndLossy, for: 60)
        watch.feed(input(weak, router: path(loss: 0.3, ms: 5), internet: nil), for: 15)
        watch.feed(input(router: path(loss: 0.3, ms: 5), internet: nil), for: 3)
        watch.feed(weakAndLossy, for: 60)
        #expect(watch.places == [.unknown, .wifi])
    }

    @Test func aRouterKnownToDropItsOwnProbesIsNotBlamed() {
        let own = input(router: path(loss: 0.3, ms: 5)), both = input(router: path(loss: 0.3, ms: 5), internet: path(loss: 0.2))
        func places(after first: [(DiagnosisInput, Double)]) -> Set<FaultLocation> {
            var watch = Watch()
            for (input, seconds) in first { watch.feed(input, for: seconds) }
            let before = watch.time
            watch.feed(both, for: 300)
            return Set(watch.changes.filter { $0.at > before }.map(\.shown.location))
        }
        #expect(places(after: [(input(), 300)]) == [.router])
        #expect(places(after: [(own, 300)]) == [.unknown])
        // Some minutes with a clean router, or another network, and it counts again.
        #expect(places(after: [(own, 300), (input(), 300)]) == [.unknown])
        #expect(places(after: [(own, 300), (input(), 900)]) == [.router])
        #expect(places(after: [(own, 300), (input(router: nil, internet: nil, login: nil), 1), (input(), 60)]) == [.router])
        // A VPN can send lost packets again, so its pings do not show that the link is clean.
        var vpn = Watch()
        var ownVPN = own, bothVPN = both
        ownVPN.connectionType = NetType.vpn; bothVPN.connectionType = NetType.vpn
        vpn.feed(ownVPN, for: 300)
        vpn.feed(bothVPN, for: 60)
        #expect(vpn.shown.location == .router)
    }

    @Test func aFailedWebsiteCheckIsNeverShownAsHealthy() {
        var watch = Watch.afterAHealthyMinute()
        watch.feed(input(internet: failing()))
        #expect(watch.shown.summary == "Websites did not load. Checking again.")
        watch.feed(input())
        #expect(watch.shown.location == .none)
    }

    @Test func aNetworkWithoutPingsGetsAnAnswer() {
        // HTTPS works, and the router drops probes. Only a comparison with pings could tell why.
        var watch = Watch()
        watch.feed(input(router: path(loss: 0.3, ms: 5), internet: path(https: true)), for: 60)
        #expect(watch.places == [.unknown, .unknown])
        #expect(watch.shown.summary == "The internet does not answer pings, so its quality is unknown.")
    }

    @Test func aGapStartsFromScratch() {
        let gaps: [Double] = [config.maxGap + 1, 8 * 3600, -5]
        for gap in gaps {
            var watch = Watch()
            watch.feed(slow, for: 60)
            #expect(watch.shown.location == .internet)
            // What was proven before the gap is gone, and so is most of a new proof.
            watch.feed(slow, every: gap)
            #expect(watch.shown.location == .unknown)
            watch.feed(slow, for: config.holdFor - 1)
            #expect(watch.shown.location == .unknown)
            watch.feed(slow, for: 2)
            #expect(watch.shown.location == .internet)
            watch.feed(input(), every: gap)
            #expect(watch.shown.location == .unknown)
            watch.feed(input(), for: config.holdFor + 1)
            #expect(watch.shown.location == .none)
        }
        // The slowest pace of updates is not a gap.
        var watch = Watch()
        watch.feed(slow, for: 60)
        watch.feed(slow, every: config.maxGap)
        #expect(watch.shown.location == .internet)
    }

    @Test func anotherConnectionStartsFromScratch() {
        var watch = Watch()
        watch.feed(weakAndLossy, for: 60)
        #expect(watch.shown.location == .wifi)
        watch.feed(input(weak, type: NetType.ethernet, router: path(loss: 0.2, ms: 5), internet: path(loss: 0.2)))
        #expect(watch.shown.location == .unknown)
        watch.feed(input(weak, type: NetType.ethernet), for: 30)
        #expect(watch.places == [.unknown, .wifi, .unknown, .none])
    }

    @Test func anOldRadioReadingIsNotUsed() {
        var fresh = Watch(), old = Watch()
        for _ in 0..<60 {
            fresh.feed(weakAndLossy, readingAge: config.readingMaxAge)
            old.feed(weakAndLossy, readingAge: config.readingMaxAge + 1)
        }
        #expect(fresh.shown.location == .wifi)
        #expect(old.shown.location == .unknown && !old.places.contains(.wifi))
        var off = Watch()
        off.feed(input(radio(.off)), readingAge: config.readingMaxAge + 1)
        #expect(off.shown.location != .offline)
    }

    @Test func steadyInputEndsAtTheAnswerOfTheTable() {
        for (row, _, cases) in table {
            for c in cases {
                var watch = Watch()
                // 3% loss needs five minutes to prove its place. All others need less.
                watch.feed(c.input, for: 300, every: 5)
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
                #expect(watch.seconds[place] ?? 0 <= 80 && watch.shown.location == .none)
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

    @Test func aLossyRouterIsNamedAndStaysNamed() {
        for (loss, share) in [(0.2, 0.9), (0.3, 0.9), (0.6, 0.7), (0.85, 0.7)] {
            for seed in seeds {
                let watch = Simulation(link: { _ in Leg(loss: loss) }).run(600, seed: seed)
                expect(watch, onlyNames: [.router], seed)
                #expect(watch.seconds[.router] ?? 0 >= share * 600 - 150, "loss \(loss), seed \(seed): \(watch.changes)")
            }
        }
    }

    @Test func aPoorInternetConnectionIsNamed() {
        for beyond in [Leg(loss: 0.2, ms: 15), Leg(ms: 600)] {
            for seed in seeds {
                // A normal link also loses a packet now and then.
                let watch = Simulation(link: { _ in Leg(loss: 0.01) }, beyond: { $0 < 60 ? Leg(ms: 15) : beyond }).run(600, seed: seed)
                expect(watch, onlyNames: [.internet], seed)
                #expect(watch.seconds[.internet] ?? 0 >= 300, "seed \(seed): \(watch.changes)")
            }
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
