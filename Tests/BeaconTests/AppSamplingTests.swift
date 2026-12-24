import Darwin
import Foundation
import Testing
@testable import Beacon

/// Stands in for nettop: a shell script that notes its process number and then prints what
/// nettop prints, or keeps running until it is stopped.
private final class FakeNettop: @unchecked Sendable {
    enum Run { case tables, nonsense, endless, stubborn }

    private let file = FileManager.default.temporaryDirectory.appendingPathComponent("nettop-\(UUID().uuidString)")
    private let lock = NSLock()
    private var plan: [Run]
    private let longRun: Run?
    private var asked: [TimeInterval] = []

    /// What each start does, in order. The last one repeats. `longRun` is for the full measurements.
    init(_ plan: Run..., longRun: Run? = nil) { self.plan = plan; self.longRun = longRun }
    deinit { try? FileManager.default.removeItem(at: file) }

    /// The windows Beacon asked for.
    var windows: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return asked }

    func command(_ window: TimeInterval) -> AppBandwidthMonitor.Command {
        lock.lock(); defer { lock.unlock() }
        asked.append(window)
        let run = window == 10 ? longRun ?? next() : next()
        // The first line reports a process of an earlier start that is still alive.
        let note = """
        last=$(tail -n 1 "$0" 2>/dev/null)
        [ -n "$last" ] && kill -0 "$last" 2>/dev/null && echo overlap >> "$0"
        """
        let header = ",interface,state,bytes_in,bytes_out,packets_in,packets_out,"
        let script: String
        switch run {
        case .tables:
            script = """
            echo $$ >> "$0"
            echo '\(header)'
            echo 'Browser.999999,,,5000,5000,50,50,'
            echo '\(header)'
            echo 'Browser.999999,,,80,20,5,4,'
            echo 'tcp4 192.0.2.1.50000<->198.51.100.2.443,en0,Established,80,20,5,4,'
            """
        case .nonsense: script = "echo $$ >> \"$0\"; echo nonsense"
        case .endless: script = "echo $$ >> \"$0\"; exec sleep 60"
        case .stubborn: script = "trap '' TERM; echo $$ >> \"$0\"; exec sleep 60"
        }
        return ("/bin/bash", ["-c", note + "\n" + script, file.path])
    }

    private func next() -> Run { plan.count > 1 ? plan.removeFirst() : plan[0] }

    private var notes: [Substring] {
        ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n")
    }
    var started: [Int32] { notes.compactMap { Int32($0) } }
    var overlapped: Bool { notes.contains("overlap") }

    /// Waits until this many have started, or until the test is cancelled by its time limit.
    func waitForStart(_ count: Int = 1) async { await wait { started.count >= count } }
    func waitForLongRun() async { await wait { windows.contains(10) } }
    private func wait(until isDone: () -> Bool) async {
        while !isDone(), !Task.isCancelled { try? await Task.sleep(nanoseconds: 5_000_000) }
    }
}

private extension AppBandwidthMonitor {
    /// Returns once no sampling loop is left. Never returns while one is running.
    func idle() async {
        await withCheckedContinuation { done in queue.async { done.resume() } }
    }
}

@Suite struct AppSamplingTests {
    private let callbacks = DispatchQueue(label: "test.apps")

    private func monitor(_ nettop: FakeNettop, openDelay: TimeInterval = 0) -> AppBandwidthMonitor {
        AppBandwidthMonitor(config: AppSamplingConfig(openDelay: openDelay), callbackQueue: callbacks,
                            command: nettop.command)
    }

    /// Results in order, as the menu gets them.
    private func results(of monitor: AppBandwidthMonitor) -> AsyncStream<AppBandwidthSnapshot?> {
        AsyncStream { stream in monitor.start { stream.yield($0) } }
    }

