// One HTTP/1.1 GET over one new connection, for the website checks and the login page check.
//
// This replaces a curl process per check. Starting processes was one of the two largest costs of
// the app in the background. URLSession is not used: it cannot force IPv4 or IPv6, and it may
// reuse a connection, which can keep working when new ones cannot be made.
//
// This file needs only Foundation, so all of it can be tested without a network: the text of the
// request, the reply parser, what a connection error says about the network, and the order and
// deadline of one fetch. httpfetch.swift supplies the connection from Network.framework.
//
// Any network can answer these requests, so nothing in a reply is trusted. Every size has a
// limit, and the bytes may arrive in pieces of any length.

import Foundation

struct HTTPFetchConfig {
    /// Largest reply body that is read. The pages checked are a few kilobytes at most.
    var maxBodyBytes = 65_536
    /// Limit for everything else in a reply together: status line, headers, chunk sizes, trailers.
    var maxFramingBytes = 65_536
    /// Most bytes taken from a connection at one time.
    var readBytes = 16_384
    /// How long the system may take to name an address of a site that could not be reached in time.
    var nameLimit: TimeInterval = 1
    /// Sent to the websites. It names the app but no version, system or person.
    var userAgent = "Mozilla/5.0 (compatible; Beacon)"
}

extension Configuration {
    /// Limits for website and login page checks, and what those requests say.
    static let httpFetch = HTTPFetchConfig()
}

// MARK: - Request

/// A GET request for one `http` or `https` address.
struct HTTPRequest {
    let url: String
    /// Lines such as `Accept: */*`, sent in this order after `Host`.
    let headers: [String]
    let secure: Bool
    let host: String
    let port: UInt16
    private let target: String

    /// nil for anything that is not a plain `http` or `https` address.
    init?(_ url: String, headers: [String]) {
        guard let parts = URLComponents(string: url), let rawHost = parts.host, !rawHost.isEmpty,
              let secure = ["https": true, "http": false][parts.scheme ?? ""],
              let port = UInt16(exactly: parts.port ?? Int(Self.standardPort(secure: secure))) else { return nil }
        let host = rawHost.hasPrefix("[") && rawHost.hasSuffix("]")
            ? String(rawHost.dropFirst().dropLast()) : rawHost
        guard !host.isEmpty else { return nil }
        self.url = url; self.headers = headers; self.secure = secure; self.host = host; self.port = port
        let path = parts.percentEncodedPath.isEmpty ? "/" : parts.percentEncodedPath
        target = path + (parts.percentEncodedQuery.map { "?" + $0 } ?? "")
    }

    /// The connection is never used again, and the server is told so.
    var text: String {
        let formattedHost = host.contains(":") && !(host.hasPrefix("[") && host.hasSuffix("]")) ? "[\(host)]" : host
        var lines = ["\(HTTPMethod.get) \(target) HTTP/1.1"]
        lines.append("Host: " + (port == Self.standardPort(secure: secure) ? formattedHost : "\(formattedHost):\(port)"))
        lines += headers
        lines += ["Connection: close", "", ""]
        return lines.joined(separator: "\r\n")
    }

    private static func standardPort(secure: Bool) -> UInt16 { secure ? 443 : 80 }
}

// MARK: - Reply parser

/// Reads one reply to a GET as its bytes arrive. It is as strict as curl was: a reply without a
/// status line, with a bad length or with a coding nobody asked for is broken, while a missing
/// reason phrase or a bare newline at the end of a line is accepted.
struct HTTPResponseParser {
    enum Progress: Equatable {
        case incomplete
        case complete
        /// More body than the limit.
        case tooLarge
        /// Not a whole HTTP reply. The reason never quotes the reply.
        case broken(String)
    }

    private enum Line { case status, header, chunkSize, chunkEnd, trailer }
    private enum Part {
        case line(Line)
        case body(left: Int)
        case chunk(left: Int)
        /// No length was given, so the end of the connection ends the body.
        case bodyUntilClose
    }

