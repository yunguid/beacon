// Speed test against Cloudflare (speed.cloudflare.com), built to be accurate on links from
// satellite to gigabit within a hard data budget.
//
// Throughput is what all connections together moved per second once TCP has ramped up, not the
// sum of per-request times: those count every request's round trip as idle link time and badly
// under-read fast links. Per direction:
//   1. Four connections (a single TCP flow often cannot fill a fast or lossy path) fetch or post
//      requests that start at 64 KB and double until each takes ~0.75s (longer on high-RTT
//      links, so gaps between requests stay small). An upload uses eight if the download was
//      fast, because its budget is gone before four requests at a time fill such a link.
//   2. A meter timestamps every byte. The first second (or 4 RTTs, at most 3s) is warmup and
//      excluded, but measurement always covers at least the last half of the bytes. Once the
//      budget is spent, the connections drain one by one; that tail is excluded too. A budget
//      that lasts less than a second is mostly ramp and drain, and one lost packet at the end
//      can stop the last request for longer than that. Only the fastest half counts then: the
//      stretch with half of the bytes that took the least time.
//   3. The phase stops as soon as the rate is stable (four overlapping 1s windows within 10%)
//      after at least 2s of steady state, or after 12s, or when its budget is spent. If the
//      budget ran out while throughput was still climbing (the second half of the measured
//      bytes >30% faster than the first), or before requests took five times as long as the
//      quickest one, the result is a lower bound and shown with ≥.
// Latency is measured idle before the test and under load during each phase (bufferbloat), on
// a separate connection, as the HTTP round trip minus Cloudflare's reported server time.
//
// Upload bytes count when the server confirms the whole request, not as they enter the send
// buffer: buffered megabytes would read about twice the real rate on a fast link. They then
// count evenly over the time of their request. If all of them counted at its end, a fast link
// would often read 15 to 30% low, because the requests still grow. The rate is known up to the
// start of the oldest open request, so upload requests aim for 0.4s.
//
// Every request reserves its full size from the budget before it starts and nothing is given
// back, so payload bytes never exceed the budget even if requests are cut short. HTTP and TLS
// overhead (~1–3%) is extra. The budget is 32 MB: download may use 20 MB and upload the rest
// (at least 12 MB). Only a fast link may grow it, once per phase, to 40 MB down and 64 MB in
// total: one that reaches 150 Mbps when a phase runs out, or whose phase lasted less than a
// second. Wi-Fi can need longer than 12 MB to reach half of its rate for an upload.
// On Low Data Mode or metered networks the budget is 8 MB and never grows.

import Darwin
import Foundation

enum SpeedTestError: Error {
    case budgetExceeded, invalidResponse, networkChanged, cancelled, stalled
    case httpStatus(Int)
}

enum SpeedDirection: String {
    case download, upload
}

/// Thread-safe stop switch shared with the UI.
final class SpeedTestControl: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var nextID = 0
    private var handlers: [Int: () -> Void] = [:]

    func cancel() {
        lock.lock()
        let wasCancelled = cancelled
        cancelled = true
        let pending = wasCancelled ? [] : Array(handlers.values)
        handlers.removeAll()
        lock.unlock()
        for handler in pending { handler() }
    }

    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    /// Registers a cancellation action, or runs it immediately if already cancelled.
    func register(_ action: @escaping () -> Void) -> Int? {
        lock.lock()
        if cancelled {
            lock.unlock()
            action()
            return nil
        }
        let id = nextID
        nextID += 1
        handlers[id] = action
        lock.unlock()
        return id
    }

    func unregister(_ id: Int?) {
        guard let id else { return }
        lock.lock()
        handlers.removeValue(forKey: id)
        lock.unlock()
    }
}

/// Reservations only: a request reserves its full size up front and is never refunded, so
/// the payload can never exceed `limit`, however requests end.
final class ByteBudget: @unchecked Sendable {
    private let lock = NSLock()
    private var reserved = 0
    private var cap: Int

    init(limit: Int) { cap = max(0, limit) }

    var limit: Int { lock.lock(); defer { lock.unlock() }; return cap }
    var used: Int { lock.lock(); defer { lock.unlock() }; return reserved }