    /// On a busy Mac a measurement can fail, and Beacon then tries again.
    private func success(in results: inout AsyncStream<AppBandwidthSnapshot?>.AsyncIterator) async throws -> AppBandwidthSnapshot {
        while true { if let result = try #require(await results.next()) { return result } }
    }

    @Test(.timeLimit(.minutes(1))) func nothingRunsWhileTheMenuIsClosed() async {
        let nettop = FakeNettop(.endless)
        let monitor = monitor(nettop)
        monitor.start { _ in }
        monitor.reset()
        await monitor.idle()
        #expect(nettop.started.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aShortMeasurementComesFirstThenFullOnes() async throws {
        let nettop = FakeNettop(.tables)
        let monitor = monitor(nettop)
        defer { monitor.stop() }
        var results = results(of: monitor).makeAsyncIterator()
        monitor.setSampling(true)
        let first = try await success(in: &results)
        #expect(first.apps.map(\.name) == ["Browser"])
        #expect(first.apps.first?.downBytes == 80)
        // The stats log states packets per ten seconds, so three seconds must not be counted.
        #expect(first.connections == nil)
        let second = try await success(in: &results)
        #expect(second.connections?.open == 1)
        #expect(second.connections?.apps.map(\.name) == ["Browser"])
        #expect(second.connections?.packetsReceived == 5)
        let windows = nettop.windows
        #expect(windows.first == 3 && windows.drop { $0 == 3 }.allSatisfy { $0 == 10 } && windows.contains(10), "\(windows)")
    }

    @Test func nettopIsAskedForTheWindow() {
        let command = AppBandwidthMonitor.nettop(window: 3)
        #expect(command.path == "/usr/bin/nettop")
        #expect(command.arguments.prefix(7) == ["-L", "2", "-n", "-x", "-d", "-s", "3"])
    }

    @Test(.timeLimit(.minutes(1))) func closingTheMenuStopsNettopAtOnce() async throws {
        let nettop = FakeNettop(.endless)
        let monitor = monitor(nettop)
        monitor.start { _ in }
        monitor.setSampling(true)
        await nettop.waitForStart()
        let closedAt = BandwidthClock.now()
        monitor.setSampling(false)
        await monitor.idle()
        #expect(BandwidthClock.now() - closedAt < 5)
        let pid = try #require(nettop.started.first)
        #expect(kill(pid, 0) == -1)
        #expect(nettop.started.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func aMenuThatClosesAgainAtOnceStartsNothing() async {
        let nettop = FakeNettop(.endless), reference = FakeNettop(.endless)
        let monitor = monitor(nettop, openDelay: 30), undelayed = self.monitor(reference)
        defer { undelayed.stop() }
        monitor.start { _ in }
        undelayed.start { _ in }
        for _ in 0..<50 { monitor.setSampling(true); monitor.setSampling(false) }
        // This time the menu stays open for as long as nettop would need to start.
        monitor.setSampling(true)
        undelayed.setSampling(true)
        await reference.waitForStart()
        let closedAt = BandwidthClock.now()
        monitor.setSampling(false)
        await monitor.idle()
        #expect(BandwidthClock.now() - closedAt < 5)
        #expect(nettop.windows.isEmpty && nettop.started.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func reopeningWaitsUntilTheLastNettopHasEnded() async {
        // One that ignores the request to end is killed half a second later.
        let nettop = FakeNettop(.stubborn)
        let monitor = monitor(nettop)
        monitor.start { _ in }
        for round in 1...3 {
            monitor.setSampling(true)
            await nettop.waitForStart(round)
            monitor.setSampling(false)
        }
        await monitor.idle()
        #expect(nettop.started.count == 3)
        #expect(!nettop.overlapped)
    }

    @Test(.timeLimit(.minutes(1))) func aNewConnectionStartsOverWithAShortMeasurement() async throws {
        let nettop = FakeNettop(.tables, longRun: .endless)
        let monitor = monitor(nettop)
        defer { monitor.stop() }
        var results = results(of: monitor).makeAsyncIterator()
        monitor.setSampling(true)
        _ = try await success(in: &results)
        await nettop.waitForLongRun()
        monitor.reset()
        let next = try await success(in: &results)
        #expect(next.connections == nil)
        #expect(nettop.windows.drop { $0 == 3 }.prefix(2) == [10, 3])
        #expect(!nettop.overlapped)
    }

    @Test(.timeLimit(.minutes(1))) func aFailedFirstMeasurementIsRepeatedJustAsShort() async throws {
        let nettop = FakeNettop(.nonsense, .tables)
        let monitor = monitor(nettop)
        defer { monitor.stop() }
        var results = results(of: monitor).makeAsyncIterator()
        monitor.setSampling(true)
        let first = try #require(await results.next())
        #expect(first == nil)
        _ = try await success(in: &results)
        #expect(nettop.windows.prefix(2) == [3, 3])
    }

    @Test(.timeLimit(.minutes(1))) func noResultArrivesAfterTheMenuClosed() async {
        let nettop = FakeNettop(.tables, .endless)
        let monitor = monitor(nettop)
        let received = LockedCount()
        monitor.start { _ in received.add() }
        callbacks.suspend()
        monitor.setSampling(true)
        // The second start proves that the first result is waiting for the callback queue.
        await nettop.waitForStart(2)
        monitor.setSampling(false)
        callbacks.resume()
        await withCheckedContinuation { done in callbacks.async { done.resume() } }
        #expect(received.value == 0)
    }
}

private final class LockedCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

@Suite struct AppBandwidthOpeningMenuTests {
    private func snapshot(_ name: String) -> AppBandwidthSnapshot {
        AppBandwidthSnapshot(apps: [AppBandwidthUsage(id: name, name: name, downBytes: 90, upBytes: 10)],
                             totalBytes: 100, seconds: 10)
    }

