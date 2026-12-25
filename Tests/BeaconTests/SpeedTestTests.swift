import Foundation
import Testing
@testable import Beacon

// MARK: - Simulated link

/// macOS joins the timers of background programs to save energy, and tests on GitHub are one. There
/// `Thread.sleep` can end late by several times a short wait. A strict timer does not.
private func sleepExactly(_ time: TimeInterval) {
    let over = DispatchSemaphore(value: 0)
    let timer = DispatchSource.makeTimerSource(flags: .strict, queue: DispatchQueue.global(qos: .userInteractive))
    timer.schedule(deadline: .now() + time, leeway: .nanoseconds(0))
    timer.setEventHandler { over.signal() }
    timer.resume()
    over.wait()
    timer.cancel()
}

/// A FIFO bottleneck on an absolute schedule (so sleep overshoot cannot accumulate): each chunk
/// occupies the link for size / rate seconds after the previous one. Each request waits one RTT
/// before its first byte, and uploads are credited on completion like the real transport.
private final class SimLink: @unchecked Sendable {
    let lock = NSLock()
    var bytesPerSecond: Double
    var rtt: TimeInterval
    var nextFree = BandwidthClock.now()
    var failWith: Error?
    var stallAfterBytes: Int?
    /// From this many bytes on, the link has another rate.
    var change: (afterBytes: Int, bytesPerSecond: Double)?
    /// The end of one request is lost: the first one that ends after this many bytes. It comes this much later.
    var losesAnEnd: (afterBytes: Int, for: TimeInterval)?
    /// The server refuses requests of these sizes.
    var refuses = 0..<0
    var largestRequest = 0
    var moved = 0
    /// Ground truth: when each chunk finished crossing the link.
    var delivered: [(t: TimeInterval, bytes: Int)] = []
    var latencyMs: Double

    /// What the link really carried over the last half of its bytes, in Mbps.
    func trueRateOfLastHalf() -> Double {
        lock.lock(); defer { lock.unlock() }
        let total = delivered.reduce(0) { $0 + $1.bytes }
        var cum = 0, start: TimeInterval?
        for d in delivered { cum += d.bytes; if start == nil, cum >= total / 2 { start = d.t } }
        guard let start, let end = delivered.last?.t, end > start else { return 0 }
        let bytes = delivered.filter { $0.t > start }.reduce(0) { $0 + $1.bytes }
        return Double(bytes) * 8 / (end - start) / 1e6
    }
    init(mbps: Double, rtt: TimeInterval = 0.01, latencyMs: Double = 12) {
        bytesPerSecond = mbps * 1e6 / 8; self.rtt = rtt; self.latencyMs = latencyMs
    }

    /// How long this request waits for its end, if it is the one that loses it.
    func loseAnEnd() -> TimeInterval? {
        guard let loss = losesAnEnd, moved >= loss.afterBytes else { return nil }
        losesAnEnd = nil
        return loss.for
    }
}

private final class SimTransport: SpeedTransport, @unchecked Sendable {
    let link: SimLink
    private let lock = NSLock()
    private var cancelled = false
    private var requests = 0
    /// After this many requests, the next one never ends.
    private let hangsAfter: Int
    init(_ link: SimLink, hangsAfter: Int = .max) { self.link = link; self.hangsAfter = hangsAfter }

    private var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    func transfer(_ direction: SpeedDirection, size: Int, timeout: TimeInterval, onBytes: @escaping (Int) -> Void) throws {
        if let e = link.lock.withLock({ link.failWith }) { throw e }
        if link.lock.withLock({ link.refuses.contains(size) }) { throw SpeedTestError.httpStatus(429) }
        link.lock.withLock { link.largestRequest = max(link.largestRequest, size) }
        requests += 1
        while requests > hangsAfter {
            if isCancelled { throw SpeedTestError.cancelled }
            Thread.sleep(forTimeInterval: 0.01)
        }
        sleepExactly(link.rtt)
        let deadline = Date().addingTimeInterval(timeout)
        var sent = 0
        let chunk = 65_536
        while sent < size {
            var waited = sent == 0
            if size - sent <= chunk, let loss = link.lock.withLock({ link.loseAnEnd() }) {
                let end = Date().addingTimeInterval(loss)
                while Date() < end, !isCancelled { Thread.sleep(forTimeInterval: 0.01) }
                waited = true
            }
            if isCancelled { throw SpeedTestError.cancelled }
            if Date() > deadline { throw URLError(.timedOut) }
            let n = min(chunk, size - sent)
            let (doneAt, stalled) = link.lock.withLock { () -> (TimeInterval, Bool) in
                if link.stallAfterBytes.map({ link.moved >= $0 }) == true { return (0, true) }
                if let change = link.change, link.moved >= change.afterBytes { link.bytesPerSecond = change.bytesPerSecond }
                // While a transfer runs, the line does not wait for this thread to wake up.
                let start = waited ? max(BandwidthClock.now(), link.nextFree) : link.nextFree
                link.nextFree = start + Double(n) / link.bytesPerSecond
                return (link.nextFree, false)
            }
            if stalled { Thread.sleep(forTimeInterval: 0.01); continue }
            let wait = doneAt - BandwidthClock.now()
            if wait > 0 { sleepExactly(wait) }
            sent += n
            link.lock.withLock { link.moved += n; link.delivered.append((BandwidthClock.now(), n)) }
            if direction == .download { onBytes(n) }
        }
        if direction == .upload { onBytes(size) }
    }

