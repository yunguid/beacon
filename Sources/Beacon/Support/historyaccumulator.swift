// Turns measurements into history points, and many history points into a few. Pure calculations:
// `HistoryStore` does the file work.

import Foundation

/// Collects measurements into buckets of one fixed length. Buckets start at whole multiples of
/// that length on the wall clock, so they line up again after a restart or sleep.
struct HistoryAccumulator {
    private let length: TimeInterval
    /// Start of the open bucket in Unix seconds.
    private var start: Double?
    private var average = HistoryAverage()

    init(config: HistoryStoreConfig = Configuration.historyStore) { length = config.bucketSeconds }

    /// Returns the bucket that this reading completes. A reading without a sample adds no value,
    /// but its time can still complete a bucket.
    mutating func add(_ reading: WiFiReading) -> HistoryPoint? {
        let rssi = reading.sample?.rssi.map(Double.init)
        return add(HistoryPoint(at: reading.at, seconds: 1, rssi: rssi, rssiMin: rssi,
                                noise: reading.sample?.noise.map(Double.init),
                                txRateMbps: reading.sample?.txRateMbps))
    }

    /// `loss` is 0 to 1 and `health` 0 to 100. nil means not measured.
    mutating func add(latencyMs: Double?, loss: Double?, health: Double?, at: Date) -> HistoryPoint? {
        add(HistoryPoint(at: at, seconds: 1, latencyMs: latencyMs, loss: loss, health: health))
    }

    /// Ends the open bucket early, for sleep and quit. The bucket keeps its full length, because a
    /// shorter one would look like a gap.
    mutating func finish() -> HistoryPoint? {
        defer { start = nil; average = HistoryAverage() }
        guard let start, !average.isEmpty else { return nil }
        return average.point(at: Date(timeIntervalSince1970: start), seconds: length)
    }

    private mutating func add(_ measurement: HistoryPoint) -> HistoryPoint? {
        let now = measurement.at.timeIntervalSince1970
        guard now.isFinite else { return nil }
        var completed: HistoryPoint?
        // Wi-Fi and probe results arrive separately, so one can come just after the other has
        // opened a new bucket. It counts there. An earlier time than that is a changed clock.
        if start.map({ now < $0 - length || now >= $0 + length }) ?? true {
            completed = finish()
            start = (now / length).rounded(.down) * length
        }
        average.add(measurement)
        return completed
    }
}

/// Averages history points by their length. A value that is nil has no weight, and the result is
/// nil where no point had a value.
struct HistoryAverage {
    private struct Mean {
        private var total = 0.0
        private var weight = 0.0

        mutating func add(_ value: Double?, _ seconds: Double) {
            guard let value, value.isFinite else { return }
            total += value * seconds
            weight += seconds
        }

        var value: Double? { weight > 0 ? total / weight : nil }
    }

    private var rssi = Mean(), noise = Mean(), txRate = Mean()
    private var latency = Mean(), loss = Mean(), health = Mean()
    private var rssiMin: Double?

    var isEmpty: Bool {
        rssiMin == nil && [rssi, noise, txRate, latency, loss, health].allSatisfy { $0.value == nil }
    }

    mutating func add(_ point: HistoryPoint) {
        rssi.add(point.rssi, point.seconds)
        noise.add(point.noise, point.seconds)
        txRate.add(point.txRateMbps, point.seconds)
        latency.add(point.latencyMs, point.seconds)
        loss.add(point.loss, point.seconds)
        health.add(point.health, point.seconds)
        if let low = point.rssiMin, low.isFinite { rssiMin = min(rssiMin ?? low, low) }
    }

    func point(at: Date, seconds: Double) -> HistoryPoint {
        HistoryPoint(at: at, seconds: seconds, rssi: rssi.value, rssiMin: rssiMin, noise: noise.value,
                     txRateMbps: txRate.value, latencyMs: latency.value, loss: loss.value, health: health.value)
    }
}

/// Fits a long range into a limited number of points.
///
/// Wide buckets alone would hide what a week view is for: a merged point would reach across a
/// pause, and an outage of a minute would vanish in the average of an hour. So a bucket is cut
/// where the measurements stop and at both ends of an outage, and a merged point describes only
/// time that was measured and alike.
enum HistoryMerge {
    /// A place where averaging would hide something, and how long that something lasted.
    private struct Cut {
        var index: Int
        var seconds: Double
    }

    /// Points that follow each other without a pause and are of one kind.
    private struct Run {
        var first: Int
        var start: Double
        var end: Double
        var isDown: Bool
        var hasWiFi: Bool
        var hasProbes: Bool
    }