    /// Raise the limit; never lowers it.
    func extend(to newLimit: Int) {
        lock.lock(); cap = max(cap, newLimit); lock.unlock()
    }

    /// Up to `want` bytes, or 0 if fewer than `minimum` remain. Never a size in `avoided`: more than that
    /// if the limit allows it, else less.
    func reserve(_ want: Int, minimum: Int, avoiding avoided: Range<Int> = 0..<0) -> Int {
        lock.lock(); defer { lock.unlock() }
        var grant = min(avoided.contains(want) ? avoided.upperBound : want, cap - reserved)
        if avoided.contains(grant) { grant = avoided.lowerBound - 1 }
        guard grant >= minimum, grant > 0 else { return 0 }
        reserved += grant
        return grant
    }
}

/// Cumulative bytes over monotonic time, with linear interpolation.
struct ThroughputMeter {
    static let resolution: TimeInterval = 0.05
    private(set) var total = 0
    private(set) var firstByteAt: TimeInterval?
    private(set) var lastByteAt: TimeInterval?
    /// Downloads: (time, bytes that had arrived by then), times increasing.
    private var points: [(t: TimeInterval, cum: Int)] = []
    /// Until this time, more arrivals go into the last point.
    private var lastPointEnds = -TimeInterval.infinity
    /// Uploads that the server has confirmed. The bytes count evenly over the time of their request.
    private var confirmed: [(from: TimeInterval, to: TimeInterval, bytes: Int)] = []
    /// When the upload requests started that it has not confirmed yet, by stream.
    private var open: [Int: TimeInterval] = [:]
    private var longestRequest: TimeInterval = 0

    /// Downloaded bytes arrived.
    mutating func add(_ bytes: Int, at t: TimeInterval) {
        guard bytes > 0, t.isFinite else { return }
        let at = max(t, lastByteAt ?? t)
        if firstByteAt == nil {
            firstByteAt = at
            points.append((at, 0))
        }
        total += bytes
        lastByteAt = at
        // Arrivals within `resolution` share one point, at the time of the last of them, so the
        // array stays small: ~20 points per second however many chunks arrive.
        if points.count > 1, at < lastPointEnds {
            points[points.count - 1] = (at, total)
        } else {
            points.append((at, total))
            lastPointEnds = at + Self.resolution
        }
    }

    mutating func beginUpload(_ stream: Int, at t: TimeInterval) { open[stream] = t }

    /// The server has received a whole request.
    mutating func confirmUpload(_ stream: Int, bytes: Int, at t: TimeInterval) {
        guard bytes > 0, let start = open.removeValue(forKey: stream) else { return }
        let end = max(t, start + 0.001)
        confirmed.append((start, end, bytes))
        longestRequest = max(longestRequest, end - start)
        total += bytes
        if firstByteAt == nil { firstByteAt = end }
        lastByteAt = max(end, lastByteAt ?? end)
    }

    /// A request failed. Its bytes never count.
    mutating func abandonUpload(_ stream: Int) { open[stream] = nil }

    /// The count is complete until this time: what an open upload request has moved is not known yet.
    /// A request is at most twice as large as the one before. So one that takes three times as long as
    /// any other hangs, and has probably moved nothing.
    func complete(at now: TimeInterval) -> TimeInterval {
        let patience = max(2, 3 * longestRequest)
        return open.values.filter { now - $0 < patience }.min() ?? now
    }

    /// Bytes moved by time `t`.
    func cumulative(at t: TimeInterval) -> Double {
        confirmed.reduce(arrived(by: t)) { sum, request in
            sum + Double(request.bytes) * min(1, max(0, (t - request.from) / (request.to - request.from)))
        }
    }