    func probeLatency(timeout: TimeInterval) throws -> Double {
        if isCancelled { throw SpeedTestError.cancelled }
        let ms = link.lock.withLock { link.latencyMs }
        sleepExactly(ms / 1000)
        return ms
    }

    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    func close() { cancel() }
}

/// Real-time phases are slow; shrink every duration while keeping the shape of the algorithm.
private func fastConfig(budget: Int = 4_000_000, maxBudget: Int? = nil) -> SpeedTestConfig {
    var c = SpeedTestConfig(budgetBytes: budget, maxBudgetBytes: maxBudget ?? budget)
    c.warmup = 0.2; c.maxWarmup = 0.4; c.minSteady = 0.4; c.maxPhase = 2.5; c.stallTimeout = 0.8
    c.shortPhase = 0.2; c.drainTimeout = 0.3
    c.requestTarget = 0.15; c.uploadRequestTarget = 0.1; c.maxRequestTarget = 0.5
    c.initialRequest = 16_384; c.minRequest = 4096; c.maxRequest = 1_000_000
    c.latencyProbeInterval = 0.1; c.idleLatencySamples = 3; c.latencyTimeout = 1; c.tick = 0.02
    c.requestTimeout = 3; c.fastLinkMbps = 150
    return c
}

/// The simulated link works in real time, so one short stop of a busy Mac can spoil a measurement.
/// It gets three attempts. A mistake of the engine spoils all of them.
private func threeAttempts<T>(_ measure: () -> T, until isRight: (T) -> Bool) -> T {
    var result = measure()
    for _ in 1...2 where !isRight(result) { result = measure() }
    return result
}

private func isNear(_ mbps: Double?, _ truth: Double, within share: Double) -> Bool {
    mbps.map { abs($0 - truth) / truth < share } ?? false
}

/// Five measurements of one phase, each with a new link, in the order of their error against what the
/// link really carried. The one in the middle does not depend on a few short stops of a busy Mac.
private func fivePhases(_ direction: SpeedDirection, mbps: Double, rtt: TimeInterval = 0.01, budget: Int,
                        config: SpeedTestConfig) -> [(phase: SpeedPhaseResult, error: Double)] {
    (1...5).map { _ in
        let link = SimLink(mbps: mbps, rtt: rtt)
        let phase = SpeedTest.runPhase(direction, config: config, budget: ByteBudget(limit: budget), idleRTTms: rtt * 1000,
                                       makeTransport: { SimTransport(link) }, control: SpeedTestControl(),
                                       isCurrentNetwork: { true }, progress: { _ in })
        let truth = link.trueRateOfLastHalf()
        return (phase, ((phase.mbps ?? 0) - truth) / truth)
    }.sorted { $0.error < $1.error }
}

// MARK: - Pure parts

@Suite struct ThroughputMeterTests {
    @Test func interpolatesCumulativeBytesAndRates() {
        var m = ThroughputMeter()
        for i in 0...100 { m.add(1000, at: Double(i) * 0.01) }  // 100 KB/s for 1s
        #expect(m.total == 101_000)
        // Bytes that share a point must not move in time: a fast link spends its budget in a few points.
        let r = m.rate(from: 0.5, to: 1)!
        #expect(abs(r - 100_000) / 100_000 < 0.02)
        #expect(abs(m.time(reaching: 51_000)! - 0.5) < 0.01)
    }

    @Test func coalescesSoMemoryStaysBounded() {
        var m = ThroughputMeter()
        for i in 0..<100_000 { m.add(10, at: Double(i) * 0.0001) }  // 10s of tiny chunks
        #expect(m.total == 1_000_000)
        let r = m.rate(from: 2, to: 8)!
        #expect(abs(r - 100_000) / 100_000 < 0.05)
    }

    @Test func uploadBytesCountOverTheTimeOfTheirRequest() {
        var m = ThroughputMeter()
        m.beginUpload(1, at: 0)
        m.beginUpload(2, at: 1)
        m.confirmUpload(1, bytes: 2000, at: 2)
        #expect(m.total == 2000)
        #expect(m.firstByteAt == 2)
        m.confirmUpload(2, bytes: 4000, at: 3)
        #expect(m.lastByteAt == 3)
        #expect(m.cumulative(at: 1) == 1000)
        #expect(m.cumulative(at: 2) == 4000)
        #expect(m.rate(from: 2, to: 3) == 2000)
        #expect(abs(m.time(reaching: 4000)! - 2) < 0.001)
        #expect(m.time(reaching: 6001) == nil)
    }

    @Test func uploadsAreCompleteUpToTheOldestOpenRequest() {
        var m = ThroughputMeter()
        #expect(m.complete(at: 5) == 5)
        m.beginUpload(1, at: 0)
        m.beginUpload(2, at: 0.2)
        #expect(m.complete(at: 0.5) == 0)
        m.confirmUpload(1, bytes: 1000, at: 0.5)
        #expect(m.complete(at: 0.6) == 0.2)
        m.abandonUpload(2)
        #expect(m.complete(at: 0.7) == 0.7)
        #expect(m.total == 1000)
    }

    @Test func uploadThatHangsIsNotWaitedFor() {
        var m = ThroughputMeter()
        m.beginUpload(1, at: 0)
        m.beginUpload(2, at: 0)
        m.confirmUpload(2, bytes: 1000, at: 0.5)
        #expect(m.complete(at: 1.9) == 0)
        #expect(m.complete(at: 2.1) == 2.1)
        // On a slow link every request takes long. That is no reason to leave one out.
        m.beginUpload(2, at: 2)
        m.confirmUpload(2, bytes: 1000, at: 5)
        #expect(m.complete(at: 8.9) == 0)
        #expect(m.complete(at: 9.1) == 9.1)
    }

