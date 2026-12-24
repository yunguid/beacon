import Foundation
import Testing
@testable import Beacon

@Suite struct InternetAccessTests {
    @Test func ordinaryPagesAreAccepted() {
        #expect(Latency.InternetSite.fastly.accepts(status: 200,
            body: "User-agent: *\nDisallow: /ja/*\nDisallow: /labs/*\n"))
        #expect(Latency.InternetSite.fastly.accepts(status: 200, body: "# rules\nuser-agent: *\ndisallow:\n"))
        #expect(Latency.InternetSite.google.accepts(status: 200,
            body: "Google is built by a large team of engineers, designers, researchers, robots, and others.\n"))
    }

    @Test(arguments: Latency.InternetSite.allCases)
    func portalAndAllowlistedConnectivityPagesAreRejected(site: Latency.InternetSite) {
        for body in ["", "<html>Sign in to United Wi-Fi</html>",
                     "<TITLE>Success</TITLE><BODY>Success</BODY>", "fl=123\nh=1.1.1.1\ncolo=ORD\n",
                     "<html>User-agent: * Disallow: / Please sign in</html>", "success\n"] {
            #expect(!site.accepts(status: 200, body: body))
        }
        for status in [0, 204, 302, 403, 511] {
            #expect(!site.accepts(status: status,
                body: "Google is built by a large team\nUser-agent: *\nDisallow: /\n"))
        }
    }

    @Test func pingAndAppleSuccessDoNotProveInternetAccess() {
        let r = Latency.decide(echoes: [.init(ms: 657, hops: 10)], gatewayMs: nil,
            portal: .internet, internetChecks: ["example.com": false, "www.google.com": false],
            httpFallback: { Issue.record("ping should remain the latency source"); return nil })
        #expect(r.ms == 657)
        #expect(r.source == .icmp)
        #expect(!r.internetReachable)
    }

    @Test func oneWorkingSiteIsEnough() {
        let r = Latency.decide(echoes: [], gatewayMs: nil, portal: .unknown,
            internetChecks: ["example.com": false, "www.google.com": true], httpFallback: { nil })
        #expect(r.internetReachable)
    }

    @Test func cloudflareTraceDoesNotProveOrdinaryInternetAccess() {
        let r = Latency.decide(echoes: [], gatewayMs: nil, portal: .internet,
            internetChecks: ["example.com": false, "www.google.com": false], httpFallback: { 700 })
        #expect(r.ms == 700)
        #expect(r.source == .http)
        #expect(!r.internetReachable)
    }

    @Test func portalWithoutWanPingSkipsFallback() {
        let r = Latency.decide(echoes: [.init(ms: 1, hops: 1)], gatewayMs: nil, portal: .portal,
            internetChecks: [:], httpFallback: { Issue.record("portal must skip fallback"); return nil })
        #expect(r.ms == nil)
        #expect(!r.internetReachable)
    }

    @Test func localCurlFailuresAreNotNetworkFailures() {
        #expect(Latency.isLocalCurlFailure(code: 56, stderr: "curl: (56) Failure writing output to destination"))
        #expect(Latency.isLocalCurlFailure(code: 23, stderr: ""))
        #expect(!Latency.isLocalCurlFailure(code: 56, stderr: "curl: (56) Recv failure: Connection reset by peer"))
        #expect(!Latency.isLocalCurlFailure(code: 6, stderr: "curl: (6) Could not resolve host: example.com"))
        #expect(!Latency.isLocalCurlFailure(code: 28, stderr: "curl: (28) Operation timed out"))
    }

    static let googlePage = "Google is built by a large team of engineers.\n"

    @Test func onlyAWholeReplyWithTheRightPageProvesAccess() {
        func check(_ ending: HTTPReply.Ending, _ status: Int?, _ body: String) -> Latency.InternetCheck {
            Latency.judge(HTTPReply(ending: ending, status: status, body: Data(body.utf8)), from: .google, seconds: 0.5)
        }
        #expect(check(.complete, 200, Self.googlePage).summary == "ok(0.50s)")
        #expect(check(.complete, 200, "<html>Sign in</html>").summary == "FAIL(HTTP 200 unexpected body,0.50s)")
        #expect(check(.complete, 302, Self.googlePage).summary == "FAIL(HTTP 302 unexpected body,0.50s)")
        #expect(check(.tooLarge, 200, Self.googlePage).summary == "FAIL(reply too large,0.50s)")
        #expect(check(.failed("reply cut short"), 200, Self.googlePage).summary == "FAIL(reply cut short,0.50s)")
        #expect(check(.unmeasured("this Mac stalled"), nil, "").summary == "unmeasured(this Mac stalled)")
        #expect(check(.proxied, nil, "").summary == "unmeasured(went through a proxy)")
        let unresolved = check(.unresolved("unresolved DNS -65554"), nil, "")
        #expect(unresolved.summary == "FAIL(unresolved DNS -65554,0.50s)" && unresolved.unresolved)
        #expect(!check(.failed("timed out"), nil, "").unresolved)
    }

    /// Network.framework only prefers to go without a proxy. curl always does.
    @Test func aProxiedFetchIsRepeatedWithCurlInTheTimeThatIsLeft() throws {
        let request = try #require(Latency.websiteRequest(.google))
        var asked: [(url: String, family: IPVersion?, timeout: TimeInterval)] = []
        func fetch(_ ending: HTTPReply.Ending, taking seconds: TimeInterval = 0, timeout: TimeInterval = 8) -> HTTPReply {
            Latency.fetchDirectly(request, family: .ipv6, timeout: timeout,
                fetch: { _, _, _ in Thread.sleep(forTimeInterval: seconds); return HTTPReply(ending: ending, status: 200) },
                curl: { asked.append(($0.url, $1, $2)); return HTTPReply(ending: .complete, status: 204) })
        }
        for ending in [HTTPReply.Ending.complete, .tooLarge, .failed("timed out"), .unresolved("no name"), .unmeasured("stalled")] {
            #expect(fetch(ending).ending == ending && fetch(ending).status == 200)
        }
        #expect(asked.isEmpty)
        #expect(fetch(.proxied, taking: 0.2).status == 204)
        let repeated = try #require(asked.first)
        #expect(asked.count == 1 && repeated.url == request.url && repeated.family == .ipv6)
        #expect(repeated.timeout > 1 && repeated.timeout <= 7.8)
        // For curl a limit of zero seconds would mean no limit.
        _ = fetch(.proxied, taking: 0.02, timeout: 0.01)
        #expect(asked.last?.timeout == 1)
    }

    @Test func curlArgumentsKeepEveryRule() {
        #expect(Latency.curlArguments("https://example.com/a", headers: ["Accept: */*"], family: .ipv4, timeout: 7.2, report: "%{http_code}")
            == ["-q", "--ipv4", "--noproxy", "*", "-sS", "--proto", "=https", "--max-time", "8", "--max-redirs", "0",
                "--max-filesize", "65536", "-H", "Accept: */*", "-w", "\n%{http_code}", "https://example.com/a"])
        let portal = Latency.curlArguments("http://example.com/", headers: [], family: nil, timeout: 4, report: "x")
        #expect(portal.starts(with: ["-q", "--noproxy", "*", "-sS", "--proto", "=http", "--max-time", "4"]))
    }

    @Test func curlOutcomesKeepTheirMeaning() {
        func reply(_ outcome: ProcResult.Outcome, _ output: String = "\n000", stderr: String = "") -> HTTPReply {
            Latency.curlReply(from: ProcResult(outcome: outcome, stdout: "", stderr: stderr, stdoutData: Data(output.utf8)))
        }
        let good = reply(.exited(0), "two\nlines\n\n200")
        #expect(good.ending == .complete && good.status == 200 && good.text() == "two\nlines\n")
        #expect(reply(.exited(6)).ending == .unresolved("curl 6 unresolved"))
        #expect(reply(.exited(28)).ending == .failed("curl 28"))
        // A DNS server that never answers, and then a site that does not.
        #expect(reply(.exited(28), stderr: "curl: (28) Resolving timed out after 8002 milliseconds").ending == .unresolved("curl 28 unresolved"))
        #expect(reply(.exited(28), stderr: "curl: (28) Connection timed out after 8002 milliseconds").ending == .failed("curl 28"))
        #expect(reply(.exited(60)).ending == .failed("curl 60"))
        #expect(reply(.exited(63), "part\n200").ending == .tooLarge)
        #expect(reply(.exited(23)).ending == .unmeasured("curl 23 local: "))
        #expect(reply(.launchFailed("no curl"), "").ending == .unmeasured("no curl"))
        #expect(reply(.timedOut, "").ending == .unmeasured("curl hung"))
        #expect(reply(.signaled(9), "").ending == .unmeasured("curl killed by signal 9"))
        #expect(reply(.outputIncomplete, "").ending == .unmeasured("curl output incomplete"))
        // A login page that never ends keeps its status and the part that arrived.
        let cut = reply(.exited(28), "<html>\n200")
        #expect(cut.status == 200 && cut.text() == "<html>")
    }

    @Test func withoutAnIPv6RouteNothingIsFetched() {
        let check = Latency.checkInternet(.google, family: .ipv6, hasIPv6Route: { false })
        #expect(check.summary == "FAIL(no IPv6 route,0.00s)" && !check.unresolved)
    }

    @Test func websitesAreCheckedEveryCycleOnlyWhenSomethingLooksOff() {
        let good = Latency.decide(echoes: [.init(ms: 9, hops: 9)], gatewayMs: nil, portal: .internet,
                                  internetChecks: [:], httpFallback: { nil })
        func due(_ since: Int, _ web: InternetStatus = .reachable, _ p: WanProbe? = nil, changed: Bool = false) -> Bool {
            Latency.websiteCheckDue(cyclesSinceCheck: since, lastWebsites: web, previous: p ?? good, networkChanged: changed)
        }
        #expect(!due(0)); #expect(!due(3)); #expect(due(4))
        #expect(due(0, .unreachable)); #expect(due(0, .unknown))
        #expect(due(0, changed: true))
        #expect(Latency.websiteCheckDue(cyclesSinceCheck: 0, lastWebsites: .reachable, previous: nil, networkChanged: false))
        let lossy = Latency.decide(echoes: [.init(ms: 9, hops: 9), nil], gatewayMs: nil, portal: .internet,
                                   internetChecks: [:], httpFallback: { nil })
        #expect(due(0, .reachable, lossy))
        let dark = Latency.decide(echoes: [nil], gatewayMs: nil, portal: .unknown, internetChecks: [:], httpFallback: { nil })
        #expect(due(0, .reachable, dark))
    }

    @Test func helperKilledBySignalIsReportedAsSuch() {
        let r = runProcess("/bin/sh", ["-c", "kill -TERM $$"])
        #expect(r.outcome == .signaled(SIGTERM))
    }

    @Test func helperStderrIsCaptured() {
        let r = runProcess("/bin/sh", ["-c", "echo oops >&2; exit 3"])
        #expect(r.stderr == "oops")
        #expect(r.outcome == .exited(3))
    }

    @Test func failedHelperCannotReturnSuccessfulOutput() {
        #expect(runProc("/bin/sh", ["-c", "printf 200; exit 1"], requireSuccess: true) == nil)
        #expect(runProc("/bin/sh", ["-c", "printf 200"], requireSuccess: true) == "200")
    }
}

