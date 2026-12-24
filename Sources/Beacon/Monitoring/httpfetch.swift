// What HTTPFetch needs from the system: a connection, made with Network.framework, the proxy
// settings, and whether a name has an address. It only translates. Every decision is in
// httpmessage.swift, which can be tested without these frameworks.

import CFNetwork
import dnssd
import Foundation
import Network
import Security

extension HTTPFetch {
    static func systemConnection(to request: HTTPRequest, family: IPVersion?) -> HTTPConnection? {
        SystemConnection(to: request, family: family)
    }

    /// The proxies in System Settings for the network in use. A dictionary with an entry for each
    /// kind of proxy.
    static func proxySettings() -> [String: Any] {
        CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] ?? [:]
    }

    /// Asks the DNS service of the Mac, which makes the lookups for the connections too. It answers
    /// at once if it found the name a moment ago. true if it could not be asked, because that says
    /// nothing about the name.
    static func nameResolves(_ host: String, family: IPVersion?, limit: TimeInterval) -> Bool {
        let lookup = NameLookup(), deadline = DispatchTime.now() + limit
        // After the deadline nobody waits for the answer.
        NameLookup.queue.async { if DispatchTime.now() < deadline { lookup.start(host, family: family) } }
        defer { NameLookup.queue.async { lookup.stop() } }
        return lookup.settled.wait(timeout: deadline) == .success
    }
}

/// One question for the addresses of a host. All of it but the wait happens on one queue, where it
/// must also end. After that no answer comes any more.
private final class NameLookup: @unchecked Sendable {
    /// Not the queue of the connections: `start` waits for the DNS service, and for a minute if that
    /// hangs. As all lookups share this queue, no more than one thread can be caught there.
    static let queue = DispatchQueue(label: "beacon.names", qos: .utility)

    let settled = DispatchSemaphore(value: 0)
    private var service: DNSServiceRef?

    func start(_ host: String, family: IPVersion?) {
        let ipv4 = DNSServiceProtocol(kDNSServiceProtocol_IPv4), ipv6 = DNSServiceProtocol(kDNSServiceProtocol_IPv6)
        let protocols = family == .ipv4 ? ipv4 : family == .ipv6 ? ipv6 : ipv4 | ipv6
        // An error is not the last word. The other family may still have an address.
        let answer: DNSServiceGetAddrInfoReply = { _, _, _, error, _, _, _, context in
            guard error == kDNSServiceErr_NoError, let context else { return }
            Unmanaged<NameLookup>.fromOpaque(context).takeUnretainedValue().settled.signal()
        }
        guard DNSServiceGetAddrInfo(&service, 0, 0, protocols, host, answer, Unmanaged.passUnretained(self).toOpaque()) == kDNSServiceErr_NoError,
              DNSServiceSetDispatchQueue(service, Self.queue) == kDNSServiceErr_NoError else { settled.signal(); return }
    }

    /// Also closes the connection to the DNS service.
    func stop() { if let service { DNSServiceRefDeallocate(service) } }
}

final class SystemConnection: HTTPConnection {
    private let connection: NWConnection
    private var queue: DispatchQueue?
    private var events: (@Sendable (HTTPConnectionEvent) -> Void)?

    /// nil when the IP version cannot be forced.
    init?(to request: HTTPRequest, family: IPVersion?) {
        guard let port = NWEndpoint.Port(rawValue: request.port),
              let parameters = Self.parameters(secure: request.secure, family: family) else { return nil }
        connection = NWConnection(host: NWEndpoint.Host(request.host), port: port, using: parameters)
    }

    /// Each check must prove that a new connection works, so nothing from an earlier one is used.
    private static func parameters(secure: Bool, family: IPVersion?) -> NWParameters? {
        let parameters: NWParameters
        if secure {
            // The system checks the certificate and the host name unless it is told not to.
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_tls_resumption_enabled(tls.securityProtocolOptions, false)
            sec_protocol_options_set_tls_tickets_enabled(tls.securityProtocolOptions, false)
            sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
            parameters = NWParameters(tls: tls)
        } else {
            parameters = NWParameters(tls: nil)
        }
        parameters.allowFastOpen = false
        // An expired answer from the DNS cache would hide a resolver that no longer works.
        parameters.expiredDNSBehavior = .prohibit
        // Only a preference: the system may still use a proxy when it cannot connect without one.
        // `checkRoute` finds out.
        parameters.preferNoProxies = true
        if let family {
            guard let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options else { return nil }
            ip.version = family == .ipv4 ? .v4 : .v6
        }
        return parameters
    }

    func start(on queue: DispatchQueue, events: @escaping @Sendable (HTTPConnectionEvent) -> Void) {
        self.queue = queue
        self.events = events
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: events(.ready)
            // "Waiting" means that it cannot connect now: no route, no DNS answer, refused. The
            // system would try again when the network changes. A check reports what is true now.
            case .waiting(let error), .failed(let error): events(.fault(ConnectionFault(error)))
            default: break
            }
        }
        connection.start(queue: queue)
    }

    func checkRoute() {
        guard let queue, let events else { return }
        connection.requestEstablishmentReport(queue: queue) { report in
            events(.route(direct: report.map { !$0.usedProxy } ?? false))
        }
    }

    func send(_ data: Data) {
        // If sending fails, `receive` reports why, after any reply that came first.
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    func receive(atMost count: Int) {
        guard let events else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: count) { data, _, end, error in
            events(.received(data, end: end, fault: error.map { ConnectionFault($0) }))
        }
    }

    func cancel(graceful: Bool) {
        // Some versions of macOS keep a cancelled connection for as long as it has a handler.
        connection.stateUpdateHandler = nil
        events = nil
        if graceful { connection.cancel() } else { connection.forceCancel() }
    }
}

extension ConnectionFault {
    init(_ error: NWError) {
        switch error {
        case .posix(let code): self = .posix(code.rawValue)
        case .dns(let code): self = .dns(code)
        case .tls(let code): self = .tls(code)
        default: self = .unknown
        }
    }
}