    @Test func fastestHalfLeavesOutTheRampAndTheStalledEnd() {
        var m = ThroughputMeter()
        #expect(m.fastestHalf() == nil)
        // 1 MB in the first second, 8 MB in the next one, and the last megabyte three seconds later.
        for i in 1...10 { m.add(100_000, at: Double(i) * 0.1) }
        for i in 1...10 { m.add(800_000, at: 1 + Double(i) * 0.1) }
        m.add(1_000_000, at: 5)
        let half = m.fastestHalf()!
        #expect(abs(half.rate - 8_000_000) / 8_000_000 < 0.02, "\(half)")
        #expect(half.from >= 0.95 && half.to <= 2.05, "\(half)")
    }

    @Test func fastestHalfOfUploadsNeedsNoSecondConfirmation() {
        var m = ThroughputMeter()
        m.beginUpload(1, at: 3)
        m.confirmUpload(1, bytes: 2000, at: 5)
        #expect(abs(m.fastestHalf()!.rate - 1000) < 1)
    }

    /// Downloads at these rates in MB/s, each for a tenth of a second.
    private func meter(_ rates: [Double]) -> ThroughputMeter {
        var m = ThroughputMeter()
        m.add(1, at: 0)
        for (i, rate) in rates.enumerated() { m.add(Int(rate * 100_000), at: Double(i + 1) * 0.1) }
        return m
    }

    @Test func rampAndDrainDoNotCount() {
        // One second of ramp, three at 10 MB/s, and then the last requests with a pause.
        let m = meter(Array(repeating: 4, count: 10) + Array(repeating: 10, count: 30) + Array(repeating: 1, count: 10))
        let r = m.measured(ended: 5, budgetSpentAt: 4, warmup: 1, config: .standard)!
        #expect(abs(r.rate - 10_000_000) < 100_000, "\(r)")
        #expect(abs(r.from - 1) < 0.01 && r.to == 4, "\(r)")
        // Without the end of the budget, everything after the warmup counts.
        #expect(m.measured(ended: 5, budgetSpentAt: nil, warmup: 1, config: .standard)!.to == 5)
    }

    @Test func warmupLeavesHalfOfTheBytes() {
        let m = meter(Array(repeating: 10, count: 12))
        let r = m.measured(ended: 1.2, budgetSpentAt: nil, warmup: 1, config: .standard)!
        #expect(abs(r.from - 0.6) < 0.01, "\(r)")
    }

    @Test func shortPhaseCountsItsFastestHalf() {
        // The first connection finds the budget spent after half a second, while the others still get faster.
        let m = meter([1, 2, 4, 8, 16, 32, 32, 32, 2, 0, 0, 0, 0, 1])
        let r = m.measured(ended: 1.4, budgetSpentAt: 0.5, warmup: 1, config: .standard)!
        #expect(abs(r.rate - 32_000_000) < 500_000, "\(r)")
        #expect(r.from >= 0.49 && r.to <= 0.81, "\(r)")
    }

    @Test func climbingRateIsNotTheFullRate() {
        let climbing = meter([4, 5, 6, 7, 8, 9, 10]), flat = meter([10, 9, 10, 11, 10, 9, 10])
        #expect(climbing.isClimbing(in: (0, 0, 0.7), tolerance: 0.3))
        #expect(climbing.isClimbing(in: climbing.fastestHalf()!, tolerance: 0.1))
        #expect(!flat.isClimbing(in: (0, 0, 0.7), tolerance: 0.1))
    }

    @Test func timeOfAnOpenUploadDoesNotCount() {
        // Each of two connections moves 1 MB per second. The first one is in its fifth request at the end.
        var m = ThroughputMeter()
        for i in 0..<4 {
            m.beginUpload(1, at: Double(i))
            m.beginUpload(2, at: Double(i) + 0.5)
            m.confirmUpload(1, bytes: 1_000_000, at: Double(i) + 1)
            m.confirmUpload(2, bytes: 1_000_000, at: Double(i) + 1.5)
        }
        m.beginUpload(1, at: 4)
        let r = m.measured(ended: 4.6, budgetSpentAt: nil, warmup: 1, config: .standard)!
        #expect(r.to == 4, "\(r)")
        #expect(abs(r.rate - 2_000_000) < 1000, "\(r)")
    }

    @Test func stabilityNeedsSteadyRateAfterWarmup() {
        var steady = ThroughputMeter(), ramping = ThroughputMeter()
        var cum = 0.0
        for i in 0...400 {
            let t = Double(i) * 0.01
            steady.add(1000, at: t)
            let next = 500 * t * t * 100  // accelerating
            ramping.add(Int(next - cum) + 1, at: t); cum = next
        }
        #expect(steady.isStable(now: 4, steadyFrom: 1, minSteady: 2, tolerance: 0.1))
        #expect(!steady.isStable(now: 2, steadyFrom: 1, minSteady: 2, tolerance: 0.1))
        #expect(!ramping.isStable(now: 4, steadyFrom: 1, minSteady: 2, tolerance: 0.1))
    }