    /// Known once the status line has arrived, and kept if the rest of the reply is broken.
    private(set) var status: Int?
    private(set) var body = Data()
    private(set) var progress = Progress.incomplete

    private let maxBodyBytes: Int
    private var framingBytesLeft: Int
    private var part = Part.line(.status)
    private var line: [UInt8] = []
    private var contentLength: Int?
    private var chunked = false
    private var mayContinueLine = false

    init(config: HTTPFetchConfig = Configuration.httpFetch) {
        maxBodyBytes = config.maxBodyBytes
        framingBytesLeft = config.maxFramingBytes
    }

    /// Bytes after the end of the reply are ignored.
    mutating func append(_ data: Data) {
        var rest = data[...]
        while progress == .incomplete, !rest.isEmpty {
            let piece: Data
            switch part {
            case .line(let kind):
                let newline = rest.firstIndex(of: 0x0a)
                piece = newline.map { rest[...$0] } ?? rest
                framingBytesLeft -= piece.count
                if framingBytesLeft < 0 {
                    progress = .broken("headers too long")
                } else {
                    line += piece
                    if newline != nil { endLine(kind) }
                }
            case .body(let left):
                piece = rest.prefix(left)
                addToBody(piece)
                part = .body(left: left - piece.count)
                if piece.count == left, progress == .incomplete { progress = .complete }
            case .chunk(let left):
                piece = rest.prefix(left)
                addToBody(piece)
                part = piece.count == left ? .line(.chunkEnd) : .chunk(left: left - piece.count)
            case .bodyUntilClose:
                piece = rest
                addToBody(piece)
            }
            rest = rest.dropFirst(piece.count)
        }
    }

    /// The other side closed the connection.
    mutating func end() {
        guard progress == .incomplete else { return }
        if case .bodyUntilClose = part {
            progress = .complete
        } else {
            progress = .broken(status == nil && line.isEmpty ? "no reply" : "reply cut short")
        }
    }

    private mutating func addToBody(_ piece: Data) {
        let room = maxBodyBytes - body.count
        body.append(piece.prefix(room))
        if piece.count > room { progress = .tooLarge }
    }

    private mutating func endLine(_ kind: Line) {
        var text = line.dropLast()
        if text.last == 0x0d { text.removeLast() }
        line = []
        if text.contains(0) { progress = .broken("bad header"); return }
        switch kind {
        case .status: readStatus(text)
        case .header: if text.isEmpty { endHeaders() } else { readHeader(text) }
        case .chunkSize: readChunkSize(text)
        case .chunkEnd: if text.isEmpty { part = .line(.chunkSize) } else { progress = .broken("bad chunk") }
        case .trailer: if text.isEmpty { progress = .complete }
        }
    }

    /// The version, one space and three digits. What follows is for people.
    private mutating func readStatus(_ text: ArraySlice<UInt8>) {
        let fields = text.split(separator: 0x20, maxSplits: 2, omittingEmptySubsequences: false)
        guard fields.count >= 2, ["HTTP/1.1", "HTTP/1.0"].contains(String(decoding: fields[0], as: UTF8.self)),
              fields[1].count == 3, let code = Self.number(fields[1], radix: 10), code >= 100 else {
            progress = .broken("not HTTP"); return
        }
        status = code
        part = .line(.header)
        mayContinueLine = false
    }

    private mutating func readHeader(_ text: ArraySlice<UInt8>) {
        // Old servers may continue a header on a new line that starts with a space. That must not
        // change the two headers that say where the body ends.
        if Self.isBlank(text[text.startIndex]) {
            if !mayContinueLine { progress = .broken("bad header") }
            return
        }
        guard let colon = text.firstIndex(of: 0x3a) else { progress = .broken("bad header"); return }
        var value = text[(colon + 1)...].drop(while: Self.isBlank)
        while let last = value.last, Self.isBlank(last) { value.removeLast() }
        mayContinueLine = false
        switch String(decoding: text[..<colon], as: UTF8.self).lowercased() {
        case "content-length":
            // Repeating the same length is harmless. Two different ones cannot both be true.
            guard let length = Self.number(value, radix: 10), contentLength ?? length == length else {
                progress = .broken("bad Content-Length"); return
            }
            contentLength = length
        case "transfer-encoding":
            guard String(decoding: value, as: UTF8.self).lowercased() == "chunked" else {
                progress = .broken("unknown Transfer-Encoding"); return
            }
            chunked = true
        default:
            mayContinueLine = true
        }
    }

