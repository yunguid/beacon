import Foundation
import Testing
@testable import Beacon

// MARK: - Request

@Suite struct HTTPRequestTests {
    @Test func websiteRequestAsSent() throws {
        let request = try #require(Latency.websiteRequest(.google))
        let nonce = try #require(request.text.range(of: "[0-9A-F-]{36}", options: .regularExpression))
        #expect(request.text.replacingCharacters(in: nonce, with: "NONCE") == """
            GET /humans.txt?beacon=NONCE HTTP/1.1\r
            Host: www.google.com\r
            User-Agent: Mozilla/5.0 (compatible; Beacon)\r
            Accept: */*\r
            Cache-Control: no-cache\r
            Accept-Encoding: identity\r
            Connection: close\r
            \r

            """)
        #expect(request.secure && request.host == "www.google.com" && request.port == 443)
        // The nonce keeps caches on the way from answering, so it must be new every time.
        #expect(Latency.websiteRequest(.google)?.url != request.url)
    }

    @Test func portalRequestAsSent() throws {
        let request = try #require(Latency.captiveRequest)
        #expect(request.text == """
            GET /hotspot-detect.html HTTP/1.1\r
            Host: captive.apple.com\r
            User-Agent: CaptiveNetworkSupport/1.0 wispr\r
            Accept: */*\r
            Connection: close\r
            \r

            """)
        #expect(!request.secure && request.host == "captive.apple.com" && request.port == 80)
    }

    @Test(arguments: Latency.InternetSite.allCases)
    func everySiteHasASecureRequest(site: Latency.InternetSite) {
        #expect(Latency.websiteRequest(site)?.secure == true)
        #expect(Latency.websiteRequest(site)?.host == site.rawValue)
    }

    @Test func unusualPortIsPartOfTheHostHeader() throws {
        let request = try #require(HTTPRequest("http://localhost:8080", headers: []))
        #expect(request.text == "GET / HTTP/1.1\r\nHost: localhost:8080\r\nConnection: close\r\n\r\n")
        #expect(request.port == 8080)
    }

    @Test func ipv6LiteralHostsAreBracketedInHostHeader() throws {
        let standard = try #require(HTTPRequest("https://[2001:db8::1]/status", headers: []))
        #expect(standard.host == "2001:db8::1")
        #expect(standard.port == 443)
        #expect(standard.text == "GET /status HTTP/1.1\r\nHost: [2001:db8::1]\r\nConnection: close\r\n\r\n")

        let withPort = try #require(HTTPRequest("http://[2001:db8::1]:8080/check?a=1", headers: []))
        #expect(withPort.host == "2001:db8::1")
        #expect(withPort.port == 8080)
        #expect(withPort.text == "GET /check?a=1 HTTP/1.1\r\nHost: [2001:db8::1]:8080\r\nConnection: close\r\n\r\n")

        let loopback = try #require(HTTPRequest("http://[::1]:80/", headers: []))
        #expect(loopback.host == "::1")
        #expect(loopback.text == "GET / HTTP/1.1\r\nHost: [::1]\r\nConnection: close\r\n\r\n")
    }

    @Test(arguments: ["", "www.google.com/humans.txt", "ftp://www.google.com/", "https:///humans.txt", "http://localhost:70000/"])
    func otherAddressesAreRefused(url: String) {
        #expect(HTTPRequest(url, headers: []) == nil)
    }
}

// MARK: - Reply parser

private struct Parsed: Equatable {
    var status: Int?
    var body: String
    var progress: HTTPResponseParser.Progress
}

private func parse(_ pieces: [Data], closed: Bool = true, config: HTTPFetchConfig = HTTPFetchConfig()) -> Parsed {
    var parser = HTTPResponseParser(config: config)
    for piece in pieces { parser.append(piece) }
    if closed { parser.end() }
    return Parsed(status: parser.status, body: String(decoding: parser.body, as: UTF8.self), progress: parser.progress)
}

private func parse(_ text: String, closed: Bool = true, config: HTTPFetchConfig = HTTPFetchConfig()) -> Parsed {
    parse([Data(text.utf8)], closed: closed, config: config)
}

/// Headers, a blank line and a body, with the line ends that HTTP asks for.
private func reply(_ headers: String..., body: String = "") -> String {
    headers.map { $0 + "\r\n" }.joined() + "\r\n" + body
}

/// Repeats the same "random" choices on every run.
private struct FixedRandom: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return z ^ (z >> 31)
    }
}

@Suite struct HTTPResponseParserTests {
    struct Sample: CustomTestStringConvertible {
        let name: String, text: String, status: Int, body: String
        /// Nothing but the end of the connection says where the body ends.
        var endsAtClose = false
        var testDescription: String { name }
    }

    static let ok = "HTTP/1.1 200 OK", chunked = "Transfer-Encoding: chunked"
    static let samples = [
        Sample(name: "length", text: reply(ok, "Server: test", "Content-Length: 5", body: "hello"), status: 200, body: "hello"),
        Sample(name: "empty body", text: reply(ok, "Content-Length: 0"), status: 200, body: ""),
        Sample(name: "length twice", text: reply(ok, "content-length:5", "CONTENT-LENGTH: \t5 ", body: "hello"), status: 200, body: "hello"),
        Sample(name: "chunks", text: reply(ok, chunked, body: "4\r\nhell\r\n1\r\no\r\n0\r\n\r\n"), status: 200, body: "hello"),
        Sample(name: "chunk extensions and trailers",
               text: reply(ok, "transfer-encoding: Chunked", body: "00A;name=\"value\"\r\n0123456789\r\nb \r\nhello world\r\n000\r\nExpires: never\r\nX: y\r\n\r\n"),
               status: 200, body: "0123456789hello world"),
        Sample(name: "chunks win over a length", text: reply(ok, "Content-Length: 2", chunked, chunked, body: "5\r\nhello\r\n0\r\n\r\n"), status: 200, body: "hello"),
        Sample(name: "line ends inside the body", text: reply(ok, chunked, body: "6\r\n\r\n0\r\n\n\r\n0\r\n\r\n"), status: 200, body: "\r\n0\r\n\n"),
        Sample(name: "until close", text: reply("HTTP/1.0 200 OK", "Server: test", body: "hello"), status: 200, body: "hello", endsAtClose: true),
        Sample(name: "no headers at all", text: "HTTP/1.1 200 OK\r\n\r\n<html>", status: 200, body: "<html>", endsAtClose: true),
        Sample(name: "bare newlines, no reason", text: "HTTP/1.1 302\nLocation: http://login.example.com/\nContent-Length: 3\n\nabc", status: 302, body: "abc"),
        Sample(name: "chunks with bare newlines", text: "HTTP/1.1 200 \n\(chunked)\n\n5\nhello\n0\n\n", status: 200, body: "hello"),
        Sample(name: "continued header", text: reply(ok, "Set-Cookie: a=b;", "\tContent-Length: 1", "Content-Length: 5", body: "hello"), status: 200, body: "hello"),
        Sample(name: "100 Continue first", text: reply("HTTP/1.1 100 Continue") + reply("HTTP/1.1 511 Login", "Content-Length: 5", body: "hello"), status: 511, body: "hello"),
        Sample(name: "several notes first",
               text: reply("HTTP/1.1 100", "Content-Length: 1", chunked) + reply("HTTP/1.1 103 Early Hints", "Link: </a.css>") + reply(ok, "Content-Length: 5", body: "hello"),
               status: 200, body: "hello"),
        Sample(name: "204", text: reply("HTTP/1.1 204 No Content", "Content-Length: 5"), status: 204, body: ""),
        Sample(name: "304", text: reply("HTTP/1.1 304 Not Modified", chunked), status: 304, body: ""),
        Sample(name: "101", text: reply("HTTP/1.1 101 Switching Protocols", "Upgrade: other"), status: 101, body: "")
    ]

    @Test(arguments: samples)
    func readsTheSameHoweverItIsSplit(sample: Sample) {
        let data = Data(sample.text.utf8)
        let expected = Parsed(status: sample.status, body: sample.body, progress: .complete)
        #expect(parse([data]) == expected)
        for split in 0...data.count {
            // The second piece keeps its indexes from `data`, as data from the system may.
            #expect(parse([data[..<split], data[split...]]) == expected, "split at \(split)")
        }
        #expect(parse(data.map { Data([$0]) }) == expected)
        #expect(parse([data, Data("HTTP/1.1 500 more".utf8)]) == expected || sample.endsAtClose)
    }

    /// Waiting for the server to close would hold the check until its deadline.
    @Test(arguments: samples)
    func endsWithTheLastByteWhenTheLengthIsKnown(sample: Sample) {
        #expect((parse(sample.text, closed: false).progress == .complete) == !sample.endsAtClose)
    }

    @Test(arguments: samples)
    func aReplyCutShortIsNeverComplete(sample: Sample) throws {
        let data = Data(sample.text.utf8)
        let headerEnd = try #require(sample.text.range(of: "\r\n\r\n") ?? sample.text.range(of: "\n\n")).upperBound
        let headerBytes = sample.text[..<headerEnd].utf8.count
        for count in 0..<data.count {
            let cut = parse([data.prefix(count)])
            let readable = sample.endsAtClose && count >= headerBytes
            #expect((cut.progress == .complete) == readable, "cut at \(count)")
            #expect(readable || cut.progress == .broken("reply cut short") || cut.progress == .broken("no reply"))
            #expect(sample.body.utf8.starts(with: cut.body.utf8))
        }
    }

    @Test func statusAndBodySurviveACutReply() {
        #expect(parse(reply(Self.ok, "Content-Length: 100", body: "<html>login"))
            == Parsed(status: 200, body: "<html>login", progress: .broken("reply cut short")))
        #expect(parse(reply(Self.ok, Self.chunked, body: "64\r\n<html>login"))
            == Parsed(status: 200, body: "<html>login", progress: .broken("reply cut short")))
        #expect(parse("HTTP/1.1 302 Found\r\nLocation: http://login.exam")
            == Parsed(status: 302, body: "", progress: .broken("reply cut short")))
    }

    @Test(arguments: ["", " ", "-1", "+5", "5x", "0x5", "5, 5", "5 5", "5.0", "\u{0665}", "five"])
    func badLengthsAreRefused(value: String) {
        #expect(parse(reply(Self.ok, "Content-Length: \(value)", body: "hello"))
            == Parsed(status: 200, body: "", progress: .broken("bad Content-Length")))
    }

    @Test func differentLengthsAreRefused() {
        #expect(parse(reply(Self.ok, "Content-Length: 5", "Content-Length: 6", body: "hello!")).progress == .broken("bad Content-Length"))
        // A continued line must not be able to change a length that was already read.
        #expect(parse(reply(Self.ok, "Content-Length: 5", " 0", body: "hello")).progress == .broken("bad header"))
        #expect(parse(reply(Self.ok, Self.chunked, " , gzip", body: "0\r\n\r\n")).progress == .broken("bad header"))
    }

    @Test(arguments: ["gzip", "gzip, chunked", "chunked, chunked", "identity", "chunkedx", ""])
    func otherTransferCodingsAreRefused(value: String) {
        #expect(parse(reply(Self.ok, "Transfer-Encoding: \(value)", body: "0\r\n\r\n")).progress == .broken("unknown Transfer-Encoding"))
    }

    @Test(arguments: ["", "x", "-5", "+5", "0x5", ";a=b", " 5", "4", "7"])
    func badChunkSizesAreRefused(size: String) {
        // "4" and "7" are numbers, but the chunk does not end where they say.
        let got = parse(reply(Self.ok, Self.chunked, body: "\(size)\r\nhello\r\n0\r\n\r\n"))
        #expect(got.status == 200 && got.progress == .broken("bad chunk"))
    }

    @Test(arguments: ["<html><body>Welcome to the hotel</body></html>", "HTTP/1.2 200 OK", "HTTP/2 200", "HTTP/1.1 20", "HTTP/1.1 2000 OK",
                      "HTTP/1.1 2x0 OK", "HTTP/1.1 099 OK", "HTTP/1.1  200 OK", "HTTP/1.1", " HTTP/1.1 200 OK", "http/1.1 200 OK", "", "SSH-2.0-OpenSSH"])
    func otherProtocolsAreNotHTTP(line: String) {
        #expect(parse(reply(line, body: "hello")) == Parsed(status: nil, body: "", progress: .broken("not HTTP")))
    }

    @Test func badHeadersAreRefused() {
        for line in ["no colon here", " continued too early", "Server: a\u{0}b"] {
            #expect(parse(reply(Self.ok, line, body: "hello")) == Parsed(status: 200, body: "", progress: .broken("bad header")))
        }
        #expect(parse("HTTP/1.1 200 O\u{0}K\r\n\r\n") == Parsed(status: nil, body: "", progress: .broken("bad header")))
    }

    @Test func bodiesUpToTheLimitAreRead() {
        var config = HTTPFetchConfig()
        config.maxBodyBytes = 1000
        for (size, progress) in [(1000, HTTPResponseParser.Progress.complete), (1001, .tooLarge)] {
            let body = String(repeating: "x", count: size), kept = String(repeating: "x", count: 1000)
            let half = String(repeating: "x", count: size - 500), hex = String(size - 500, radix: 16)
            #expect(parse(reply(Self.ok, body: body), config: config) == Parsed(status: 200, body: kept, progress: progress))
            #expect(parse(reply(Self.ok, Self.chunked, body: "1f4\r\n\(body.prefix(500))\r\n\(hex)\r\n\(half)\r\n0\r\n\r\n"), config: config)
                == Parsed(status: 200, body: kept, progress: progress))
            // A length over the limit ends the fetch before any of the body.
            #expect(parse(reply(Self.ok, "Content-Length: \(size)", body: size > 1000 ? "" : body), closed: false, config: config)
                == Parsed(status: 200, body: size > 1000 ? "" : body, progress: progress))
        }
    }

    @Test(arguments: ["9223372036854775807", "9223372036854775808", "99999999999999999999999999999999999999"])
    func enormousLengthsAreTooLarge(value: String) {
        #expect(parse(reply(Self.ok, "Content-Length: \(value)"), closed: false).progress == .tooLarge)
        let endless = String(repeating: "x", count: HTTPFetchConfig().maxBodyBytes + 1)
        #expect(parse(reply(Self.ok, Self.chunked, body: String(repeating: "f", count: 40) + "\r\n" + endless), closed: false).progress == .tooLarge)
    }

    /// Whatever a server repeats without end, the parser stops and holds little.
    @Test func endlessFramingStops() {
        let chunks = reply(Self.ok, Self.chunked)
        for (what, start, repeated) in [
            ("reason", "HTTP/1.1 200 ", "x"), ("header line", "\(Self.ok)\r\nX: ", "x"), ("headers", "\(Self.ok)\r\n", "X: y\r\n"),
            ("100 Continue", "", "HTTP/1.1 100 Continue\r\n\r\n"), ("chunk extension", chunks + "5;", "x"),
            ("tiny chunks", chunks, "1;aaaaaaaaaa\r\nx\r\n"), ("trailers", chunks + "0\r\n", "X: y\r\n")
        ] {
            var parser = HTTPResponseParser(), sent = 0
            parser.append(Data(start.utf8))
            let piece = Data(String(repeating: repeated, count: 100).utf8)
            while parser.progress == .incomplete, sent < 1_000_000 { parser.append(piece); sent += piece.count }
            #expect(parser.progress == .broken("headers too long"), "\(what)")
            #expect(sent < 100_000, "\(what)")
        }
    }

    /// Real replies with bytes changed, and plain noise. Nothing may crash or pass a limit, and
    /// the way the bytes were split must never change the result.
    @Test func noiseIsHandledTheSameHoweverItIsSplit() {
        var random = FixedRandom(state: 1), config = HTTPFetchConfig()
        config.maxBodyBytes = 40; config.maxFramingBytes = 200
        let parts = ["HTTP/1.1 200 OK", "HTTP/1.1 100 Continue", "HTTP/1.0 302", "Content-Length: ", "Transfer-Encoding: chunked", "\r\n", "\r\n\r\n", "\n",
                     "0", "5", "1f", "ffffffffffffffffffff", ":", ";", " ", "\u{0}", "\r", "hello", "-"].map { Data($0.utf8) } + Self.samples.map { Data($0.text.utf8) }
        var complete = 0
        for round in 0..<20_000 {
            var data = Data()
            for _ in 0..<Int.random(in: 1...8, using: &random) { data += parts.randomElement(using: &random) ?? Data() }
            for _ in 0..<Int.random(in: 0...3, using: &random) { data[Int.random(in: 0..<data.count, using: &random)] = .random(in: 0...255, using: &random) }
            if round % 4 == 0 { data = Data((0..<Int.random(in: 1...300, using: &random)).map { _ in UInt8.random(in: 0...255, using: &random) }) }
            let whole = parse([data], config: config)
            var pieces: [Data] = [], rest = data[...]
            while !rest.isEmpty { pieces.append(rest.prefix(.random(in: 1...20, using: &random))); rest = rest.dropFirst(pieces[pieces.count - 1].count) }
            #expect(parse(pieces, config: config) == whole, "round \(round)")
            #expect(whole.progress != .incomplete && whole.body.utf8.count <= 3 * config.maxBodyBytes)
            if whole.progress == .complete { complete += 1; #expect(whole.status != nil) }
        }
        #expect(complete > 500, "too few of the inputs were readable to test anything")
    }
}

// MARK: - Fetch

/// What the network would do, played on the queue of the fetch.
private struct Script {
    var onStart: [HTTPConnectionEvent] = [.ready]
    /// nil: the system never answers.
    var direct: Bool? = true
    /// One answer for each `receive`. After the last one there is silence.
    var replies: [HTTPConnectionEvent] = []
    /// The connection broke, and the state handler hears of it before `receive` answers.
    var broken: ConnectionFault?
    /// Answers within the call instead of after it, so that a short deadline always comes last.
    var atOnce = false
}

private enum Call: Equatable { case start, checkRoute, send(String), receive, cancel(graceful: Bool) }

private final class ScriptedConnection: HTTPConnection, @unchecked Sendable {
    private var script: Script
    private let calls: Locked<[Call]>
    private var queue: DispatchQueue?
    private var events: (@Sendable (HTTPConnectionEvent) -> Void)?
    init(_ script: Script, calls: Locked<[Call]>) { self.script = script; self.calls = calls }

    private func answer(_ call: Call, with answers: [HTTPConnectionEvent]) {
        calls.mutate { $0.append(call) }
        guard let events, let queue, !answers.isEmpty else { return }
        if script.atOnce { answers.forEach(events) } else { queue.async { answers.forEach(events) } }
    }
    func start(on queue: DispatchQueue, events: @escaping @Sendable (HTTPConnectionEvent) -> Void) {
        self.queue = queue; self.events = events
        answer(.start, with: script.onStart)
    }
    func checkRoute() { answer(.checkRoute, with: script.direct.map { [.route(direct: $0)] } ?? []) }
    func send(_ data: Data) { answer(.send(String(decoding: data, as: UTF8.self)), with: []) }
    func receive(atMost count: Int) {
        let reply = script.replies.isEmpty ? [] : [script.replies.removeFirst()]
        answer(.receive, with: (script.broken.map { [.fault($0)] } ?? []) + reply)
    }
    /// Like the real one, it still answers a pending `receive`, and may report once more.
    func cancel(graceful: Bool) {
        answer(.cancel(graceful: graceful), with: [.received(nil, end: false, fault: .posix(ECANCELED)), .fault(.posix(ECANCELED)), .ready])
    }
}

/// A fetch that does not depend on the proxy settings and the DNS server of the Mac that runs the tests.
private func testFetch(grace: TimeInterval = 20, connect: @escaping (HTTPRequest, IPVersion?) -> HTTPConnection?) -> HTTPFetch {
    var fetch = HTTPFetch()
    fetch.grace = grace; fetch.proxyIsConfigured = { false }; fetch.nameResolves = { _, _, _ in true }; fetch.connect = connect
    return fetch
}

/// Runs one scripted fetch. Whatever happened, the connection must have been cancelled once, as
/// the last call, and nothing may still hold it.
private func fetch(_ script: Script, family: IPVersion? = .ipv4, timeout: TimeInterval = 20, grace: TimeInterval = 20,
                   canOpenSocket: Bool = true, nameResolves: @escaping (String, IPVersion?, TimeInterval) -> Bool = { _, _, _ in true },
                   sourceLocation: SourceLocation = #_sourceLocation) throws -> (reply: HTTPReply, calls: [Call]) {
    let request = try #require(HTTPRequest("https://example.com/page", headers: ["Accept: */*"]))
    let calls = Locked<[Call]>([]), queue = DispatchQueue(label: "test.http")
    weak var left: ScriptedConnection?
    var fetch = testFetch(grace: grace) { _, _ in
        let connection = ScriptedConnection(script, calls: calls)
        left = connection
        return connection
    }
    fetch.queue = queue; fetch.canOpenSocket = { canOpenSocket }; fetch.nameResolves = nameResolves
    let reply = fetch.run(request, family: family, timeout: timeout)
    queue.sync {}; queue.sync {}
    #expect(left == nil, "the connection is still held", sourceLocation: sourceLocation)
    #expect(calls.value.filter { if case .cancel = $0 { true } else { false } }.count == 1, sourceLocation: sourceLocation)
    if case .cancel? = calls.value.last {} else { Issue.record("cancel must come last: \(calls.value)", sourceLocation: sourceLocation) }
    return (reply, calls.value)
}

private func received(_ text: String?, end: Bool = false, fault: ConnectionFault? = nil) -> HTTPConnectionEvent {
    .received(text.map { Data($0.utf8) }, end: end, fault: fault)
}

@Suite struct HTTPFetchTests {
    static let page = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello"

    @Test func onePageIsOneRequestOnOneConnection() throws {
        let (reply, calls) = try fetch(Script(replies: [received("HTTP/1.1 200 OK\r\nContent-"), received("Length: 5\r\n\r\nhel"), received("lo")]))
        #expect(reply.ending == .complete && reply.status == 200 && reply.text() == "hello")
        #expect(calls == [.start, .checkRoute, .send("GET /page HTTP/1.1\r\nHost: example.com\r\nAccept: */*\r\nConnection: close\r\n\r\n"),
                          .receive, .receive, .receive, .cancel(graceful: true)])
    }

    /// The system would keep waiting for a better network. The check reports what is true now.
    @Test func aConnectionThatCannotBeMadeEndsTheFetchAtOnce() throws {
        let (reply, calls) = try fetch(Script(onStart: [.fault(.posix(ECONNREFUSED))]))
        #expect(reply.ending == .failed("Connection refused"))
        #expect(calls == [.start, .cancel(graceful: false)])
    }

    @Test func nothingIsSentThroughAProxy() throws {
        let (reply, calls) = try fetch(Script(direct: false, replies: [received(Self.page)]))
        #expect(reply.ending == .proxied && reply.status == nil)
        #expect(calls == [.start, .checkRoute, .cancel(graceful: false)])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [[], [.ready]] as [[HTTPConnectionEvent]])
    func silenceEndsAtTheDeadline(onStart: [HTTPConnectionEvent]) throws {
        let started = Date()
        let (reply, _) = try fetch(Script(onStart: onStart, atOnce: true), timeout: 0.05)
        #expect(reply.ending == .failed("timed out") && reply.status == nil)
        #expect(Date().timeIntervalSince(started) < 10)
    }

    /// While a DNS server does not answer, the system reports nothing. A site that does not answer looks the same.
    @Test(arguments: [nil, .ipv4, .ipv6] as [IPVersion?]) func aNameWithoutAnAnswerIsUnresolved(family: IPVersion?) throws {
        let asked = Locked<[String]>([])
        func ending(nameResolves: Bool) throws -> HTTPReply.Ending {
            try fetch(Script(onStart: []), family: family, timeout: 0.05, nameResolves: { host, family, limit in
                asked.mutate { $0.append("\(host) \(family?.rawValue ?? "any") \(limit)") }
                return nameResolves
            }).reply.ending
        }
        #expect(try ending(nameResolves: false) == .unresolved("no DNS answer"))
        #expect(try ending(nameResolves: true) == .failed("timed out"))
        #expect(asked.value == Array(repeating: "example.com \(family?.rawValue ?? "any") 1.0", count: 2))
    }

    /// The question can take a second, so it is asked only where it can change the result.
    @Test func theNameIsAskedForOnlyAfterSilence() throws {
        func ending(_ script: Script, canOpenSocket: Bool = true) throws -> HTTPReply.Ending {
            try fetch(script, timeout: 0.05, canOpenSocket: canOpenSocket, nameResolves: { _, _, _ in Issue.record("must not ask"); return false }).reply.ending
        }
        #expect(try ending(Script(replies: [received(Self.page)], atOnce: true)) == .complete)
        #expect(try ending(Script(onStart: [.fault(.posix(ECONNREFUSED))], atOnce: true)) == .failed("Connection refused"))
        #expect(try ending(Script(onStart: [.fault(.dns(-65554))], atOnce: true)) == .unresolved("unresolved DNS -65554"))
        #expect(try ending(Script(atOnce: true)) == .failed("timed out"))
        #expect(try ending(Script(direct: nil, atOnce: true)) == .unmeasured("no connection report"))
        #expect(try ending(Script(onStart: []), canOpenSocket: false) == .unmeasured("cannot open a socket"))
    }

    /// This decides whether the user is told to look at the DNS server or that the internet is down.
    @Test(arguments: [true, false]) func aSilentDNSServerIsNotADeadConnection(nameResolves: Bool) throws {
        var checks = IPWebsiteChecks()
        for family in IPVersion.allCases {
            let reply = try fetch(Script(onStart: []), family: family, timeout: 0.05, nameResolves: { _, _, _ in nameResolves }).reply
            for site in Latency.InternetSite.allCases { checks.record(Latency.judge(reply, from: site, seconds: 1), site: site, family: family) }
            #expect(checks.status(for: family) == .unreachable)
        }
        #expect(checks.dnsFailed == !nameResolves)
    }

    /// Part of a login page is enough to recognize it.
    @Test func whatArrivedBeforeTheDeadlineIsKept() throws {
        let (reply, _) = try fetch(Script(replies: [received("HTTP/1.1 200 OK\r\nContent-Length: 900\r\n\r\n<html>")], atOnce: true), timeout: 0.05)
        #expect(reply.ending == .failed("timed out") && reply.status == 200 && reply.text() == "<html>")
    }

    @Test func aSystemThatDoesNotReportTheRouteIsNotTheNetworksFault() throws {
        let (reply, calls) = try fetch(Script(direct: nil, atOnce: true), timeout: 0.05)
        #expect(reply.ending == .unmeasured("no connection report"))
        #expect(calls == [.start, .checkRoute, .cancel(graceful: false)])
    }

    /// The calling thread can notice the deadline while the reply is already waiting to be read.
    @Test func aReplyThatIsHereAtTheDeadlineCounts() throws {
        let request = try #require(HTTPRequest("https://example.com/", headers: []))
        let calls = Locked<[Call]>([]), started = DispatchTime.now()
        var fetch = testFetch { _, _ in ScriptedConnection(Script(replies: [received(Self.page)], atOnce: true), calls: calls) }
        fetch.queue = DispatchQueue(label: "test.http")
        // Holds the queue past the deadline, as a busy Mac would, and then lets the reply through.
        fetch.queue.async { while DispatchTime.now() < started + 0.3 { Thread.sleep(forTimeInterval: 0.01) } }
        #expect(fetch.run(request, family: nil, timeout: 0.05).ending == .complete)
    }

    /// Another part of the system answers when the proxy settings are read, and it may hang.
    @Test func aStalledMacIsUnmeasuredAndLeavesNothingBehind() throws {
        let request = try #require(HTTPRequest("https://example.com/", headers: []))
        let calls = Locked<[Call]>([]), gate = DispatchSemaphore(value: 0)
        weak var left: ScriptedConnection?
        var fetch = testFetch(grace: 0.05) { _, _ in
            let connection = ScriptedConnection(Script(replies: [received(Self.page)]), calls: calls)
            left = connection
            return connection
        }
        fetch.queue = DispatchQueue(label: "test.http")
        fetch.proxyIsConfigured = { gate.wait(); return false }
        let started = Date()
        #expect(fetch.run(request, family: nil, timeout: 0.05).ending == .unmeasured("this Mac stalled"))
        #expect(Date().timeIntervalSince(started) < 10, "the calling thread must not wait for the queue")
        #expect(calls.value.isEmpty)
        gate.signal()
        for _ in 0..<3 { fetch.queue.sync {} }
        #expect(calls.value == [.start, .cancel(graceful: false)])
        #expect(left == nil)
    }

    @Test func theEndOfTheConnectionCanEndTheBody() throws {
        let start = "HTTP/1.0 200 OK\r\n\r\nhel"
        for last in [[received("lo", end: true)], [received("lo"), received(nil, end: true)], [received("lo", fault: .posix(ENODATA))],
                     // Nothing at all would otherwise be asked for again without a pause.
                     [received("lo"), received(nil)], [received("lo"), received("")]] {
            let (reply, _) = try fetch(Script(replies: [received(start)] + last))
            #expect(reply.ending == .complete && reply.text() == "hello")
        }
    }

    @Test func aBrokenConnectionIsNotTheEndOfTheBody() throws {
        let start = received("HTTP/1.0 200 OK\r\n\r\nhel")
        for last in [received("lo", fault: .posix(ECONNRESET)), received("lo", end: true, fault: .posix(ECONNRESET))] {
            let (reply, calls) = try fetch(Script(replies: [start, last]))
            #expect(reply.ending == .failed("Connection reset by peer") && reply.status == 200 && reply.text() == "hello")
            #expect(calls.last == .cancel(graceful: false))
        }
        // An error after the last byte that was needed changes nothing.
        #expect(try fetch(Script(replies: [received(Self.page, fault: .posix(ECONNRESET))])).reply.ending == .complete)
        #expect(try fetch(Script(replies: [received(nil, end: true)])).reply.ending == .failed("no reply"))
        #expect(try fetch(Script(replies: [received("HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nhello", end: true)])).reply.ending == .failed("reply cut short"))
    }

    /// A login page with a reset right behind it is still a login page.
    @Test func aPageThatCameBeforeAResetIsKept() throws {
        let page = "HTTP/1.1 200 OK\r\nContent-Length: 900\r\n\r\n<html>Welcome", reset = ConnectionFault.posix(ECONNRESET)
        for replies in [[received(page, fault: reset)], [received(page), received(nil, fault: reset)]] {
            let (reply, _) = try fetch(Script(replies: replies, broken: reset))
            #expect(reply.ending == .failed("Connection reset by peer") && reply.status == 200 && reply.text() == "<html>Welcome")
            #expect(Latency.judgePortal(reply) == .portal)
        }
        #expect(try fetch(Script(replies: [received(Self.page)], broken: reset)).reply.ending == .complete)
        let nothing = try fetch(Script(replies: [received(nil, fault: reset)], broken: reset)).reply
        #expect(nothing.ending == .failed("Connection reset by peer") && nothing.status == nil)
    }

    @Test func aBadOrHugeReplyEndsTheFetch() throws {
        var (reply, calls) = try fetch(Script(replies: [received("HTTP/1.1 200 OK\r\nContent-Length: 70000\r\n\r\n")]))
        #expect(reply.ending == .tooLarge && reply.status == 200)
        #expect(calls.last == .cancel(graceful: false))
        (reply, calls) = try fetch(Script(replies: [received("<html>Welcome</html>\n")]))
        #expect(reply.ending == .failed("not HTTP") && reply.status == nil)
    }

    @Test func aFailureCountsOnlyWhenThisMacCanStillOpenASocket() throws {
        let faults: [ConnectionFault] = [.posix(ECONNREFUSED), .dns(-65554), .tls(-9807)]
        for fault in faults {
            #expect(try fetch(Script(onStart: [.fault(fault)]), canOpenSocket: false).reply.ending == .unmeasured("cannot open a socket"))
        }
        #expect(try fetch(Script(onStart: []), timeout: 0.05, canOpenSocket: false).reply.ending == .unmeasured("cannot open a socket"))
        #expect(try fetch(Script(replies: [received(Self.page)]), canOpenSocket: false).reply.ending == .complete)
        #expect(HTTPFetch.canOpenSocket())
    }

    @Test func withoutAForcedFamilyThereIsNoFetch() throws {
        let request = try #require(HTTPRequest("https://example.com/", headers: []))
        #expect(testFetch { _, _ in nil }.run(request, family: .ipv4, timeout: 20).ending == .unmeasured("cannot force IP version"))
    }

    /// The system could send the connection to the proxy, and the proxy could be the only thing that is down.
    @Test func withAProxyInTheSettingsNothingIsConnected() throws {
        let request = try #require(HTTPRequest("https://example.com/", headers: []))
        var fetch = testFetch { _, _ in Issue.record("must not connect"); return nil }
        fetch.proxyIsConfigured = { true }
        #expect(fetch.run(request, family: .ipv4, timeout: 20).ending == .proxied)
    }

    @Test func onlyAProxyThatIsSwitchedOnCounts() {
        let kinds = ["HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable"]
        var settings: [String: Any] = ["ExceptionsList": ["*.local"], "FTPPassive": 1, "HTTPProxy": "proxy.example.com", "HTTPPort": 8080]
        #expect(!HTTPFetch.namesProxy([:]) && !HTTPFetch.namesProxy(settings))
        for kind in kinds { settings[kind] = 0 }
        #expect(!HTTPFetch.namesProxy(settings))
        for kind in kinds { #expect(HTTPFetch.namesProxy(settings.merging([kind: 1]) { $1 }), "\(kind)") }
    }

    @Test(.timeLimit(.minutes(1))) func manyFetchesShareOneQueue() async throws {
        let request = try #require(HTTPRequest("https://example.com/", headers: []))
        let calls = Locked<[Call]>([])
        let endings = await withTaskGroup(of: HTTPReply.Ending.self) { group in
            for index in 0..<60 {
                group.addTask {
                    await withCheckedContinuation { done in
                        Thread.detachNewThread {
                            let fetch = testFetch { _, _ in
                                ScriptedConnection(index % 2 == 0 ? Script(replies: [received(Self.page)]) : Script(onStart: []), calls: calls)
                            }
                            done.resume(returning: fetch.run(request, family: nil, timeout: index % 2 == 0 ? 20 : 0.1).ending)
                        }
                    }
                }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        #expect(endings.filter { $0 == .complete }.count == 30)
        #expect(endings.filter { $0 == .failed("timed out") }.count == 30)
        #expect(calls.value.filter { if case .cancel = $0 { true } else { false } }.count == 60)
    }
}

// MARK: - What an error means

@Suite struct ConnectionFaultTests {
    @Test func networkFaultsAreFailures() {
        for code in [ECONNREFUSED, ETIMEDOUT, ECONNRESET, EHOSTUNREACH, EHOSTDOWN, EADDRNOTAVAIL, ECONNABORTED] {
            for family in [nil, IPVersion.ipv4, .ipv6] {
                #expect(ConnectionFault.posix(code).ending(connecting: family) == .failed(String(cString: strerror(code))))
            }
        }
        #expect(ConnectionFault.tls(-9807).ending(connecting: .ipv4) == .failed("TLS -9807"))
        #expect(ConnectionFault.unknown.ending(connecting: .ipv4) == .failed("unknown network error"))
    }

    @Test func localFaultsAreUnmeasured() {
        for code in [EMFILE, ENFILE, ENOMEM, ENOBUFS, ENOSPC, EPERM, EACCES] {
            #expect(ConnectionFault.posix(code).ending(connecting: .ipv6) == .unmeasured(String(cString: strerror(code))))
        }
        #expect(ConnectionFault.dns(-65539).ending(connecting: nil) == .unmeasured("DNS out of memory"))
    }

    @Test func namesThatDoNotResolveAreUnresolved() {
        // No such name, no such record, refused, timed out.
        for code: Int32 in [-65538, -65554, -65553, -65568] {
            #expect(ConnectionFault.dns(code).ending(connecting: .ipv6) == .unresolved("unresolved DNS \(code)"))
        }
    }

    /// `ipv6FailedPastLookup` stops the DNS diagnosis, so only a failure after the lookup may set it.
    @Test func aMissingIPv6RouteSaysNothingAboutNames() throws {
        func pastLookup(_ fault: ConnectionFault) throws -> Bool {
            let reply = try fetch(Script(onStart: [.fault(fault)]), family: .ipv6).reply
            var checks = IPWebsiteChecks()
            checks.record(Latency.judge(reply, from: .google, seconds: 1), site: .google, family: .ipv6)
            #expect(checks.ipv6 == ["www.google.com": false])
            return checks.ipv6FailedPastLookup
        }
        #expect(try !pastLookup(.posix(ENETDOWN)))
        #expect(try !pastLookup(.posix(ENETUNREACH)))
        #expect(try !pastLookup(.dns(-65554)))
        #expect(try pastLookup(.posix(ECONNREFUSED)))
        #expect(try pastLookup(.posix(EHOSTUNREACH)))
        // On IPv4 the same errors keep their own name, and so do errors after connecting.
        #expect(ConnectionFault.posix(ENETDOWN).ending(connecting: .ipv4) == .failed("Network is down"))
        let lost = try fetch(Script(replies: [received(nil, fault: .posix(ENETDOWN))]), family: .ipv6).reply
        #expect(lost.ending == .failed("Network is down"))
    }
}

// MARK: - The real connection

#if canImport(Network)
/// Handles each connection to a port on this Mac with a closure. The system picks the port.
private final class LoopbackServer {
    let port: UInt16
    private let stopped = Locked(false)

    static func openPort(_ family: IPVersion = .ipv4) throws -> (listener: Int32, port: UInt16) {
        let listener = socket(family == .ipv4 ? AF_INET : AF_INET6, SOCK_STREAM, 0)
        var hints = addrinfo(), found: UnsafeMutablePointer<addrinfo>?
        hints.ai_flags = AI_NUMERICHOST
        try #require(getaddrinfo(family == .ipv4 ? "127.0.0.1" : "::1", nil, &hints, &found) == 0)
        let address = try #require(found)
        defer { freeaddrinfo(found) }
        try #require(bind(listener, address.pointee.ai_addr, address.pointee.ai_addrlen) == 0 && listen(listener, 8) == 0)
        var name = [CChar](repeating: 0, count: 16), bound = sockaddr_storage(), size = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let named = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(listener, $0, &size) == 0 && getnameinfo($0, size, nil, 0, &name, 16, NI_NUMERICSERV) == 0
            }
        }
        return (listener, try #require(named ? UInt16(String(cString: name)) : nil))
    }

    init(_ family: IPVersion = .ipv4, handle: @escaping @Sendable (Int32) -> Void) throws {
        let (listener, port) = try Self.openPort(family)
        self.port = port
        Thread.detachNewThread { [stopped] in
            while !stopped.value {
                var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
                guard poll(&waiting, 1, 50) > 0 else { continue }
                let client = accept(listener, nil, nil)
                guard client >= 0 else { continue }
                var on: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                handle(client)
                close(client)
            }
            close(listener)
        }
    }
    /// Call it at the end of the test, which also keeps the server until then.
    func stop() { stopped.set(true) }

    /// The request, up to and including the blank line that ends it.
    static func readRequest(_ client: Int32) -> String {
        var bytes: [UInt8] = [], next: UInt8 = 0
        while !bytes.suffix(4).elementsEqual([13, 10, 13, 10]), read(client, &next, 1) == 1 { bytes.append(next) }
        return String(decoding: bytes, as: UTF8.self)
    }
    @discardableResult static func write(_ text: String, to client: Int32) -> Bool {
        let bytes = Array(text.utf8)
        return send(client, bytes, bytes.count, 0) == bytes.count
    }
    /// Returns once the other side has closed the connection.
    static func waitForClose(_ client: Int32) {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while read(client, &buffer, buffer.count) > 0 {}
    }
}

/// These need Network.framework but no network. They are the proof that it behaves as assumed.
@Suite(.timeLimit(.minutes(1))) struct SystemConnectionTests {
    private func get(_ port: UInt16, family: IPVersion? = .ipv4, scheme: String = "http", timeout: TimeInterval = 20) throws -> HTTPReply {
        let request = try #require(HTTPRequest("\(scheme)://localhost:\(port)/page?x=1", headers: ["Accept: */*"]))
        weak var left: HTTPConnection?
        let reply = testFetch { request, family in
            let connection = HTTPFetch.systemConnection(to: request, family: family)
            left = connection
            return connection
        }.run(request, family: family, timeout: timeout)
        let giveUp = Date().addingTimeInterval(10)
        while left != nil, Date() < giveUp { Thread.sleep(forTimeInterval: 0.01) }
        #expect(left == nil, "the connection is still held")
        return reply
    }

    @Test func aPageArrivesInAnyFamily() throws {
        let asked = Locked<[String]>([])
        for family in IPVersion.allCases {
            let server = try LoopbackServer(family) { client in
                let request = LoopbackServer.readRequest(client)
                asked.mutate { $0.append(request) }
                LoopbackServer.write("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n", to: client)
                LoopbackServer.write("1\r\n!\r\n0\r\n\r\n", to: client)
                LoopbackServer.waitForClose(client)
            }
            defer { server.stop() }
            for choice in [family, nil] {
                let reply = try get(server.port, family: choice)
                #expect(reply.ending == .complete && reply.status == 200 && reply.text() == "hello!", "\(family) \(reply)")
                #expect(asked.value.last == "GET /page?x=1 HTTP/1.1\r\nHost: localhost:\(server.port)\r\nAccept: */*\r\nConnection: close\r\n\r\n")
            }
            // Only the other family answers, so this must fail, and long before the deadline.
            let started = Date(), other: IPVersion = family == .ipv4 ? .ipv6 : .ipv4
            #expect(try get(server.port, family: other).ending == .failed("Connection refused"))
            #expect(Date().timeIntervalSince(started) < 10)
        }
        #expect(asked.value.count == 4)
    }

    @Test func silenceEndsAtTheDeadlineAndTheConnectionIsClosed() throws {
        let closed = DispatchSemaphore(value: 0)
        let server = try LoopbackServer { client in
            _ = LoopbackServer.readRequest(client)
            LoopbackServer.write("HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n<html>", to: client)
            LoopbackServer.waitForClose(client)
            closed.signal()
        }
        defer { server.stop() }
        let started = Date()
        let reply = try get(server.port, timeout: 4)
        #expect(reply.ending == .failed("timed out") && reply.status == 200 && reply.text() == "<html>")
        #expect(Date().timeIntervalSince(started) > 3.9)
        #expect(closed.wait(timeout: .now() + 20) == .success)
    }

    @Test func theEndOfTheConnectionIsSeen() throws {
        let replies = ["HTTP/1.0 200 OK\r\n\r\nhello", "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nhello", ""]
        let left = Locked(replies)
        let server = try LoopbackServer { client in
            _ = LoopbackServer.readRequest(client)
            var next = ""
            left.mutate { next = $0.removeFirst() }
            LoopbackServer.write(next, to: client)
        }
        defer { server.stop() }
        let whole = try get(server.port), cut = try get(server.port), none = try get(server.port)
        #expect(whole.ending == .complete && whole.text() == "hello")
        #expect(cut.ending == .failed("reply cut short") && cut.status == 200 && cut.text() == "hello")
        #expect(none.ending == .failed("no reply") && none.status == nil)
    }

    /// While the fetch reads, it hears of a reset only through `receive`. That must not take until the deadline.
    @Test func aResetWhileReadingIsSeenAtOnce() throws {
        let page = "HTTP/1.1 200 OK\r\nContent-Length: 900\r\n\r\n<html>Welcome", left = Locked(["", page])
        let server = try LoopbackServer { client in
            _ = LoopbackServer.readRequest(client)
            var next = ""
            left.mutate { next = $0.removeFirst() }
            LoopbackServer.write(next, to: client)
            // Closing a connection that must not linger resets it.
            var reset = linger(l_onoff: 1, l_linger: 0)
            setsockopt(client, SOL_SOCKET, SO_LINGER, &reset, socklen_t(MemoryLayout<linger>.size))
        }
        defer { server.stop() }
        let started = Date(), nothing = try get(server.port), withPage = try get(server.port)
        for reply in [nothing, withPage] {
            guard case .failed(let why) = reply.ending, why != "timed out" else { Issue.record("\(reply)"); continue }
        }
        #expect(Date().timeIntervalSince(started) < 10)
        #expect(nothing.status == nil)
        // The system may drop a page that it has not handed over yet. Then the check just knows nothing.
        withKnownIssue("The system dropped the page", isIntermittent: true) {
            #expect(Latency.judgePortal(withPage) == .portal)
        }
    }

    @Test func anEndlessPageIsStopped() throws {
        let stopped = DispatchSemaphore(value: 0)
        let server = try LoopbackServer { client in
            _ = LoopbackServer.readRequest(client)
            LoopbackServer.write("HTTP/1.1 200 OK\r\n\r\n", to: client)
            while LoopbackServer.write(String(repeating: "x", count: 10_000), to: client) {}
            stopped.signal()
        }
        defer { server.stop() }
        let reply = try get(server.port)
        #expect(reply.ending == .tooLarge && reply.status == 200 && reply.body.count == HTTPFetchConfig().maxBodyBytes)
        #expect(stopped.wait(timeout: .now() + 20) == .success)
    }

    /// Some networks answer for every name, and then there is nothing to test.
    private static func isUnknown(_ name: String) -> Bool {
        var found: UnsafeMutablePointer<addrinfo>?
        defer { if found != nil { freeaddrinfo(found) } }
        return getaddrinfo(name, nil, nil, &found) == EAI_NONAME
    }

    @Test(.enabled(if: SystemConnectionTests.isUnknown("beacon-test.invalid")))
    func aNameThatDoesNotExistIsUnresolved() throws {
        let request = try #require(HTTPRequest("http://beacon-test.invalid/", headers: []))
        let ending = testFetch(connect: HTTPFetch.systemConnection).run(request, family: .ipv4, timeout: 20).ending
        if case .unresolved = ending { return }
        // Without any network the system does not get as far as asking for the name.
        #expect(ending == .failed("Network is down"))
    }

    /// Every Mac knows an address in both families for itself, also without a network.
    @Test func theSystemSaysWhichNamesResolve() {
        for family in [nil, IPVersion.ipv4, .ipv6] {
            #expect(HTTPFetch.nameResolves("localhost", family: family, limit: 20), "\(family.map(\.rawValue) ?? "any")")
        }
    }

    @Test(.enabled(if: SystemConnectionTests.isUnknown("beacon-test.invalid"))) func theWaitForANameHasALimit() {
        let started = Date()
        #expect(!HTTPFetch.nameResolves("beacon-test.invalid", family: nil, limit: 0.3))
        #expect(Date().timeIntervalSince(started) < 10)
    }

    /// A login page that answers for a site over TLS has a certificate that nobody trusts. The
    /// key is made here, so that none is stored in the repository.
    @Test func aCertificateThatNobodyTrustsIsRefused() throws {
        let openssl = "/usr/bin/openssl", folder = FileManager.default.temporaryDirectory.appendingPathComponent("beacon-tls-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let key = folder.appendingPathComponent("test-key").path, certificate = folder.appendingPathComponent("test-cert").path
        let made = runProcess(openssl, ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=localhost", "-keyout", key, "-out", certificate], timeout: 30)
        try #require(made.succeeded, "\(made.summary) \(made.stderr)")
        let (listener, port) = try LoopbackServer.openPort()
        close(listener)
        let server = Process()
        server.executableURL = URL(fileURLWithPath: openssl)
        server.arguments = ["s_server", "-accept", String(port), "-key", key, "-cert", certificate, "-www"]
        server.standardInput = FileHandle.nullDevice; server.standardOutput = FileHandle.nullDevice; server.standardError = FileHandle.nullDevice
        try server.run()
        defer { terminateProcess(server, grace: 1) }
        // curl without its certificate check proves that a page is really there.
        var control = ProcResult(outcome: .timedOut, stdout: "")
        for _ in 0..<50 where !control.succeeded {
            control = runProcess("/usr/bin/curl", ["-q", "-4", "-k", "-sS", "--noproxy", "*", "--max-time", "5", "https://localhost:\(port)/"])
            if !control.succeeded { Thread.sleep(forTimeInterval: 0.1) }
        }
        try #require(control.succeeded, "\(control.summary) \(control.stderr)")
        let reply = try get(port, scheme: "https")
        guard case .failed(let why) = reply.ending else { Issue.record("not refused: \(reply.ending)"); return }
        #expect(why.hasPrefix("TLS "), "\(why)")
        #expect(reply.status == nil && reply.body.isEmpty)
    }

    /// Wrong settings would send every check to curl, or some to a proxy, and nothing would show it.
    @Test func proxySettingsAreThoseThatTheSystemReports() {
        let settings = HTTPFetch.proxySettings(), report = runProcess("/usr/sbin/scutil", ["--proxy"])
        #expect(report.succeeded, "\(report.summary) \(report.stderr)")
        // Such as "  HTTPEnable : 1". What belongs to one interface only is further to the right.
        for line in report.stdout.components(separatedBy: "\n") where line.hasPrefix("  ") && !line.hasPrefix("   ") {
            let entry = line.components(separatedBy: " : ")
            guard entry.count == 2, let number = Int(entry[1]) else { continue }
            #expect(settings[entry[0].trimmingCharacters(in: .whitespaces)] as? Int == number, "\(line)")
        }
    }
}
#endif