    @Test func budgetNeverOvercommitsUnderConcurrency() {
        let b = ByteBudget(limit: 1_000_000)
        DispatchQueue.concurrentPerform(iterations: 64) { _ in
            while b.reserve(7_000, minimum: 1_000) > 0 {}
        }
        #expect(b.used <= 1_000_000)
        #expect(b.used > 990_000)
        b.extend(to: 500)
        #expect(b.limit == 1_000_000)
    }

    @Test func budgetSkipsTheSizesThatTheServerRefuses() {
        let b = ByteBudget(limit: 8_999), avoided = 2_000..<4_000
        #expect(b.reserve(1_999, minimum: 100, avoiding: avoided) == 1_999)
        #expect(b.reserve(2_000, minimum: 100, avoiding: avoided) == 4_000)
        // 3000 bytes remain, which is a size to avoid too.
        #expect(b.reserve(9_000, minimum: 100, avoiding: avoided) == 1_999)
        #expect(b.reserve(9_000, minimum: 100, avoiding: avoided) == 1_001)
        #expect(b.used == b.limit)
    }

    @Test func uploadKeepsItsShareAndTotalStaysUnderCeiling() {
        let c = SpeedTestConfig.standard
        #expect(c.downloadBudget == 20_000_000)
        #expect(c.uploadBudget(downloadUsed: 20_000_000) == 12_000_000)
        #expect(c.uploadBudget(downloadUsed: 5_000_000) == 27_000_000)
        #expect(c.uploadBudget(downloadUsed: 40_000_000) == 12_000_000)
        #expect(c.maxDownloadBudget == 40_000_000)
        #expect(SpeedTestConfig.lowData.maxBudgetBytes == SpeedTestConfig.lowData.budgetBytes)
    }
}

@Suite struct SpeedResultFormattingTests {
    func phase(_ d: SpeedDirection, _ mbps: Double?, lower: Bool = false, error: String? = nil) -> SpeedPhaseResult {
        var p = SpeedPhaseResult(direction: d); p.mbps = mbps; p.budgetLimited = lower; p.error = error
        p.streams = 4; p.bytes = 1_000_000
        return p
    }

    @Test func titles() {
        var r = SpeedTestResult(download: phase(.download, 268.4), upload: phase(.upload, 4.26), idleLatencyMs: 9.4)
        r.download?.loadedLatencyMs = 41; r.upload?.loadedLatencyMs = 30
        #expect(r.status == .ok)
        #expect(r.title == "Last test: 268↓ / 4.3↑ Mbps · 9ms, 41ms loaded")
        r.download = phase(.download, 480, lower: true)
        #expect(r.title.hasPrefix("Last test: ≥480↓"))
        r.upload = phase(.upload, nil, error: "timed out")
        #expect(r.status == .partial)
        #expect(r.title == "Partial test: ≥480↓ / —↑ Mbps (upload: timed out)")
        let failed = SpeedTestResult(download: phase(.download, nil, error: "offline"))
        #expect(failed.title == "Test failed — download: offline")
        var cancelled = SpeedTestResult(); cancelled.cancelled = true
        #expect(cancelled.title == "Speed test cancelled")
    }
}

// MARK: - Engine against a simulated link

@Suite(.serialized) struct SpeedEngineTests {
    @Test func measuresSteadyLinkAccuratelyAndStopsEarly() {
        let link = SimLink(mbps: 40)
        // One late wake of a busy Mac spoils the two seconds that count as steady. Leave time for more.
        var c = fastConfig(budget: 100_000_000); c.maxPhase = 12
        let r = threeAttempts { SpeedTest.run(config: c, makeTransport: { SimTransport(link) }) } until: {
            isNear($0.download?.mbps, 40, within: 0.15) && isNear($0.upload?.mbps, 40, within: 0.2)
        }
        #expect(isNear(r.download?.mbps, 40, within: 0.15), "download \(String(describing: r.download?.mbps))")
        #expect(isNear(r.upload?.mbps, 40, within: 0.2), "upload \(String(describing: r.upload?.mbps))")
        #expect(r.download?.stable == true)
        #expect(r.download?.budgetLimited == false)
        #expect(r.idleLatencyMs == 12)
        // Stopped on stability long before spending the budget.
        #expect(r.bytesReserved < c.budgetBytes)
        // Four requests of 0.15 s share 5 MB/s, so they stop growing long before the limit of 1 MB.
        #expect(link.largestRequest < 600_000, "\(link.largestRequest)")
        #expect(r.status == .ok)
    }

    @Test func slowHighLatencyLinkIsMeasuredWithinTheDeadline() throws {
        let link = SimLink(mbps: 2, rtt: 0.08, latencyMs: 600)
        let t0 = Date()
        let r = SpeedTest.run(config: fastConfig(), makeTransport: { SimTransport(link) })
        let down = try #require(r.download?.mbps)
        #expect(abs(down - 2) / 2 < 0.25, "download \(down)")
        #expect(Date().timeIntervalSince(t0) < 12)
    }

    @Test func payloadNeverExceedsBudget() {
        let link = SimLink(mbps: 400)
        let c = fastConfig(budget: 3_000_000)
        let r = SpeedTest.run(config: c, makeTransport: { SimTransport(link) })
        #expect(r.bytesReserved <= c.maxBudgetBytes)
        #expect(link.moved <= c.maxBudgetBytes)
        #expect(r.download?.mbps != nil)
    }