    private mutating func endHeaders() {
        switch status {
        case .some(let code) where (100..<200).contains(code) && code != 101:
            // "100 Continue" and similar notes come before the real reply.
            status = nil; contentLength = nil; chunked = false
            part = .line(.status)
        case 101, 204, 304:
            progress = .complete
        default:
            if chunked {
                part = .line(.chunkSize)
            } else if let contentLength {
                part = .body(left: contentLength)
                if contentLength == 0 { progress = .complete }
                if contentLength > maxBodyBytes { progress = .tooLarge }
            } else {
                part = .bodyUntilClose
            }
        }
    }

    private mutating func readChunkSize(_ text: ArraySlice<UInt8>) {
        guard let size = Self.number(text.prefix { $0 != 0x3b && !Self.isBlank($0) }, radix: 16) else {
            progress = .broken("bad chunk"); return
        }
        part = size == 0 ? .line(.trailer) : .chunk(left: size)
    }

    private static func isBlank(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 }

    /// Digits only, because `Int(_:radix:)` also takes a sign. A number too large for `Int` is
    /// `Int.max`, which is over every limit here.
    private static func number(_ digits: ArraySlice<UInt8>, radix: Int) -> Int? {
        guard !digits.isEmpty else { return nil }
        var value = 0
        for byte in digits {
            guard let digit = Character(UnicodeScalar(byte)).hexDigitValue, digit < radix else { return nil }
            let (product, tooLarge) = value.multipliedReportingOverflow(by: radix)
            let (sum, stillTooLarge) = product.addingReportingOverflow(digit)
            value = tooLarge || stillTooLarge ? .max : sum
        }
        return value
    }
}

// MARK: - Outcome

/// What came back, and how the fetch ended.
struct HTTPReply {
    enum Ending: Equatable {
        case complete
        /// More body than `maxBodyBytes`.
        case tooLarge
        /// The network, the site, or something that answered in its place.
        case failed(String)
        /// The site's name did not resolve.
        case unresolved(String)
        /// This Mac could not run the fetch, which says nothing about the network.
        case unmeasured(String)
        /// The Mac has a proxy set, the system went through one, or it did not say that it went
        /// without one. Nothing was sent.
        case proxied
    }
    var ending: Ending
    /// Status and body are kept when a reply was cut short. The login page check uses those too.
    var status: Int?
    var body = Data()

    /// The first `limit` bytes. Whatever is not UTF-8 is replaced. A page in another encoding, or
    /// one that the limit cuts inside a character, must not read as empty.
    func text(limit: Int = .max) -> String { String(decoding: body.prefix(limit), as: UTF8.self) }
}

/// Why a connection could not be made, or broke. The codes are those of `NWError`.
enum ConnectionFault: Equatable {
    case posix(Int32)
    case dns(Int32)
    case tls(Int32)
    case unknown

    /// No descriptors, no memory or not allowed: this Mac's trouble, which no network can cause.
    private static let localErrors = [EMFILE, ENFILE, ENOMEM, ENOBUFS, ENOSPC, EPERM, EACCES]
    /// kDNSServiceErr_NoMemory. The DNS header is not part of Foundation.
    private static let dnsNoMemory: Int32 = -65539

    /// Pass `connecting` with the forced family while there is no connection yet. Without a route
    /// for that family, Network.framework says that the network is down.
    func ending(connecting family: IPVersion?) -> HTTPReply.Ending {
        switch self {
        case .posix(let code) where Self.localErrors.contains(code): return .unmeasured(Self.text(code))
        case .posix(let code) where family == .ipv6 && [ENETDOWN, ENETUNREACH].contains(code):
            return .failed(Latency.noIPv6RouteReason)
        case .posix(let code): return .failed(Self.text(code))
        case .dns(Self.dnsNoMemory): return .unmeasured("DNS out of memory")
        case .dns(let code): return .unresolved("unresolved DNS \(code)")
        case .tls(let code): return .failed("TLS \(code)")
        case .unknown: return .failed("unknown network error")
        }
    }