    /// `points` are in time order and lie inside `range`.
    static func fit(_ points: [HistoryPoint], in range: DateInterval, limit: Int,
                    config: HistoryStoreConfig = Configuration.historyStore) -> [HistoryPoint] {
        guard points.count > limit, limit > 0 else { return limit > 0 ? points : [] }
        var cuts = cuts(in: points, config: config)
        while true {
            var edges: [Int] = []
            var inside: [Cut] = []
            // Cuts need points too, so the buckets get longer until everything fits.
            for share in [1, 0.75, 0.5, 0.25] {
                let length = bucketLength(atLeast: range.duration / (Double(limit) * share))
                // Buckets start at multiples of their length on the wall clock. That keeps the merged
                // points in place while the range moves on.
                let bucket = points.map { ($0.at.timeIntervalSince1970 / length).rounded(.down) }
                // A range rarely begins together with a bucket, so it can touch one more than fit. The
                // first one, which is incomplete, then joins the next.
                edges = Array(bucket.indices.dropFirst().filter { bucket[$0] != bucket[$0 - 1] }.suffix(limit - 1))
                let firstEdge = edges.first ?? points.count
                inside = cuts.filter { $0.index < firstEdge || bucket[$0.index] == bucket[$0.index - 1] }
                guard 1 + edges.count + inside.count <= limit else { continue }
                let starts = ([0] + edges + inside.map(\.index)).sorted()
                return zip(starts, starts.dropFirst() + [points.count]).map { merged(points[$0..<$1]) }
            }
            // Too many cuts for any length, so the short ones go, all of one length together. If some of
            // them stayed, the days that keep them would look worse than the others. What is left fits.
            let longest = inside.map(\.seconds).sorted(by: >)
            cuts.removeAll { $0.seconds <= longest[limit - 1 - edges.count] }
        }
    }

    /// Round lengths, so that a merged point covers 10:00 to 10:30 and not 10:07 to 10:37.
    private static func bucketLength(atLeast seconds: Double) -> Double {
        let day = 86_400.0
        let lengths: [Double] = [15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 10_800, 21_600, 43_200]
        return lengths.first { $0 >= seconds } ?? (seconds / day).rounded(.up) * day
    }

    /// Merges points with the same start. A clock that was set back fills the same buckets again,
    /// and a short sleep can split one bucket into two points.
    static func joinRepeated(_ points: [HistoryPoint]) -> [HistoryPoint] {
        let starts = points.indices.filter { $0 == 0 || points[$0].at != points[$0 - 1].at }
        guard starts.count < points.count else { return points }
        return zip(starts, starts.dropFirst() + [points.count]).map { merged(points[$0..<$1]) }
    }

    private static func merged(_ points: ArraySlice<HistoryPoint>) -> HistoryPoint {
        let first = points[points.startIndex]
        guard points.count > 1 else { return first }
        var average = HistoryAverage()
        var end = first.at
        for point in points {
            average.add(point)
            end = max(end, point.at.addingTimeInterval(point.seconds))
        }
        return average.point(at: first.at, seconds: end.timeIntervalSince(first.at))
    }

    private static func cuts(in points: [HistoryPoint], config: HistoryStoreConfig) -> [Cut] {
        // Less than half a bucket is a clock correction, not a pause.
        let tolerance = config.bucketSeconds / 2
        var runs: [Run] = []
        for (index, point) in points.enumerated() {
            let start = point.at.timeIntervalSince1970
            let next = Run(first: index, start: start, end: start + point.seconds,
                           isDown: point.health.map { $0 < config.outageHealth } ?? ((point.loss ?? 0) > 0.5),
                           hasWiFi: point.rssi != nil,
                           hasProbes: point.latencyMs != nil || point.loss != nil || point.health != nil)
            if let last = runs.last, next.start - last.end <= tolerance, next.isDown == last.isDown,
               next.hasWiFi == last.hasWiFi, next.hasProbes == last.hasProbes {
                runs[runs.count - 1].end = max(last.end, next.end)
            } else {
                runs.append(next)
            }
        }
        return zip(runs, runs.dropFirst()).compactMap { before, after in
            let pause = after.start - before.end
            if pause > tolerance { return Cut(index: after.first, seconds: pause) }
            let shorter = min(before.end - before.start, after.end - after.start)
            // Probes need some seconds after each wake. A pause that short in one kind of value
            // is not worth a cut.
            if before.isDown == after.isDown, shorter < config.shortestValueGap { return nil }
            return Cut(index: after.first, seconds: shorter)
        }
    }
}