    /// Bytes downloaded by time `t`, interpolated between points.
    private func arrived(by t: TimeInterval) -> Double {
        guard let first = points.first else { return 0 }
        if t <= first.t { return 0 }
        guard let last = points.last, t < last.t else { return Double(points.last?.cum ?? 0) }
        var lo = 0, hi = points.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if points[mid].t <= t { lo = mid } else { hi = mid }
        }
        let a = points[lo], b = points[hi]
        let f = b.t > a.t ? (t - a.t) / (b.t - a.t) : 1
        return Double(a.cum) + f * Double(b.cum - a.cum)
    }

    /// When the cumulative count first reached `bytes`.
    func time(reaching bytes: Int) -> TimeInterval? {
        guard total >= bytes, var after = lastByteAt, var before = confirmed.map(\.from).min() ?? firstByteAt else { return nil }
        // The count never falls, so halving the time between finds it.
        for _ in 0..<40 {
            let middle = (before + after) / 2
            if cumulative(at: middle) < Double(bytes) { before = middle } else { after = middle }
        }
        return after
    }

    /// Bytes per second over [from, to].
    func rate(from: TimeInterval, to: TimeInterval) -> Double? {
        guard to > from else { return nil }
        let r = (cumulative(at: to) - cumulative(at: from)) / (to - from)
        return r.isFinite && r >= 0 ? r : nil
    }

    /// A stretch of the phase, and its bytes per second.
    typealias Stretch = (rate: Double, from: TimeInterval, to: TimeInterval)

    /// The stretch with half of the bytes that took the least time. Neither the ramp at the start nor a
    /// request that stalls at the end can spoil it.
    func fastestHalf() -> Stretch? {
        let half = total / 2
        return stride(from: 0, through: total - half, by: max(1, (total - half) / 20)).compactMap { skipped -> Stretch? in
            guard let from = time(reaching: skipped), let to = time(reaching: skipped + half), to - from >= 0.001 else { return nil }
            return (Double(half) / (to - from), from, to)
        }.max { $0.rate < $1.rate }
    }

    /// The stretch that counts for the result of a phase. `budgetSpentAt`: when the first connection found no
    /// budget left. From then on the connections drain.
    func measured(ended: TimeInterval, budgetSpentAt: TimeInterval?, warmup: TimeInterval, config: SpeedTestConfig) -> Stretch? {
        guard let first = firstByteAt, let last = lastByteAt else { return nil }
        let end = min(last, complete(at: ended), budgetSpentAt ?? .infinity)
        guard end - first >= config.shortPhase,
              // Start after warmup, but no later than the point where half of the bytes had arrived.
              let byHalf = time(reaching: Int(cumulative(at: end) * config.latestWarmupShare)) else { return fastestHalf() }
        let start = min(first + warmup, byHalf)
        return rate(from: start, to: end).map { ($0, start, end) } ?? fastestHalf()
    }

    /// The first half of the bytes in this stretch took longer than the second half, by more than `tolerance`.
    func isClimbing(in stretch: Stretch, tolerance: Double) -> Bool {
        let half = (cumulative(at: stretch.from) + cumulative(at: stretch.to)) / 2
        guard let middle = time(reaching: Int(half)) else { return true }
        return middle - stretch.from > (stretch.to - middle) * (1 + tolerance)
    }

    /// Four overlapping windows of `window` seconds, spanning the last 2 × `window` before `now`,
    /// all after `steadyFrom`, agree within `tolerance`.
    func isStable(now: TimeInterval, steadyFrom: TimeInterval, minSteady: TimeInterval, tolerance: Double,
                  window: TimeInterval = 1) -> Bool {
        guard now - steadyFrom >= max(minSteady, 2 * window) else { return false }
        let rates = [0.0, 1.0 / 3, 2.0 / 3, 1.0].compactMap { rate(from: now - ($0 + 1) * window, to: now - $0 * window) }
        guard rates.count == 4, let lo = rates.min(), let hi = rates.max(), lo > 0 else { return false }
        let mean = rates.reduce(0, +) / 4
        return (hi - lo) / mean <= tolerance
    }
}

/// Lets tests and other servers stand in for the network. Each transport is one connection.
protocol SpeedTransport: AnyObject {
    /// Blocks until done. Calls `onBytes` as payload moves. Throws on failure or after `cancel()`.
    func transfer(_ direction: SpeedDirection, size: Int, timeout: TimeInterval,
                  onBytes: @escaping (Int) -> Void) throws
    /// One small request's round trip in milliseconds, excluding server processing time.
    func probeLatency(timeout: TimeInterval) throws -> Double
    /// Aborts the current request and fails any later one; safe from any thread.
    func cancel()
    /// Releases the connection. The transport cannot be used afterwards.
    func close()
}

