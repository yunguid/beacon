// In-process ICMP echo, replacing a /sbin/ping process per target per cycle (six process
// launches every 3 seconds were most of Beacon's CPU use).
//
// macOS lets unprivileged processes open SOCK_DGRAM/IPPROTO_ICMP sockets. On Darwin such a
// socket behaves like a raw one in two ways that matter here:
// - Received packets include the IPv4 header, so the reply's TTL (and from it the hop count
//   that tells a portal's local answer from the real target) is read as /sbin/ping did.
// - It receives every ICMP echo reply arriving at this Mac, including other processes' pings.
//   A reply is accepted only if its identifier, sequence number, source address and random
//   payload all match a request we sent, and its checksum is valid.
//
// One socket serves all probes. It is read only when the kernel reports a packet, so it costs
// nothing while none arrive. RTT is the kernel's receive timestamp (SO_TIMESTAMP) minus the send
// time, like ping(8), cross-checked against the monotonic clock so a wall-clock change cannot
// produce a bogus value. If the socket cannot be created at all (e.g. blocked by policy),
// callers fall back to /sbin/ping.

import Darwin
import Foundation

final class ICMPPinger: @unchecked Sendable {
    static let shared = ICMPPinger()
    static let payloadSize = 16

    enum Result: Equatable {
        case reply(ms: Double, ttl: Int)
        case lost
        /// This Mac could not send the probe.
        case unmeasured(String)
        /// ICMP sockets are not available to this process; use /sbin/ping instead.
        case unavailable
    }

    private final class Waiter {
        let address: in_addr_t
        let payload: [UInt8]
        let sentWall: timeval
        let sentMono: TimeInterval
        let done = DispatchSemaphore(value: 0)
        /// Set before `done` is signalled.
        var result = Result.lost
        init(address: in_addr_t, payload: [UInt8], sentWall: timeval, sentMono: TimeInterval) {
            self.address = address; self.payload = payload; self.sentWall = sentWall; self.sentMono = sentMono
        }
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "beacon.icmp", qos: .userInitiated)
    private var fd: Int32 = -1
    private var receiver: DatagramReceiver?
    /// Tells a failure of the current socket from a late one of a socket already replaced.
    private var generation = 0
    private var permanentlyUnavailable = false
    private let identifier = UInt16.random(in: 1...UInt16.max)
    private var nextSequence = UInt16.random(in: 0...UInt16.max)
    private var waiters: [UInt16: Waiter] = [:]

    // MARK: - Probe

    func ping(_ address: in_addr, timeoutMs: Int) -> Result {
        var payload = [UInt8](repeating: 0, count: Self.payloadSize)
        arc4random_buf(&payload, payload.count)

        lock.lock()
        guard ensureSocket() else {
            let gone = permanentlyUnavailable
            lock.unlock()
            return gone ? .unavailable : .unmeasured("no ICMP socket")
        }
        var seq = nextSequence
        // Skip sequence numbers still awaiting replies (after a wrap).
        while waiters[seq] != nil { seq &+= 1 }
        nextSequence = seq &+ 1
        let packet = Self.echoRequest(identifier: identifier, sequence: seq, payload: payload)
        var wall = timeval(); gettimeofday(&wall, nil)
        let waiter = Waiter(address: address.s_addr, payload: payload, sentWall: wall, sentMono: BandwidthClock.now())
        waiters[seq] = waiter
        // Replacing the socket takes the lock too, so this descriptor is still ours.
        let failure = send(packet, to: address)
        if let failure, [EBADF, ENOTSOCK, EPIPE].contains(failure) { closeSocket() }
        lock.unlock()
        defer { lock.lock(); if waiters[seq] === waiter { waiters[seq] = nil }; lock.unlock() }

        if let failure {
            // No route, interface down: the network's problem, as ping(8) counts it.
            if [EHOSTUNREACH, ENETUNREACH, ENETDOWN, EHOSTDOWN, EADDRNOTAVAIL].contains(failure) { return .lost }
            return .unmeasured("sendto: \(String(cString: strerror(failure)))")
        }
        guard waiter.done.wait(timeout: .now() + .milliseconds(timeoutMs)) == .success else { return .lost }
        return waiter.result
    }