@Suite struct CaptivePortalTests {
    @Test func appleSuccessPageIsInternet() {
        let body = "<HTML><HEAD><TITLE>Success</TITLE></HEAD><BODY>Success</BODY></HTML>"
        #expect(Latency.classifyPortal(status: 200, body: body) == .internet)
    }

    @Test func loginPageIsPortal() {
        let body = "<html><head><title>Hilton Honors</title></head><body>Sign in to use the internet</body></html>"
        #expect(Latency.classifyPortal(status: 200, body: body) == .portal)
    }

    @Test(arguments: [302, 511])
    func interceptStatusIsPortal(status: Int) {
        #expect(Latency.classifyPortal(status: status, body: "") == .portal)
    }

    @Test func noResponseIsUnknown() {
        #expect(Latency.classifyPortal(status: 0, body: "") == .unknown)
    }

    @Test func emptyOkIsUnknown() {
        #expect(Latency.classifyPortal(status: 200, body: "") == .unknown)
    }

    /// A login wall may send half a page, never end, or never stop. It is a login wall all the same.
    @Test func aReplyIsJudgedHoweverItEnded() {
        func judge(_ ending: HTTPReply.Ending, _ status: Int?, _ body: String = "") -> Latency.Captive {
            Latency.judgePortal(HTTPReply(ending: ending, status: status, body: Data(body.utf8)))
        }
        let success = "<HTML><HEAD><TITLE>Success</TITLE></HEAD><BODY>Success</BODY></HTML>"
        #expect(judge(.complete, 200, success) == .internet)
        #expect(judge(.failed("timed out"), 200, success) == .internet)
        #expect(judge(.failed("timed out"), 200, "<html>Welcome") == .portal)
        #expect(judge(.failed("reply cut short"), 302) == .portal)
        #expect(judge(.tooLarge, 200) == .portal)
        #expect(judge(.tooLarge, 200, String(repeating: "x", count: 65_536)) == .portal)
        #expect(judge(.tooLarge, 404) == .unknown)
        #expect(judge(.failed("timed out"), 200) == .unknown)
        for ending in [HTTPReply.Ending.failed("timed out"), .unresolved("no name"), .unmeasured("stalled"), .proxied] {
            #expect(judge(ending, nil) == .unknown)
        }
    }

