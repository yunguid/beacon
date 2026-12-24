import Darwin
import Foundation
import Testing
@testable import Beacon

@Suite struct DatagramReceiverTests {
    private let queue = DispatchQueue(label: "test.receiver")

    /// Two connected sockets of this Mac: one for the receiver, one for the test.
    private func sockets(_ type: Int32) throws -> (receiving: Int32, other: Int32) {
        var ends: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, type, 0, &ends) == 0)
        return (ends[0], ends[1])
    }

    /// Whether the other end of `socket` is gone.
    private func peerClosed(_ socket: Int32) -> Bool {
        send(socket, [0], 1, MSG_DONTWAIT) < 0 && ![EAGAIN, EWOULDBLOCK, ENOBUFS].contains(errno)
    }

    @Test(.timeLimit(.minutes(1))) func deliversEveryPacketOnceAndInOrder() async throws {
        let (receiving, other) = try sockets(SOCK_DGRAM)
        defer { close(other) }
        let (packets, stream) = AsyncStream.makeStream(of: [UInt8].self)
        // Held back, so that several packets wait for the same wake.
        queue.suspend()
        let receiver = DatagramReceiver(socket: receiving, queue: queue, received: { stream.yield($0.bytes) },
                                        failed: { _ in stream.finish() })
        for value in UInt8(1)...4 { #expect(send(other, [value, value], 2, 0) == 2) }
        queue.resume()
        var iterator = packets.makeAsyncIterator()
        for value in UInt8(1)...4 { #expect(await iterator.next() == [value, value]) }
        #expect(send(other, [5], 1, 0) == 1)
        #expect(await iterator.next() == [5])
        receiver.cancel()
    }

    @Test(.timeLimit(.minutes(1))) func cancellingClosesTheSocket() async throws {
        let (receiving, other) = try sockets(SOCK_DGRAM)
        defer { close(other) }
        let receiver = DatagramReceiver(socket: receiving, queue: queue, received: { _ in }, failed: { _ in })
        #expect(!peerClosed(other))
        receiver.cancel()
        while !peerClosed(other), !Task.isCancelled { try? await Task.sleep(nanoseconds: 1_000_000) }
        #expect(peerClosed(other))
    }

    @Test(.timeLimit(.minutes(1))) func lettingGoOfTheReceiverClosesTheSocketToo() async throws {
        let (receiving, other) = try sockets(SOCK_DGRAM)
        defer { close(other) }
        var receiver: DatagramReceiver? = DatagramReceiver(socket: receiving, queue: queue, received: { _ in }, failed: { _ in })
        #expect(receiver != nil && !peerClosed(other))
        receiver = nil
        while !peerClosed(other), !Task.isCancelled { try? await Task.sleep(nanoseconds: 1_000_000) }
        #expect(peerClosed(other))
    }

    /// Such a socket stays readable for ever. Taking that for a packet would keep a core busy.
    @Test(.timeLimit(.minutes(1))) func aSocketThatCanReceiveNothingIsReportedOnce() async throws {
        let (receiving, other) = try sockets(SOCK_STREAM)
        let (failures, stream) = AsyncStream.makeStream(of: String.self)
        let receiver = DatagramReceiver(socket: receiving, queue: queue, received: { _ in }, failed: { stream.yield($0) })
        close(other)
        var iterator = failures.makeAsyncIterator()
        #expect(await iterator.next() != nil)
        // Whatever the failed socket could still cause is ahead of this in the queue.
        queue.async { queue.async { stream.finish() } }
        #expect(await iterator.next() == nil)
        withExtendedLifetime(receiver) {}
    }

    /// Nothing answers this address: a Mac has only 127.0.0.1, and what Linux sends back is not
    /// in the form that Darwin delivers.
    @Test(.timeLimit(.minutes(1))) func replacingTheSocketEndsWaitingProbesWithoutCountingThemAsLost() async throws {
        let pinger = ICMPPinger()
        let address = try #require(resolveIPv4("127.0.0.2"))
        let began = BandwidthClock.now()
        let (results, stream) = AsyncStream.makeStream(of: ICMPPinger.Result.self)
        for _ in 0..<3 {
            DispatchQueue.global().async { stream.yield(pinger.ping(address, timeoutMs: 40_000)) }
        }
        // The probes start on their own time, so replace until each of them has met it.
        let replacing = Task {
            while !Task.isCancelled { pinger.replaceSocket(); try? await Task.sleep(nanoseconds: 5_000_000) }
        }
        var iterator = results.makeAsyncIterator()
        for _ in 0..<3 { #expect(await iterator.next() == .unmeasured("ICMP socket replaced")) }
        replacing.cancel()
        #expect(BandwidthClock.now() - began < 20)
    }
}