struct SpeedPhaseResult {
    var direction: SpeedDirection
    /// Payload bytes moved, including warmup.
    var bytes = 0
    var mbps: Double?
    /// Seconds of the measurement window.
    var seconds = 0.0
    var streams = 0
    var stable = false
    /// Budget ran out before the link showed its full rate: `mbps` is a lower bound.
    var budgetLimited = false
    var loadedLatencyMs: Double?
    var error: String?
    var elapsed = 0.0
}

enum SpeedTestStatus: String {
    case ok, partial, failed, cancelled
}

struct SpeedTestResult {
    var download: SpeedPhaseResult?
    var upload: SpeedPhaseResult?
    var idleLatencyMs: Double?
    /// The budget that applied: the normal one, or more if a fast phase extended it.
    var budgetBytes = SpeedTestConfig.standardBudget
    var bytesReserved = 0
    var lowData = false
    var cancelled = false
    var networkChanged = false
    var elapsed = 0.0

    var errors: [String: String] {
        var e: [String: String] = [:]
        for p in [download, upload].compactMap({ $0 }) { if let err = p.error { e[p.direction.rawValue] = err } }
        if networkChanged { e["network"] = SpeedTest.reason(SpeedTestError.networkChanged) }
        return e
    }

    var status: SpeedTestStatus {
        if networkChanged { return .failed }
        if download?.mbps == nil && upload?.mbps == nil { return cancelled ? .cancelled : .failed }
        return errors.isEmpty && download?.mbps != nil && upload?.mbps != nil ? .ok : .partial
    }

    var loadedLatencyMs: Double? {
        [download?.loadedLatencyMs, upload?.loadedLatencyMs].compactMap { $0 }.max()
    }

    var title: String { menuReadout.title }

    var menuReadout: MenuReadout {
        if networkChanged { return .detail(.result, "Test stopped — network changed") }
        if status == .cancelled { return .detail(.result, "Speed test cancelled") }
        let reason = [download, upload].compactMap { $0 }.compactMap { p in
            p.error.map { "\(p.direction.rawValue): \($0)" }
        }.joined(separator: "; ")
        if status == .failed {
            let text = "Test failed — \(reason.isEmpty ? "no data" : reason)"
            // Error strings may contain a direction prefix; this is explanatory detail, not a row type.
            return .detail(.result, text)
        }
        let rates = "\(Self.rate(download))↓ / \(Self.rate(upload))↑ Mbps"
        var latency = ""
        if let idle = idleLatencyMs {
            latency = " · \(Int(idle.rounded()))ms"
            if let loaded = loadedLatencyMs { latency += ", \(Int(loaded.rounded()))ms loaded" }
        }
        let heading = status == .ok ? "Last test" : "Partial test"
        let detail = status == .ok ? "\(rates)\(latency)" : "\(rates) (\(reason))"
        return MenuReadout(kind: .result, heading: heading, detail: detail, title: heading + ": " + detail)
    }

    /// Full breakdown for the diagnostic log and `--speedtest`.
    var detail: String {
        func phase(_ p: SpeedPhaseResult?, _ name: String) -> String {
            guard let p else { return "\(name): not run" }
            var s = "\(name): \(Self.rate(p)) Mbps"
            if p.mbps != nil { s += " over \(p.streams) connection\(p.streams == 1 ? "" : "s")" }
            s += String(format: ", %.1f MB in %.0fs", Double(p.bytes) / 1e6, p.elapsed)
            if p.budgetLimited { s += " (data limit reached before the full rate)" }
            if let l = p.loadedLatencyMs { s += ", latency \(Int(l.rounded()))ms under load" }
            if let e = p.error { s += " — \(e)" }
            return s
        }
        var lines = [phase(download, "Download"), phase(upload, "Upload")]
        if let idle = idleLatencyMs { lines.append("Idle latency: \(Int(idle.rounded()))ms") }
        lines.append(String(format: "Data used: up to %.1f of %.0f MB%@ · %@", Double(bytesReserved) / 1e6,
                            Double(budgetBytes) / 1e6, lowData ? " (Low Data Mode)" : "", Host.speedTest))
        return lines.joined(separator: "\n")
    }