    private static func text(_ code: Int32) -> String { String(cString: strerror(code)) }
}

// MARK: - Fetch

/// What a connection reports. Every event arrives on the queue passed to `start`.
enum HTTPConnectionEvent {
    /// Connected. With `https`, the certificate has been checked too.
    case ready
    /// The connection cannot be made now, or it broke.
    case fault(ConnectionFault)
    /// Answer to `checkRoute`: whether the connection certainly goes without a proxy.
    case route(direct: Bool)
    /// Answer to one `receive`. Data can come together with the end or with an error.
    case received(Data?, end: Bool, fault: ConnectionFault?)
}

/// The few things a fetch needs from a connection. Network.framework supplies the real one and
/// the tests a scripted one. The fetch makes every call on the queue passed to `start`.
protocol HTTPConnection: AnyObject {
    func start(on queue: DispatchQueue, events: @escaping @Sendable (HTTPConnectionEvent) -> Void)
    func checkRoute()
    func send(_ data: Data)
    func receive(atMost count: Int)
    /// Called once, last. `graceful` lets the closing handshake finish.
    func cancel(graceful: Bool)
}

/// Fetches one page and waits for it. The calling thread is held for at most the timeout. It can
/// be `nameLimit` longer when there was no connection by then, and `grace` longer when this Mac is
/// too busy to keep time.
struct HTTPFetch {
    /// The handlers are short, so all fetches can share one queue.
    private static let sharedQueue = DispatchQueue(label: "beacon.http", qos: .utility, autoreleaseFrequency: .workItem)

    var config = Configuration.httpFetch
    /// How long after the deadline the queue may take to answer.
    var grace = Configuration.reliability.probeCompletionAllowance
    var queue = HTTPFetch.sharedQueue
    /// Asked on the queue before connecting, so that the deadline covers it too.
    var proxyIsConfigured: () -> Bool = { HTTPFetch.namesProxy(HTTPFetch.proxySettings()) }
    /// nil when the IP version cannot be forced. A check of the wrong family would be worse than none.
    var connect: (HTTPRequest, IPVersion?) -> HTTPConnection? = HTTPFetch.systemConnection
    /// Asked after a failure, before the network gets the blame.
    var canOpenSocket: () -> Bool = HTTPFetch.canOpenSocket
    /// Whether the system finds an address for the host within so many seconds. A connection says
    /// nothing while a DNS server does not answer, so this is asked when one was not made in time.
    var nameResolves: (String, IPVersion?, TimeInterval) -> Bool = HTTPFetch.nameResolves

    func run(_ request: HTTPRequest, family: IPVersion?, timeout: TimeInterval) -> HTTPReply {
        let start = DispatchTime.now()
        let exchange = HTTPExchange(request, family: family, fetch: self)
        queue.async { exchange.begin() }
        if exchange.done.wait(timeout: start + timeout) == .timedOut {
            // This goes behind everything already on the queue, so a reply that is here still counts.
            queue.async { exchange.timeOut() }
            // As with a curl that outlived its own limit, this Mac stalled and not the network.
            guard exchange.done.wait(timeout: start + timeout + grace) == .success else {
                return HTTPReply(ending: .unmeasured("this Mac stalled"))
            }
        }
        var reply = exchange.reply
        switch reply.ending {
        case .failed, .unresolved:
            // Running out of descriptors can also show as some other error, or as no answer at all.
            if !canOpenSocket() {
                reply.ending = .unmeasured("cannot open a socket")
            } else if exchange.timedOutConnecting, !nameResolves(request.host, family, config.nameLimit) {
                reply.ending = .unresolved("no DNS answer")
            }
        case .complete, .tooLarge, .unmeasured, .proxied: break
        }
        return reply
    }