    /// Only the start of a page is examined, so a long page cannot hide what it is.
    @Test func aLongPageIsJudgedByItsStart() {
        let page = Data(("<html>" + String(repeating: "x", count: 3000)).utf8) + Data([0xff])
        #expect(Latency.judgePortal(HTTPReply(ending: .complete, status: 200, body: page)) == .portal)
    }

    /// Hotels write their login pages in every language and encoding.
    @Test func aLoginPageCanHaveAnyEncoding() {
        func judge(_ body: Data) -> Latency.Captive { Latency.judgePortal(HTTPReply(ending: .complete, status: 200, body: body)) }
        // "Gäste" in Latin-1. No UTF-8 text has this byte in this place.
        #expect(judge(Data("<html>G".utf8) + [0xe4] + Data("ste".utf8)) == .portal)
        // Each character has three bytes, so in two of these pages the part that is examined ends inside one.
        for start in ["", "x", "xx"] {
            #expect(judge(Data((start + String(repeating: "\u{3042}", count: 1000)).utf8)) == .portal, "after \(start.count) bytes")
        }
        #expect(judge(Data()) == .unknown)
    }
}

@Suite struct EchoJudgeTests {
    @Test func farEchoIsWan() {
        let r = Latency.EchoReply(ms: 40, hops: 12)
        #expect(Latency.judge(r, gatewayMs: nil) == .wan(40))
    }