    static func rate(_ p: SpeedPhaseResult?) -> String {
        guard let p, let mbps = p.mbps else { return "—" }
        let n = mbps < 10 ? String(format: "%.1f", mbps) : String(format: "%.0f", mbps)
        return p.budgetLimited ? "≥" + n : n
    }
}

enum SpeedProgress: Equatable {
    case latency
    case transfer(SpeedDirection, mbps: Double?)
}

enum SpeedTest {
    typealias Clock = () -> TimeInterval

    static func run(config: SpeedTestConfig, lowData: Bool = false,
                    makeTransport: @escaping () -> SpeedTransport,
                    control: SpeedTestControl = SpeedTestControl(),
                    isCurrentNetwork: () -> Bool = { true },
                    progress: (SpeedProgress) -> Void = { _ in },
                    now: @escaping Clock = BandwidthClock.now) -> SpeedTestResult {
        let started = now()
        var result = SpeedTestResult(budgetBytes: config.budgetBytes, lowData: lowData)
        let budget = ByteBudget(limit: config.maxBudgetBytes)
        var allowed = 0

        progress(.latency)
        result.idleLatencyMs = idleLatency(config: config, makeTransport: makeTransport, control: control,
                                           isCurrentNetwork: isCurrentNetwork)

        for direction in [SpeedDirection.download, .upload] {
            if control.isCancelled { result.cancelled = true; break }
            if !isCurrentNetwork() { result.networkChanged = true; break }
            let usedBefore = budget.used
            let cap = direction == .download ? config.downloadBudget : config.uploadBudget(downloadUsed: budget.used)
            let ceiling = direction == .download ? config.maxDownloadBudget : config.maxBudgetBytes - budget.used
            let phaseBudget = ByteBudget(limit: max(0, cap))
            progress(.transfer(direction, mbps: nil))
            var config = config
            if direction == .upload, let down = result.download?.mbps, down >= config.fastUploadAboveMbps {
                config.initialStreams = config.fastUploadStreams; config.maxStreams = config.fastUploadStreams
            }
            let phase = runPhase(direction, config: config, budget: phaseBudget, extendTo: max(0, ceiling),
                                 idleRTTms: result.idleLatencyMs,
                                 makeTransport: makeTransport, control: control,
                                 isCurrentNetwork: isCurrentNetwork,
                                 progress: { progress(.transfer(direction, mbps: $0)) }, now: now)
            _ = budget.reserve(phaseBudget.used, minimum: 0)
            allowed = max(allowed, usedBefore + phaseBudget.limit)
            if direction == .download { result.download = phase } else { result.upload = phase }
            if control.isCancelled { result.cancelled = true; break }
            if phase.error == reason(SpeedTestError.networkChanged) { break }
        }
        // A result that straddled a network change describes neither network.
        if !isCurrentNetwork() { result.networkChanged = true }
        result.bytesReserved = budget.used
        result.budgetBytes = max(config.budgetBytes, budget.used, min(allowed, config.maxBudgetBytes))
        result.elapsed = now() - started
        return result
    }

    /// Median of a few small round trips on a warmed-up connection; nil if none succeed.
    static func idleLatency(config: SpeedTestConfig, makeTransport: () -> SpeedTransport,
                            control: SpeedTestControl, isCurrentNetwork: () -> Bool = { true }) -> Double? {
        guard !control.isCancelled && isCurrentNetwork() else { return nil }
        let transport = makeTransport()
        let cancelToken = control.register { transport.cancel() }
        defer {
            control.unregister(cancelToken)
            transport.close()
        }
        guard !control.isCancelled && isCurrentNetwork() else { return nil }
        // The first request pays for DNS, TCP and TLS.
        _ = try? transport.probeLatency(timeout: config.latencyTimeout * 2)
        guard !control.isCancelled && isCurrentNetwork() else { return nil }
        var samples: [Double] = []
        for _ in 0..<config.idleLatencySamples where !control.isCancelled && isCurrentNetwork() {
            if let ms = try? transport.probeLatency(timeout: config.latencyTimeout) { samples.append(ms) }
        }
        return control.isCancelled ? nil : median(samples)
    }