    @Test func anOldListStaysMarkedAsOldUntilTheFirstNewSample() {
        var display = AppBandwidthDisplay()
        display.record(snapshot("Browser"), at: 0)
        #expect(display.title(at: 0) == "Top apps (~100%): Browser")
        // The menu is closed for an hour, and nothing is sampled.
        for minute in 1...60 { _ = display.title(at: Double(minute) * 60) }
        display.menuOpened(at: 3_600)
        #expect(display.title(at: 3_600) == "Top apps (stale) (~100%): Browser")
        #expect(display.title(at: 3_603) == "Top apps (stale) (~100%): Browser")
        // The first new sample does not wait for the ten seconds between visible changes.
        display.record(snapshot("Mail"), at: 3_603.5)
        #expect(display.title(at: 3_603.5) == "Top apps (~100%): Mail")
        display.record(snapshot("Browser"), at: 3_608)
        #expect(display.title(at: 3_608) == "Top apps (~100%): Mail")
        #expect(display.title(at: 3_613.5) == "Top apps (~100%): Browser")
    }

    @Test func aListFromAMomentAgoIsStillCurrent() {
        var display = AppBandwidthDisplay()
        display.record(snapshot("Browser"), at: 100)
        _ = display.title(at: 100)
        display.menuOpened(at: 108)
        #expect(display.title(at: 108) == "Top apps (~100%): Browser")
        #expect(display.title(at: 115) == "Top apps (~100%): Browser")
        #expect(display.title(at: 116) == "Top apps (stale) (~100%): Browser")
    }

    @Test func anOldListDoesNotStayWhenNoNewSampleComes() {
        var display = AppBandwidthDisplay()
        display.record(snapshot("Browser"), at: 0)
        display.menuOpened(at: 3_600)
        for second in stride(from: 3_601.0, through: 3_660, by: 1) {
            if Int(second) % 10 == 0 { display.record(nil, at: second) }
            #expect(display.title(at: second) == "Top apps (stale) (~100%): Browser")
        }
        #expect(display.title(at: 3_661) == "Top apps: unavailable")
    }

    @Test func failuresOfAnEarlierOpeningAreForgotten() {
        var display = AppBandwidthDisplay()
        for second in [1.0, 3, 7] { display.record(nil, at: second) }
        #expect(display.title(at: 7) == "Top apps: unavailable")
        display.menuOpened(at: 9)
        #expect(display.title(at: 9) == "Top apps: measuring…")
        display.record(snapshot("Browser"), at: 12.5)
        #expect(display.title(at: 12.5) == "Top apps (~100%): Browser")
    }

    @Test func aNewConnectionDropsAListFromBeforeTheMenuOpened() {
        var display = AppBandwidthDisplay()
        display.record(snapshot("Browser"), at: 0)
        display.menuOpened(at: 3_600)
        _ = display.title(at: 3_600)
        display.restart(at: 3_601)
        #expect(display.title(at: 3_610) == "Top apps: measuring…")
    }
}