    @Test func onlyFastLinksMayExtendTheBudget() {
        let c = fastConfig(budget: 6_000_000, maxBudget: 12_000_000)
        let (r, moved) = threeAttempts {
            let fast = SimLink(mbps: 250)
            return (SpeedTest.run(config: c, makeTransport: { SimTransport(fast) }), fast.moved)
        } until: { r, _ in r.bytesReserved > c.budgetBytes }
        #expect(r.bytesReserved > c.budgetBytes)
        #expect(r.bytesReserved <= c.maxBudgetBytes)
        #expect(moved <= c.maxBudgetBytes)

        let modest = SimLink(mbps: 60)
        var slow = c; slow.maxPhase = 6; slow.minSteady = 5  // force it to run out of budget
        slow.shortPhase = 0.02 // the budget lasts longer than this
        let m = SpeedTest.run(config: slow, makeTransport: { SimTransport(modest) })
        #expect(m.bytesReserved <= c.budgetBytes)
        #expect(m.budgetBytes == c.budgetBytes)
    }

    /// An upload over Wi-Fi can still show half of its real rate when a budget of a few tenths of a second ends.
    @Test(arguments: [(shortPhase: 5.0, extended: true), (0.02, false)])
    func aBudgetThatLastsAMomentMayGrow(_ shortPhase: Double, _ extended: Bool) {
        var c = fastConfig(budget: 1_000_000)
        c.fastLinkMbps = 1000; c.shortPhase = shortPhase; c.maxPhase = 1; c.minSteady = 5
        let link = SimLink(mbps: 40), budget = ByteBudget(limit: 1_000_000)
        let phase = SpeedTest.runPhase(.upload, config: c, budget: budget, extendTo: 2_000_000, idleRTTms: 10,
                                       makeTransport: { SimTransport(link) }, control: SpeedTestControl(),
                                       isCurrentNetwork: { true }, progress: { _ in })
        #expect(budget.limit == (extended ? 2_000_000 : 1_000_000))
        #expect(phase.bytes > 0 && phase.bytes <= budget.limit)
    }

    /// On a slow uplink eight first requests would take too long to be confirmed.
    @Test(arguments: [(mbps: 100.0, uploadStreams: 8), (10, 4)])
    func onlyAFastLinkGetsMoreConnectionsForItsUpload(_ mbps: Double, _ uploadStreams: Int) {
        let link = SimLink(mbps: mbps)
        let r = SpeedTest.run(config: fastConfig(budget: 2_000_000), makeTransport: { SimTransport(link) })
        #expect(r.download?.streams == 4)
        #expect(r.upload?.streams == uploadStreams)
    }

    @Test func cancelStopsPromptly() {
        let link = SimLink(mbps: 5)
        let control = SpeedTestControl()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { control.cancel() }
        let t0 = Date()
        var c = fastConfig(budget: 40_000_000); c.maxPhase = 30; c.minSteady = 30
        let r = SpeedTest.run(config: c, makeTransport: { SimTransport(link) }, control: control)
        #expect(Date().timeIntervalSince(t0) < 2.5)
        #expect(r.cancelled)
        #expect(r.upload == nil)
    }

    @Test func networkChangeStopsAndSkipsUpload() {
        let link = SimLink(mbps: 5)
        let start = Date()
        let r = SpeedTest.run(config: fastConfig(budget: 40_000_000), makeTransport: { SimTransport(link) },
                              isCurrentNetwork: { Date().timeIntervalSince(start) < 0.6 })
        #expect(r.download?.error == "network changed")
        #expect(r.upload == nil)
        #expect(r.networkChanged)
        #expect(r.status == .failed)
        #expect(r.title == "Test stopped — network changed")
    }

    @Test func networkChangeAfterTheLastPhaseStillInvalidatesTheResult() {
        let link = SimLink(mbps: 40)
        // Flip once upload is under way; the final check after both phases must catch it.
        var phasesDone = false
        let flipped = SpeedTest.run(config: fastConfig(budget: 2_000_000), makeTransport: { SimTransport(link) },
                                    isCurrentNetwork: { !phasesDone },
                                    progress: { if case .transfer(.upload, let mbps) = $0, mbps != nil { phasesDone = true } })
        #expect(flipped.networkChanged)
        #expect(flipped.status == .failed)
    }

    @Test func fastLinkIsMeasuredOnItsSteadyPartNotItsRamp() {
        // A budget that runs out during ramp-up: the result must match what the link actually
        // carried at its end, not be dragged down by the start. With the ramp it reads 15% low here.
        let runs = fivePhases(.download, mbps: 200, rtt: 0.02, budget: 8_000_000, config: fastConfig())
        #expect(abs(runs[2].error) < 0.1, "\(runs.map(\.error))")
        #expect(runs.contains { !$0.phase.budgetLimited }, "a flat link must not be reported as a lower bound")
    }

    @Test func downloadOfFewMegabytesReadsItsRealRate() {
        // 5 MB last 0.2 seconds here. Bytes that count 50 ms too early or too late made this read 33% low.
        let runs = fivePhases(.download, mbps: 200, budget: 5_000_000, config: .lowData)
        #expect(abs(runs[2].error) < 0.15, "\(runs.map(\.error))")
    }

    @Test func uploadDoesNotDependOnWhereItsLastRequestsEnd() {
        // When all bytes of a request counted at its end, this read 24% low.
        let runs = fivePhases(.upload, mbps: 100, budget: 12_000_000, config: .standard)
        #expect(abs(runs[2].error) < 0.12, "\(runs.map(\.error))")
        #expect(runs.contains { !$0.phase.budgetLimited })
    }