    /// Nil when sent, otherwise the error number.
    private func send(_ packet: [UInt8], to address: in_addr) -> Int32? {
        var to = sockaddr_in()
        to.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        to.sin_family = sa_family_t(AF_INET)
        to.sin_addr = address
        let sent = withUnsafePointer(to: &to) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(fd, packet, packet.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return sent == packet.count ? nil : errno
    }

    // MARK: - Socket

    /// Closes the socket; the next probe opens a fresh one.
    func replaceSocket() {
        lock.lock(); defer { lock.unlock() }
        closeSocket()
    }

    /// Opens the socket unless it is open. False when that fails. Call with the lock held.
    private func ensureSocket() -> Bool {
        if fd >= 0 { return true }
        if permanentlyUnavailable { return false }
        let s = socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)
        guard s >= 0 else {
            let err = errno
            if [EPERM, EACCES, EPROTONOSUPPORT, EAFNOSUPPORT].contains(err) {
                permanentlyUnavailable = true
                DiagLog.shared.warn("icmp", "ICMP sockets unavailable (\(String(cString: strerror(err)))); using /sbin/ping")
            } else {
                DiagLog.shared.warn("icmp", "cannot open ICMP socket: \(String(cString: strerror(err)))", throttleKey: "icmp-socket")
            }
            return false
        }
        _ = fcntl(s, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_TIMESTAMP, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        // Every echo reply on this Mac arrives here; leave room for other processes' pings.
        var rcvbuf: Int32 = 256 * 1024
        setsockopt(s, SOL_SOCKET, SO_RCVBUF, &rcvbuf, socklen_t(MemoryLayout<Int32>.size))
        fd = s
        generation &+= 1
        let gen = generation
        receiver = DatagramReceiver(socket: s, queue: queue, received: { [weak self] in self?.received($0) },
                                    failed: { [weak self] in self?.receiverFailed($0, generation: gen) })
        return true
    }

    private func receiverFailed(_ reason: String, generation gen: Int) {
        lock.lock(); defer { lock.unlock() }
        guard gen == generation else { return }
        DiagLog.shared.warn("icmp", "\(reason); reopening", throttleKey: "icmp-recv")
        closeSocket()
    }

    /// Call with the lock held. Replies to the probes still waiting can no longer be read, which
    /// says nothing about the network, so those probes do not count as lost.
    private func closeSocket() {
        guard fd >= 0 else { return }
        fd = -1
        receiver?.cancel()
        receiver = nil
        for waiter in waiters.values {
            waiter.result = .unmeasured("ICMP socket replaced")
            waiter.done.signal()
        }
        waiters = [:]
    }

    private func received(_ datagram: DatagramReceiver.Datagram) {
        let receivedMono = BandwidthClock.now()
        guard let echo = Self.parseEchoReply(datagram.bytes), echo.identifier == identifier else { return }
        lock.lock()
        guard let waiter = waiters[echo.sequence], waiter.address == datagram.source,
              waiter.payload == echo.payload else { lock.unlock(); return }
        waiters[echo.sequence] = nil
        lock.unlock()

        let mono = (receivedMono - waiter.sentMono) * 1000
        var ms = mono
        if let arrived = datagram.arrived {
            let kernel = Double(arrived.tv_sec - waiter.sentWall.tv_sec) * 1000
                + Double(Int(arrived.tv_usec) - Int(waiter.sentWall.tv_usec)) / 1000
            // The kernel stamps arrival before this code runs, so it is the more precise value,
            // unless the wall clock moved in between.
            if kernel >= 0, kernel <= mono + 5 { ms = kernel }
        }
        waiter.result = .reply(ms: max(0, ms), ttl: echo.ttl)
        waiter.done.signal()
    }

    // MARK: - Packets (pure, tested)

    static func checksum(_ bytes: ArraySlice<UInt8>) -> UInt16 {
        var sum: UInt32 = 0
        var i = bytes.startIndex
        while i + 1 < bytes.endIndex {
            sum &+= UInt32(bytes[i]) << 8 | UInt32(bytes[i + 1])
            i += 2
        }
        if i < bytes.endIndex { sum &+= UInt32(bytes[i]) << 8 }
        while sum >> 16 != 0 { sum = (sum & 0xffff) + (sum >> 16) }
        return ~UInt16(sum)
    }

    static func echoRequest(identifier: UInt16, sequence: UInt16, payload: [UInt8]) -> [UInt8] {
        var p: [UInt8] = [8, 0, 0, 0, UInt8(identifier >> 8), UInt8(identifier & 0xff),
                          UInt8(sequence >> 8), UInt8(sequence & 0xff)] + payload
        let c = checksum(p[...])
        p[2] = UInt8(c >> 8); p[3] = UInt8(c & 0xff)
        return p
    }

    struct EchoReply: Equatable {
        var identifier: UInt16
        var sequence: UInt16
        var ttl: Int
        var payload: [UInt8]
    }

    /// An IPv4 packet carrying a valid ICMP echo reply, or nil.
    static func parseEchoReply(_ packet: [UInt8]) -> EchoReply? {
        guard packet.count >= 20, packet[0] >> 4 == 4 else { return nil }
        let headerLength = Int(packet[0] & 0x0f) * 4
        guard headerLength >= 20, packet[9] == UInt8(IPPROTO_ICMP), packet.count >= headerLength + 8 else { return nil }
        let icmp = packet[headerLength...]
        let i = icmp.startIndex
        guard icmp[i] == 0, icmp[i + 1] == 0, checksum(icmp) == 0 else { return nil }
        return EchoReply(identifier: UInt16(icmp[i + 4]) << 8 | UInt16(icmp[i + 5]),
                         sequence: UInt16(icmp[i + 6]) << 8 | UInt16(icmp[i + 7]),
                         ttl: Int(packet[8]),
                         payload: Array(icmp[(i + 8)...]))
    }

    static func timestamp(control: [UInt8], length: Int) -> timeval? {
        let limit = min(length, control.count), headerSize = MemoryLayout<cmsghdr>.size
        var offset = 0
        while offset + headerSize <= limit {
            let header: cmsghdr = control.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: cmsghdr.self) }
            let len = Int(header.cmsg_len)
            guard len >= headerSize, len <= limit - offset else { return nil }
            if header.cmsg_level == SOL_SOCKET, header.cmsg_type == SCM_TIMESTAMP,
               len >= headerSize + MemoryLayout<timeval>.size {
                return control.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset + headerSize, as: timeval.self) }
            }
            offset += (len + 3) & ~3  // CMSG_ALIGN: 4-byte alignment on Darwin
        }
        return nil
    }
}