    /// `extendTo`: the phase budget may grow to this, once, if the link is at least `config.fastLinkMbps`.
    static func runPhase(_ direction: SpeedDirection, config: SpeedTestConfig, budget: ByteBudget,
                         extendTo: Int? = nil, idleRTTms: Double?, makeTransport: @escaping () -> SpeedTransport,
                         control: SpeedTestControl, isCurrentNetwork: () -> Bool,
                         progress: (Double?) -> Void, now: @escaping Clock = BandwidthClock.now) -> SpeedPhaseResult {
        final class State: @unchecked Sendable {
            let lock = NSLock()
            var meter = ThroughputMeter()
            var stop = false
            var running = 0
            var started = 0
            var lastError: Error?
            /// How long each request took, without the first one of a connection, which waits for its setup too.
            var durations: [TimeInterval] = []
            var budgetExhausted = false
            /// When the first stream found the budget spent: from here, connections drain.
            var exhaustedAt: TimeInterval?
            var transports: [SpeedTransport] = []
            var loaded: [(at: TimeInterval, ms: Double)] = []
            var extended = false
        }
        let st = State()
        let workers = DispatchGroup()
        let rtt = max(0, idleRTTms ?? 50) / 1000
        let baseTarget = direction == .upload ? config.uploadRequestTarget : config.requestTarget
        let requestTarget = min(config.maxRequestTarget, max(baseTarget, 6 * rtt))
        let warmup = min(config.maxWarmup, max(config.warmup, 4 * rtt))
        let avoided = direction == .download ? config.refusedDownloads : 0..<0
        let began = now()
        var result = SpeedPhaseResult(direction: direction)

        /// The quickest request shows how long a connection waits for a round trip and the server. While the
        /// last ones do not take about five times as long, these waits hide the real rate.
        func areLongEnough(_ durations: [TimeInterval]) -> Bool {
            guard let quickest = durations.min(), let usual = median(durations.suffix(config.maxStreams)) else { return false }
            return usual >= min(5 * quickest, 0.8 * requestTarget)
        }

        func register(_ t: SpeedTransport) -> Bool {
            st.lock.lock(); defer { st.lock.unlock() }
            guard !st.stop else { return false }
            st.transports.append(t)
            return true
        }

        /// Called by a stream that found the budget spent: grow it once if this link is really fast.
        func tryExtend() -> Bool {
            let spentAt = now()
            st.lock.lock(); defer { st.lock.unlock() }
            // A gigabit link spends 20 MB in ~0.16s, so decide on whatever has arrived. The ramp and the
            // requests that are still open only make that rate too low, never too high. An upload over
            // Wi-Fi can reach the limit with half of its real rate, so a short time is enough too.
            guard !st.extended, let extendTo, extendTo > budget.limit, let first = st.meter.firstByteAt else { return false }
            let mbps = (st.meter.fastestHalf()?.rate ?? 0) * 8 / 1e6, lasted = spentAt - first
            guard mbps >= config.fastLinkMbps || lasted < config.shortPhase else { return false }
            st.extended = true
            budget.extend(to: extendTo)
            DiagLog.shared.info("speedtest", String(format: "%@ at %.0f Mbps after %.2fs: budget extended to %d MB",
                                                    direction.rawValue, mbps, lasted, extendTo / 1_000_000))
            return true
        }

        func startStream() {
            let transport = makeTransport()
            guard register(transport) else { transport.close(); return }
            st.lock.lock(); st.running += 1; st.started += 1; let stream = st.started; st.lock.unlock()
            workers.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { st.lock.lock(); st.running -= 1; st.lock.unlock(); workers.leave() }
                var failures = 0
                var size = config.initialRequest
                var connected = false
                while true {
                    st.lock.lock(); let stopping = st.stop; st.lock.unlock()
                    if stopping { return }
                    var granted = budget.reserve(size, minimum: config.minRequest, avoiding: avoided)
                    if granted == 0, tryExtend() {
                        granted = budget.reserve(size, minimum: config.minRequest, avoiding: avoided)
                    }
                    guard granted > 0 else {
                        st.lock.lock()
                        st.budgetExhausted = true
                        if st.exhaustedAt == nil { st.exhaustedAt = now() }
                        st.lock.unlock()
                        return
                    }
                    let start = now()
                    if direction == .upload { st.lock.lock(); st.meter.beginUpload(stream, at: start); st.lock.unlock() }
                    do {
                        try autoreleasepool {
                            try transport.transfer(direction, size: granted, timeout: config.requestTimeout) { n in
                                st.lock.lock(); defer { st.lock.unlock() }
                                if direction == .upload { st.meter.confirmUpload(stream, bytes: n, at: now()) } else { st.meter.add(n, at: now()) }
                            }
                        }
                        failures = 0
                        let took = now() - start
                        if connected { st.lock.lock(); st.durations.append(took); st.lock.unlock() }
                        connected = true
                        // Double each request until one takes `requestTarget`.
                        let fitting = Double(granted) * requestTarget / max(took, 0.001)
                        size = max(config.minRequest, Int(min(fitting, Double(2 * size), Double(config.maxRequest))))
                    } catch {
                        st.lock.lock()
                        let stopping = st.stop
                        // A request that the end of the phase cuts off stays open: the meter is complete up to its start.
                        if !stopping { st.lastError = error; st.meter.abandonUpload(stream) }
                        st.lock.unlock()
                        if stopping { return }
                        connected = false
                        failures += 1
                        DiagLog.shared.warn("speedtest", "\(direction.rawValue) request of \(granted)B failed: \(reason(error))")
                        if !isRetryable(error) || failures >= 3 { return }
                        Thread.sleep(forTimeInterval: 0.25 * Double(failures))
                    }
                }
            }
        }