    @Test func rateThatStillClimbsWhenTheBudgetEndsIsALowerBound() {
        let link = SimLink(mbps: 50)
        link.change = (afterBytes: 2_400_000, bytesPerSecond: 25_000_000)
        // Requests reach this short target at once, so only the rate itself can show it.
        var c = fastConfig(); c.requestTarget = 0.02; c.minSteady = 5
        let phase = SpeedTest.runPhase(.download, config: c, budget: ByteBudget(limit: 4_000_000), idleRTTms: 1,
                                       makeTransport: { SimTransport(link) }, control: SpeedTestControl(),
                                       isCurrentNetwork: { true }, progress: { _ in })
        #expect(phase.budgetLimited)
    }

    @Test func budgetSpentOnShortRequestsGivesALowerBound() {
        // The 8 MB are gone while half of the time still goes into the waits between requests. The last
        // requests are cut short, so the rate no longer climbs.
        let link = SimLink(mbps: 400, rtt: 0.03, latencyMs: 30)
        let r = SpeedTest.run(config: .lowData, makeTransport: { SimTransport(link) })
        #expect(r.download?.budgetLimited == true)
        #expect(r.upload?.budgetLimited == true)
    }

    @Test(arguments: [SpeedDirection.download, .upload])
    func lostEndOfTheLastRequestDoesNotCount(_ direction: SpeedDirection) {
        // Real connections do this. The 3 MB last a quarter of a second here, so the 1.5 seconds without
        // data at the end made this read about 10 Mbps.
        let phase = threeAttempts {
            let link = SimLink(mbps: 100)
            link.losesAnEnd = (afterBytes: 2_200_000, for: 1.5)
            return SpeedTest.runPhase(direction, config: .lowData, budget: ByteBudget(limit: 3_000_000), idleRTTms: 10,
                                      makeTransport: { SimTransport(link) }, control: SpeedTestControl(),
                                      isCurrentNetwork: { true }, progress: { _ in })
        } until: { isNear($0.mbps, 100, within: 0.25) }
        #expect(isNear(phase.mbps, 100, within: 0.25), "\(String(describing: phase.mbps))")
        #expect(phase.error == nil)
    }

    @Test(arguments: [SpeedDirection.download, .upload])
    func phaseEndsWhenOnlyAHangingRequestIsLeft(_ direction: SpeedDirection) {
        let link = SimLink(mbps: 100)
        var made = 0
        let phase = SpeedTest.runPhase(direction, config: .standard, budget: ByteBudget(limit: 12_000_000), idleRTTms: 10, makeTransport: {
            made += 1
            return SimTransport(link, hangsAfter: made == 3 ? 3 : .max)
        }, control: SpeedTestControl(), isCurrentNetwork: { true }, progress: { _ in })
        #expect(phase.error == nil)
        #expect(isNear(phase.mbps, 100, within: 0.25), "\(String(describing: phase.mbps))")
        #expect(phase.elapsed < 5, "\(phase.elapsed)")
    }

    @Test func downloadNeverAsksForASizeThatTheServerRefuses() {
        var c = fastConfig(); c.refusedDownloads = 100_000..<400_000
        let budget = ByteBudget(limit: 4_000_000)
        let phase = SpeedTest.runPhase(.download, config: c, budget: budget, idleRTTms: 10, makeTransport: { [link = SimLink(mbps: 100)] in
            link.lock.withLock { link.refuses = 100_000..<400_000 }
            return SimTransport(link)
        }, control: SpeedTestControl(), isCurrentNetwork: { true }, progress: { _ in })
        #expect(phase.error == nil)
        #expect(phase.bytes == budget.used)
    }

    @Test func phaseWaitsForAnUploadThatIsNotConfirmedYet() {
        // One of the last requests gets its answer 0.3 seconds late.
        var c = fastConfig(); c.drainTimeout = 0
        let budget = ByteBudget(limit: 2_000_000), link = SimLink(mbps: 40)
        link.losesAnEnd = (afterBytes: 1_800_000, for: 0.3)
        let phase = SpeedTest.runPhase(.upload, config: c, budget: budget, idleRTTms: 10, makeTransport: { SimTransport(link) },
                                       control: SpeedTestControl(), isCurrentNetwork: { true }, progress: { _ in })
        #expect(phase.bytes == budget.used)
    }

    @Test func pauseDoesNotEndAPhaseWithBudgetLeft() {
        // Each 64 KB take 0.13 seconds here.
        var c = fastConfig(); c.drainTimeout = 0.05; c.maxPhase = 1; c.minSteady = 5
        let phase = SpeedTest.runPhase(.download, config: c, budget: ByteBudget(limit: 40_000_000), idleRTTms: 10, makeTransport: { [link = SimLink(mbps: 4)] in
            SimTransport(link)
        }, control: SpeedTestControl(), isCurrentNetwork: { true }, progress: { _ in })
        #expect(phase.elapsed > 1)
        #expect(phase.bytes > 300_000)
    }

    @Test func fastUploadExtendsItsBudgetWhileRequestsAreOpen() {
        let phase = threeAttempts {
            let link = SimLink(mbps: 1000)
            return SpeedTest.runPhase(.upload, config: .standard, budget: ByteBudget(limit: 12_000_000), extendTo: 24_000_000,
                                      idleRTTms: 10, makeTransport: { SimTransport(link) }, control: SpeedTestControl(),
                                      isCurrentNetwork: { true }, progress: { _ in })
        } until: { $0.bytes > 12_000_000 }
        #expect(phase.bytes > 12_000_000)
        #expect(phase.bytes <= 24_000_000)
    }