    @Test func nearbyEchoIsOnPath() {
        let r = Latency.EchoReply(ms: 2, hops: 2)
        #expect(Latency.judge(r, gatewayMs: nil) == .onPath)
    }

    @Test func gatewaySpeedEchoIsOnPath() {
        let r = Latency.EchoReply(ms: 6, hops: 5)
        #expect(Latency.judge(r, gatewayMs: 4) == .onPath)
    }

    @Test func missingTtlOrReplyIsLost() {
        #expect(Latency.judge(Latency.EchoReply(ms: 30, hops: nil), gatewayMs: nil) == .noReply)
        #expect(Latency.judge(nil, gatewayMs: nil) == .noReply)
    }

    @Test(arguments: [(64, 0), (57, 7), (118, 10), (250, 5)])
    func hopsFromTtl(ttl: Int, hops: Int) {
        #expect(Latency.inferredHops(ttl: ttl) == hops)
    }
}

@Suite struct DecideTests {
    let far = Latency.EchoReply(ms: 25, hops: 10)
    let slow = Latency.EchoReply(ms: 90, hops: 12)
    let near = Latency.EchoReply(ms: 1, hops: 1)

    @Test func publishesFastestWanEcho() {
        let r = Latency.decide(echoes: [slow, far, near, nil], gatewayMs: nil, portal: .internet, internetChecks: ["example.com": true],
                               httpFallback: { Issue.record("fallback must not run"); return nil })
        #expect(r.ms == 25)
        #expect(r.source == .icmp)
        #expect(r.rejected == 1)
        #expect(r.failed == 1)
        #expect(r.total == 4)
    }