/// Reads one datagram socket. The kernel reports each arrival, so waiting costs nothing.
///
/// It owns the descriptor and closes it once no read can still be running. Closing it earlier
/// could make a read use a number that the system has already given to another file.
final class DatagramReceiver {
    struct Datagram {
        let bytes: [UInt8]
        let source: in_addr_t
        /// When the packet reached the kernel, if the socket has SO_TIMESTAMP set.
        let arrived: timeval?
    }

    private enum Read { case datagram(Datagram), nothing, failed(String) }

    /// Scratch storage owned exclusively by the read source's handler on `queue`.
    private final class Buffers {
        var packet = [UInt8](repeating: 0, count: 2048)
        var control = [UInt8](repeating: 0, count: 256)
    }

    private let events: DispatchSourceRead

    /// Both handlers run on `queue`. `failed` is called at most once, for a socket that can
    /// receive nothing any more, and no handler runs after it.
    init(socket: Int32, queue: DispatchQueue, received: @escaping (Datagram) -> Void,
         failed: @escaping (String) -> Void) {
        let events = DispatchSource.makeReadSource(fileDescriptor: socket, queue: queue)
        let buffers = Buffers()
        self.events = events
        events.setEventHandler {
            // One wake takes everything that has arrived.
            while !events.isCancelled {
                switch Self.read(socket, buffer: &buffers.packet, control: &buffers.control) {
                case .datagram(let datagram): received(datagram)
                case .nothing: return
                case .failed(let reason):
                    events.cancel()
                    failed(reason)
                }
            }
        }
        events.setCancelHandler { close(socket) }
        events.activate()
    }

    deinit { events.cancel() }

    func cancel() { events.cancel() }

    private static func read(_ socket: Int32, buffer: inout [UInt8], control: inout [UInt8]) -> Read {
        var from = sockaddr_in()
        var iov = iovec()
        var msg = msghdr()
        let n: Int = buffer.withUnsafeMutableBytes { buf in
            control.withUnsafeMutableBytes { ctl in
                withUnsafeMutablePointer(to: &from) { fromPtr in
                    withUnsafeMutablePointer(to: &iov) { iovPtr in
                        iovPtr.pointee.iov_base = buf.baseAddress
                        iovPtr.pointee.iov_len = buf.count
                        msg.msg_name = UnsafeMutableRawPointer(fromPtr)
                        msg.msg_namelen = socklen_t(MemoryLayout<sockaddr_in>.size)
                        msg.msg_iov = iovPtr
                        msg.msg_iovlen = 1
                        msg.msg_control = ctl.baseAddress
                        msg.msg_controllen = socklen_t(ctl.count)
                        return recvmsg(socket, &msg, MSG_DONTWAIT)
                    }
                }
            }
        }
        let error = errno
        if n > 0 {
            return .datagram(Datagram(bytes: Array(buffer.prefix(n)), source: from.sin_addr.s_addr,
                                      arrived: ICMPPinger.timestamp(control: control, length: Int(msg.msg_controllen))))
        }
        // The kernel reports a socket that was shut down as readable for ever, with nothing in it.
        if n == 0 { return .failed("the ICMP socket was shut down") }
        if [EAGAIN, EWOULDBLOCK, EINTR].contains(error) { return .nothing }
        return .failed("recvmsg: \(String(cString: strerror(error)))")
    }
}

/// IPv4 address for a ping target: a literal, or the first A record. Nil if it does not resolve.
func resolveIPv4(_ host: String) -> in_addr? {
    var addr = in_addr()
    if inet_pton(AF_INET, host, &addr) == 1 { return addr }
    var hints = addrinfo()
    hints.ai_family = AF_INET
    hints.ai_socktype = SOCK_DGRAM
    var result: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else { return nil }
    defer { freeaddrinfo(result) }
    guard let sa = first.pointee.ai_addr, first.pointee.ai_family == AF_INET else { return nil }
    return sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
}