    @Test func uploadGoesOnWhenOneConnectionHangs() {
        let phase = threeAttempts {
            let link = SimLink(mbps: 30)
            var made = 0
            return SpeedTest.runPhase(.upload, config: .standard, budget: ByteBudget(limit: 100_000_000), idleRTTms: 10, makeTransport: {
                made += 1
                return SimTransport(link, hangsAfter: made == 3 ? 2 : .max)
            }, control: SpeedTestControl(), isCurrentNetwork: { true }, progress: { _ in })
        } until: { $0.stable && isNear($0.mbps, 30, within: 0.12) }
        #expect(isNear(phase.mbps, 30, within: 0.12), "upload \(String(describing: phase.mbps))")
        #expect(phase.stable)
    }

    @Test func reportedBudgetIsTheOneThatApplied() {
        let link = SimLink(mbps: 8)
        var c = fastConfig(budget: 2_000_000, maxBudget: 4_000_000); c.maxPhase = 0.6
        let r = SpeedTest.run(config: c, makeTransport: { SimTransport(link) })
        #expect(r.budgetBytes == c.budgetBytes)
    }

    @Test func stalledLinkFailsWithReason() {
        let link = SimLink(mbps: 5)
        link.stallAfterBytes = 0
        let r = SpeedTest.run(config: fastConfig(), makeTransport: { SimTransport(link) })
        #expect(r.download?.error == "no data received")
        #expect(r.status == .failed)
    }

    @Test func permanentServerErrorIsReportedNotRetriedForever() {
        let link = SimLink(mbps: 5)
        link.failWith = SpeedTestError.httpStatus(403)
        let t0 = Date()
        let r = SpeedTest.run(config: fastConfig(), makeTransport: { SimTransport(link) })
        #expect(r.download?.error == "server HTTP 403")
        #expect(r.title.hasPrefix("Test failed"))
        #expect(Date().timeIntervalSince(t0) < 3)
        #expect(!SpeedTest.isRetryable(SpeedTestError.httpStatus(403)))
        #expect(!SpeedTest.isRetryable(SpeedTestError.httpStatus(429)))
        #expect(SpeedTest.reason(SpeedTestError.httpStatus(429)) == "too many tests, try again later")
        #expect(SpeedTest.isRetryable(SpeedTestError.httpStatus(503)))
        #expect(SpeedTest.isRetryable(URLError(.timedOut)))
    }

    @Test func loadedLatencyIsMeasuredDuringTransfer() {
        let link = SimLink(mbps: 20)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { link.lock.withLock { link.latencyMs = 80 } }
        let r = SpeedTest.run(config: fastConfig(budget: 40_000_000), makeTransport: { SimTransport(link) })
        #expect(r.idleLatencyMs == 12)
        #expect(r.download?.loadedLatencyMs == 80)
    }

    @Test func idleLatencyCancelsBeforeAndDuringWarmup() {
        final class BlockingLatencyTransport: SpeedTransport, @unchecked Sendable {
            let gate = DispatchSemaphore(value: 0)
            let started = DispatchSemaphore(value: 0)
            func transfer(_ direction: SpeedDirection, size: Int, timeout: TimeInterval, onBytes: @escaping (Int) -> Void) throws {}
            func probeLatency(timeout: TimeInterval) throws -> Double {
                started.signal()
                _ = gate.wait(timeout: .now() + timeout)
                throw SpeedTestError.cancelled
            }
            func cancel() { gate.signal() }
            func close() { cancel() }
        }

        let alreadyCancelled = SpeedTestControl()
        alreadyCancelled.cancel()
        var created = 0
        #expect(SpeedTest.idleLatency(config: .standard, makeTransport: { created += 1; return BlockingLatencyTransport() },
                                      control: alreadyCancelled) == nil)
        #expect(created == 0)

        let transport = BlockingLatencyTransport()
        let control = SpeedTestControl()
        DispatchQueue.global().async {
            _ = transport.started.wait(timeout: .now() + 5)
            control.cancel()
        }
        let started = BandwidthClock.now()
        let result = SpeedTest.idleLatency(config: .standard, makeTransport: { transport }, control: control)
        #expect(result == nil)
        #expect(BandwidthClock.now() - started < 1.5)
    }

    @Test func loadedLatencyMonitorWakesImmediatelyOnPhaseStop() {
        let link = SimLink(mbps: 10)
        var c = fastConfig(budget: 40_000_000)
        c.latencyTimeout = 3.0
        c.latencyProbeInterval = 4.0
        c.maxPhase = 0.3
        c.minSteady = 5
        let started = BandwidthClock.now()
        let phase = SpeedTest.runPhase(.download, config: c, budget: ByteBudget(limit: 40_000_000), idleRTTms: 10,
                                       makeTransport: { SimTransport(link) }, control: SpeedTestControl(),
                                       isCurrentNetwork: { true }, progress: { _ in })
        #expect(phase.error == nil)
        #expect(BandwidthClock.now() - started < 2.0)
    }

    @Test func postBudgetHungTrailingUploadDrainsCleanlyWithoutStallFailure() {
        // fastConfig has drainTimeout = 0.3s and stallTimeout = 0.8s, both shorter than
        // ThroughputMeter.complete's 2s floor, so a hung trailing upload must drain cleanly.
        let link = SimLink(mbps: 40)
        var made = 0
        let c = fastConfig(budget: 2_000_000)
        let phase = SpeedTest.runPhase(.upload, config: c, budget: ByteBudget(limit: 2_000_000), idleRTTms: 10, makeTransport: {
            made += 1
            return SimTransport(link, hangsAfter: made == 3 ? 2 : .max)
        }, control: SpeedTestControl(), isCurrentNetwork: { true }, progress: { _ in })
        #expect(phase.error == nil)
        #expect(phase.mbps != nil)
        #expect(phase.bytes > 0)
        #expect(phase.elapsed < 3.0)
    }
}