    @Test func loginWallPreservesWanPing() {
        let r = Latency.decide(echoes: [far, near], gatewayMs: nil, portal: .portal, internetChecks: ["example.com": false],
                               httpFallback: { Issue.record("fallback must not run"); return 1363 })
        #expect(r.ms == 25)
        #expect(r.source == .icmp)
        #expect(r.captive)
        #expect(!r.internetReachable)
        #expect(r.rejected == 1)
    }

    @Test func fallsBackToHttpTrace() {
        let r = Latency.decide(echoes: [near, nil], gatewayMs: nil, portal: .unknown, internetChecks: ["example.com": false], httpFallback: { 70 })
        #expect(r.ms == 70)
        #expect(r.source == .http)
    }

    @Test func nothingUsableCountsAsFailure() {
        let r = Latency.decide(echoes: [nil], gatewayMs: nil, portal: .unknown, internetChecks: ["example.com": false], httpFallback: { nil })
        #expect(r.ms == nil)
        // Never more failures than probes: logged loss stays within 0–100%.
        #expect(r.failed == 1)
        #expect(r.total == 1)
    }

    @Test func unmeasuredEchoesAreNeitherLostNorCounted() {
        let r = Latency.decide(echoes: [far, nil, nil], unmeasured: [1], gatewayMs: nil, portal: .internet,
                               internetChecks: ["example.com": true], httpFallback: { nil })
        #expect(r.verdicts == [.wan(25), .unmeasured, .noReply])
        #expect(r.failed == 1)
        #expect(r.total == 2)
        #expect(r.measured)
    }

    @Test func internetStatusDistinguishesUnknown() {
        func probe(_ checks: [String: Bool]) -> WanProbe {
            Latency.decide(echoes: [far], gatewayMs: nil, portal: .internet, internetChecks: checks, httpFallback: { nil })
        }
        #expect(probe(["example.com": false, "www.google.com": true]).internet == .reachable)
        #expect(probe(["example.com": false]).internet == .unreachable)
        #expect(probe([:]).internet == .unknown)
        let nothing = Latency.decide(echoes: [nil], unmeasured: [0], gatewayMs: nil, portal: .unknown,
                                     internetChecks: [:], httpFallback: { nil })
        #expect(!nothing.measured)
        #expect(nothing.corroboratesOutage)
    }
}

@Suite struct LatencyWindowTests {
    // Hotel minute, 2026-09-24T10:48:33Z: these two samples, and no others.
    static let icmp = 25.364999999999998
    static let handshake = 1363.3949756622314

    func shown(_ pairs: [(Double, String)]) -> Double? {
        var samples: [Double] = []
        var src: String?
        for (ms, s) in pairs {
            pushLatency(ms, src: s, into: &samples, source: &src, limit: Configuration.monitoring.displayLatencyReadings)
        }
        return median(samples)
    }

    @Test func blendedMedianReproducesPhantom694() throws {
        let phantom = try #require(median([Self.icmp, Self.handshake]))
        #expect(abs(phantom - 694.3799878311157) < 0.001)
    }

    @Test func handshakeDoesNotAverageWithIcmp() {
        #expect(shown([(Self.icmp, "icmp"), (Self.handshake, "tls")]) == Self.handshake)
    }

    @Test func laterIcmpReplacesHandshake() {
        #expect(shown([(Self.handshake, "tls"), (Self.icmp, "icmp")]) == Self.icmp)
    }

    @Test func sameSourceKeepsWindowCapped() {
        let pairs = (1...(Configuration.monitoring.displayLatencyReadings + 3)).map { (Double($0), "icmp") }
        var samples: [Double] = []
        var src: String?
        for (ms, s) in pairs {
            pushLatency(ms, src: s, into: &samples, source: &src, limit: Configuration.monitoring.displayLatencyReadings)
        }
        #expect(samples.count == Configuration.monitoring.displayLatencyReadings)
        #expect(samples.first == 4)
    }
}