        // Latency under load, on its own connection so it queues behind the link, not behind our requests.
        let latencyTransport = makeTransport()
        let latencyDone = DispatchGroup()
        let latencyStop = DispatchSemaphore(value: 0)
        if register(latencyTransport) {
            latencyDone.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { latencyDone.leave() }
                while true {
                    if latencyStop.wait(timeout: .now() + config.latencyProbeInterval) == .success { return }
                    st.lock.lock(); let stopping = st.stop; st.lock.unlock()
                    if stopping { return }
                    let at = now()
                    if let ms = try? latencyTransport.probeLatency(timeout: config.latencyTimeout) {
                        st.lock.lock(); st.loaded.append((at, ms)); st.lock.unlock()
                    }
                }
            }
        } else {
            latencyTransport.close()
        }

        for _ in 0..<max(1, min(config.initialStreams, config.maxStreams)) { startStream() }

        var steadyFrom: TimeInterval?
        var phaseError: Error?
        var parallel = config.initialStreams >= config.maxStreams
        while true {
            Thread.sleep(forTimeInterval: config.tick)
            let t = now()
            if control.isCancelled { phaseError = SpeedTestError.cancelled; break }
            if !isCurrentNetwork() { phaseError = SpeedTestError.networkChanged; break }
            st.lock.lock()
            let meter = st.meter, running = st.running, lastError = st.lastError
            let exhausted = st.budgetExhausted, exhaustedAt = st.exhaustedAt, durations = st.durations
            st.lock.unlock()

            guard let first = meter.firstByteAt else {
                if running == 0 { phaseError = lastError ?? SpeedTestError.stalled; break }
                if t - began >= config.stallTimeout { phaseError = SpeedTestError.stalled; break }
                continue
            }
            let byShare = meter.time(reaching: Int(Double(budget.limit) * config.latestWarmupShare))
            let from = min(first + warmup, byShare ?? .infinity)
            steadyFrom = from
            let complete = meter.complete(at: t)
            let liveRate = meter.rate(from: max(first, complete - 1), to: complete)
            progress(liveRate.map { $0 * 8 / 1e6 })

            if running == 0 {
                if !exhausted, let lastError { phaseError = lastError }
                break
            }
            if let last = meter.lastByteAt {
                // The budget is spent, and nothing moves any more: the last requests hang. The result does not need them.
                if exhausted {
                    if complete == t, t - last >= config.drainTimeout { break }
                    if config.drainTimeout > 0, let spent = exhaustedAt, t - max(last, spent) >= config.drainTimeout { break }
                    if t - last >= config.stallTimeout { break }
                } else if t - last >= config.stallTimeout {
                    phaseError = SpeedTestError.stalled; break
                }
            }
            if !parallel, t - first >= 1, let r = liveRate, r * 8 / 1e6 > config.parallelAboveMbps {
                parallel = true
                st.lock.lock(); let have = st.started; st.lock.unlock()
                for _ in have..<config.maxStreams { startStream() }
            }
            if areLongEnough(durations),
               meter.isStable(now: complete, steadyFrom: from, minSteady: config.minSteady, tolerance: config.stabilityTolerance) {
                result.stable = true
                break
            }
            if t - first >= config.maxPhase { break }
        }

        let ended = now()
        st.lock.lock(); st.stop = true; let transports = st.transports; st.lock.unlock()
        latencyStop.signal()
        transports.forEach { $0.cancel() }
        if workers.wait(timeout: .now() + 3) == .timedOut {
            DiagLog.shared.warn("speedtest", "\(direction.rawValue) connections did not stop within 3s")
        }
        _ = latencyDone.wait(timeout: .now() + config.latencyTimeout + 1)
        transports.forEach { $0.close() }

        st.lock.lock()
        let meter = st.meter, exhausted = st.budgetExhausted, streams = st.started
        let loaded = st.loaded, exhaustedAt = st.exhaustedAt, durations = st.durations
        st.lock.unlock()

        result.bytes = meter.total
        result.streams = streams
        result.elapsed = now() - began
        if let measured = meter.measured(ended: ended, budgetSpentAt: exhaustedAt, warmup: warmup, config: config), measured.rate > 0 {
            result.mbps = measured.rate * 8 / 1e6
            result.seconds = measured.to - measured.from
            // Out of budget before the rate settled: a lower bound if it was still climbing, or if requests
            // were still so short that it could not show.
            if exhausted, !result.stable {
                result.budgetLimited = !areLongEnough(durations) || meter.isClimbing(in: measured, tolerance: config.climbTolerance)
            }
        }
        let steadyLoaded = loaded.filter { $0.at >= (steadyFrom ?? 0) }.map(\.ms)
        result.loadedLatencyMs = median(steadyLoaded.isEmpty ? loaded.map(\.ms) : steadyLoaded)
        if let phaseError { result.error = reason(phaseError) }
        else if result.mbps == nil { result.error = reason(SpeedTestError.stalled) }
        return result
    }

    static func isRetryable(_ error: Error) -> Bool {
        if let error = error as? URLError {
            return [.timedOut, .networkConnectionLost, .cannotConnectToHost,
                    .cannotFindHost, .dnsLookupFailed].contains(error.code)
        }
        if case SpeedTestError.httpStatus(let status) = error { return [500, 502, 503, 504].contains(status) }
        return false
    }

    static func reason(_ error: Error) -> String {
        switch error {
        case SpeedTestError.budgetExceeded: return "data limit reached"
        case SpeedTestError.invalidResponse: return "unexpected server response"
        case SpeedTestError.networkChanged: return "network changed"
        case SpeedTestError.cancelled: return "cancelled"
        case SpeedTestError.stalled: return "no data received"
        case SpeedTestError.httpStatus(429): return "too many tests, try again later"
        case SpeedTestError.httpStatus(let status): return "server HTTP \(status)"
        case let error as URLError:
            switch error.code {
            case .timedOut: return "timed out"
            case .networkConnectionLost: return "connection interrupted"
            case .notConnectedToInternet: return "offline"
            case .cannotFindHost, .dnsLookupFailed: return "DNS lookup failed"
            case .cannotConnectToHost: return "server unreachable"
            case .secureConnectionFailed, .serverCertificateUntrusted: return "secure connection failed"
            case .cancelled: return "cancelled"
            default: return "network error \(error.code.rawValue)"
            }
        default: return error.localizedDescription
        }
    }
}