// MARK: - URLSession transport

private final class SpeedProtocol: URLProtocol {
    static let lock = NSLock()
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var mime = "application/octet-stream"
    nonisolated(unsafe) static var bodySize: Int?
    nonisolated(unsafe) static var stall = false
    nonisolated(unsafe) static var headers: [String: String] = [:]
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        let stall = Self.stall, status = Self.status, mime = Self.mime, fixed = Self.bodySize, extra = Self.headers
        Self.lock.unlock()
        if stall { return }
        let requested = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "bytes" })?.value.flatMap(Int.init) ?? 0
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": mime].merging(extra) { $1 })!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(count: fixed ?? requested))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite(.serialized) struct SpeedTransportTests {
    func transport(status: Int = 200, mime: String = "application/octet-stream", bodySize: Int? = nil,
                   stall: Bool = false, headers: [String: String] = [:]) -> URLSessionSpeedTransport {
        SpeedProtocol.lock.lock()
        SpeedProtocol.status = status; SpeedProtocol.mime = mime; SpeedProtocol.bodySize = bodySize
        SpeedProtocol.stall = stall; SpeedProtocol.headers = headers
        SpeedProtocol.lock.unlock()
        return URLSessionSpeedTransport { $0.protocolClasses = [SpeedProtocol.self] }
    }

    @Test func downloadCountsEveryByteAndUploadCreditsOnCompletion() throws {
        let t = transport(); defer { t.close() }
        var down = 0
        try t.transfer(.download, size: 50_000, timeout: 2) { down += $0 }
        #expect(down == 50_000)
        let u = transport(mime: "text/plain", bodySize: 0); defer { u.close() }
        var up: [Int] = []
        try u.transfer(.upload, size: 30_000, timeout: 2) { up.append($0) }
        #expect(up == [30_000])
    }

    @Test func rejectsPortalRedirectErrorAndWrongSizes() {
        let cases: [URLSessionSpeedTransport] = [
            transport(mime: "text/html"), transport(status: 302), transport(status: 503),
            transport(bodySize: 16), transport(bodySize: 64)
        ]
        for t in cases {
            #expect(throws: (any Error).self) { try t.transfer(.download, size: 32, timeout: 2) { _ in } }
            t.close()
        }
        let big = transport(mime: "text/plain", bodySize: URLSessionSpeedTransport.responseLimit + 1)
        #expect(throws: (any Error).self) { try big.transfer(.upload, size: 32, timeout: 2) { _ in } }
        big.close()
    }

    @Test func stalledTransferTimesOutAndCancelIsPrompt() {
        let t = transport(stall: true); defer { t.close() }
        let t0 = Date()
        #expect(throws: (any Error).self) { try t.transfer(.download, size: 32, timeout: 0.1) { _ in } }
        #expect(Date().timeIntervalSince(t0) < 1.5)

        let c = transport(stall: true); defer { c.close() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { c.cancel() }
        let t1 = Date()
        #expect(throws: (any Error).self) { try c.transfer(.download, size: 32, timeout: 10) { _ in } }
        #expect(Date().timeIntervalSince(t1) < 1.5)
    }

    @Test func latencyProbeSubtractsServerTime() throws {
        #expect(URLSessionSpeedTransport.serverTimingMs("cfSpeedEdge;dur=3, cfSpeedWorker;dur=21") == 21)
        #expect(URLSessionSpeedTransport.serverTimingMs("cfRequestDuration;dur=4.5, cfSpeedWorker;dur=21") == 4.5)
        #expect(URLSessionSpeedTransport.serverTimingMs("cfL4;desc=\"rtt=1\"") == nil)
        #expect(URLSessionSpeedTransport.serverTimingMs(nil) == nil)
        let t = transport(headers: ["Server-Timing": "cfSpeedWorker;dur=100000"]); defer { t.close() }
        #expect(try t.probeLatency(timeout: 2) == 0)
    }

    @Test func randomUploadBodyIsNotCompressible() {
        let d = URLSessionSpeedTransport.randomData(4096)
        #expect(d.count == 4096)
        #expect(Set(d).count > 200)
    }

    @Test func randomUploadSlabSlicesVaryAndFallbackHandlesOversizedRequests() {
        #expect(URLSessionSpeedTransport.randomData(0).isEmpty)
        let slices = (0..<5).map { _ in URLSessionSpeedTransport.randomData(4096) }
        #expect(slices.allSatisfy { $0.count == 4096 && Set($0).count > 200 })
        #expect(Set(slices).count > 1)
        let oversized = URLSessionSpeedTransport.randomData(URLSessionSpeedTransport.uploadSlabSize + 32)
        #expect(oversized.count == URLSessionSpeedTransport.uploadSlabSize + 32)
        #expect(Set(oversized.prefix(4096)).count > 200)
    }
}