    static func canOpenSocket() -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        close(fd)
        return true
    }

    /// Whether the system's settings name a proxy for web requests: one with an address, one from
    /// a script, or one that the Mac looks for by itself. A zero means switched off.
    static func namesProxy(_ settings: [String: Any]) -> Bool {
        ["HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable"]
            .contains { (settings[$0] as? Int ?? 0) != 0 }
    }
}

#if !canImport(Network)
/// The tests also run on Linux, where only they connect.
extension HTTPFetch {
    static func systemConnection(to request: HTTPRequest, family: IPVersion?) -> HTTPConnection? { nil }
    static func proxySettings() -> [String: Any] { [:] }
    static func nameResolves(_ host: String, family: IPVersion?, limit: TimeInterval) -> Bool { true }
}
#endif

/// One fetch while it runs. Until `done` is signaled, everything here is used on the queue only.
/// The connection holds no strong reference back, so nothing stays behind if an event never comes.
private final class HTTPExchange: @unchecked Sendable {
    private enum Phase { case connecting, checkingRoute, reading, finished }

    let done = DispatchSemaphore(value: 0)
    private(set) var reply = HTTPReply(ending: .unmeasured("not finished"))
    /// Time ran out before the system reported a connection or an error.
    private(set) var timedOutConnecting = false

    private let request: HTTPRequest
    private let family: IPVersion?
    private let fetch: HTTPFetch
    private var connection: HTTPConnection?
    private var phase = Phase.connecting
    private var parser: HTTPResponseParser

    init(_ request: HTTPRequest, family: IPVersion?, fetch: HTTPFetch) {
        self.request = request; self.family = family; self.fetch = fetch
        parser = HTTPResponseParser(config: fetch.config)
    }

    func begin() {
        if fetch.proxyIsConfigured() { finish(.proxied); return }
        connection = fetch.connect(request, family)
        guard let connection else { finish(.unmeasured("cannot force IP version")); return }
        connection.start(on: fetch.queue) { [weak self] event in self?.handle(event) }
    }

    /// Events that come late or out of order are ignored.
    func handle(_ event: HTTPConnectionEvent) {
        guard phase != .finished else { return }
        switch event {
        case .ready:
            guard phase == .connecting else { return }
            phase = .checkingRoute
            connection?.checkRoute()
        case .route(let direct):
            guard phase == .checkingRoute else { return }
            guard direct else { finish(.proxied); return }
            phase = .reading
            connection?.send(Data(request.text.utf8))
            connection?.receive(atMost: fetch.config.readBytes)
        case .received(let data, let end, let fault):
            guard phase == .reading else { return }
            read(data ?? Data(), end: end, fault: fault)
        case .fault(let fault):
            // While reading, `receive` reports it too, after a page that came just before it.
            guard phase != .reading else { return }
            finish(fault.ending(connecting: phase == .connecting ? family : nil))
        }
    }

    func timeOut() {
        guard phase != .finished else { return }
        timedOutConnecting = phase == .connecting
        // The system answers `checkRoute` without the network, so silence there is a local fault.
        finish(phase == .checkingRoute ? .unmeasured("no connection report") : .failed("timed out"))
    }

    private func read(_ data: Data, end: Bool, fault: ConnectionFault?) {
        parser.append(data)
        // The end of the data can also arrive as "no message available". An empty answer without
        // any reason counts as the end too, because asking again could repeat it without a pause.
        let noMoreData = fault == nil ? end || data.isEmpty : fault == .posix(ENODATA)
        if noMoreData { parser.end() }
        switch parser.progress {
        case .complete: finish(.complete)
        case .tooLarge: finish(.tooLarge)
        case .broken(let why): finish(.failed(why))
        case .incomplete:
            if let fault { finish(fault.ending(connecting: nil)) } else { connection?.receive(atMost: fetch.config.readBytes) }
        }
    }

    private func finish(_ ending: HTTPReply.Ending) {
        phase = .finished
        reply = HTTPReply(ending: ending, status: parser.status, body: parser.body)
        connection?.cancel(graceful: ending == .complete)
        done.signal()
    }
}
