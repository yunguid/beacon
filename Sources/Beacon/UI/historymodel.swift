// Everything the history window decides: what it reads and how often, where a line breaks, what
// counts as an outage, and all numbers and texts. Foundation only, so that tests cover it.
// historywindow.swift draws the result.
//
// Time without a measurement is neither online nor offline. The Mac sleeps and the app restarts,
// so every share is a share of the measured time.

import Foundation

// MARK: - Ranges

enum HistoryRange: CaseIterable, Identifiable, Sendable {
    case hour, day, week

    var id: Self { self }

    var title: String {
        switch self {
        case .hour: return "Last hour"
        case .day: return "Last day"
        case .week: return "Last week"
        }
    }
}

/// Reading and drawing limits of the history window. Durations are seconds.
struct HistoryWindowConfig: Equatable, Sendable {
    struct Reading: Equatable, Sendable {
        var length: TimeInterval
        /// At the first window size, each point has two to three screen points of width.
        var maxPoints: Int
        /// Pause between two reads while the window can be seen. The picture moves by less than
        /// 1% of its width in that time.
        var refresh: TimeInterval
    }

    var hour = Reading(length: 3600, maxPoints: 240, refresh: 30)
    var day = Reading(length: 86_400, maxPoints: 400, refresh: 120)
    var week = Reading(length: 604_800, maxPoints: 500, refresh: 600)
    /// A failed read is tried again after this long, even if the range refreshes less often.
    var retryAfter: TimeInterval = 30
    /// A line breaks where more than this share of a usual bucket is missing.
    var longestCrack = 0.5
    /// Time that may be missing at either end of a range, because the newest readings are not
    /// stored yet and a bucket rarely begins exactly with the range. It is also the time that
    /// readings may take to show an outage.
    var edgeAllowance: TimeInterval = 60
    /// How far back to look for the start of an outage that was going on when the range began.
    var outageLookback: TimeInterval = 30 * 86_400
    /// Below this average health, a bucket can belong to the first minute of an outage. It is not 0
    /// yet, because the bucket also holds good time and the score takes a while to fall.
    var outageHealth = 50.0
    /// Smallest share of the range that is drawn, about three screen points. A short outage would
    /// otherwise vanish from the week, and many roams would put several rules on one place.
    var smallestMark = 0.004
    /// The pointer picks the nearest bucket within this share of the range.
    var pointerReach = 0.008
    var listedEvents = 20

    subscript(range: HistoryRange) -> Reading {
        switch range {
        case .hour: return hour
        case .day: return day
        case .week: return week
        }
    }
}

extension Configuration {
    /// Ranges, refresh intervals and drawing limits of the history window.
    static let historyWindow = HistoryWindowConfig()
}

// MARK: - Model

/// One range, ready to draw.
struct HistoryModel: Equatable, Sendable {
    /// What one chart shows.
    enum Kind: CaseIterable, Sendable { case signal, latency, loss }

    struct Metric: Equatable, Identifiable, Sendable {
        let kind: Kind
        let lines: [Line]
        /// Values at the lower and the upper edge of the chart.
        let domain: ClosedRange<Double>
        /// Values that get a grid line and a number.
        let marks: [Double]
        /// Named lower limits of the signal ratings. Empty in the other charts.
        let limits: [Limit]
        /// Why the chart is empty. nil when it has lines.
        let note: String?

        var id: Kind { kind }

        /// Height in the chart, from 0 at the lower edge to 1 at the upper edge.
        func position(of value: Double) -> Double {
            (value - domain.lowerBound) / (domain.upperBound - domain.lowerBound)
        }
    }

    /// Readings without a gap between them.
    struct Line: Equatable, Identifiable, Sendable {
        struct Vertex: Equatable, Identifiable, Sendable {
            /// Unique in the whole chart. Swift Charts on macOS 27 loses lines whose points share one.
            let id: Int
            let at: Date
            let value: Double
            /// Weakest reading of the bucket. The same as `value` where only the average is known.
            let low: Double
        }

        let id: Int
        let vertices: [Vertex]
    }

    struct Limit: Equatable, Identifiable, Sendable {
        let value: Double
        let label: String

        var id: Double { value }
    }

    struct Tick: Equatable, Identifiable, Sendable {
        let at: Date
        let label: String

        var id: Date { at }
    }

    struct Outage: Equatable, Sendable {
        /// nil when it began before the events that could be read.
        let start: Date?
        /// nil while it lasts, and when its end was never recorded.
        let end: Date?
        let location: FaultLocation?
        let isGoing: Bool
        /// The measured time of it in the range. A Mac that sleeps in an outage leaves a hole.
        let parts: [DateInterval]
    }

    struct Marker: Equatable, Identifiable, Sendable {
        enum Kind: Equatable, Sendable { case roam, networkChange }

        let id: Int
        let at: Date
        let kind: Kind
    }

    struct Summary: Equatable, Sendable {
        /// Seconds for which it is known whether the internet worked.
        let measured: TimeInterval
        /// The share of the range that this covers, from 0 to 1.
        let measuredShare: Double
        /// Seconds of all outages together, without the time that was not measured.
        let offline: TimeInterval
        let outages: Int
        let roams: Int
        let medianLatencyMs: Double?
        let weakestSignal: Double?

        /// nil when nothing was measured, which is neither 0 nor 1.
        var onlineShare: Double? { measured > 0 ? max(0, 1 - offline / measured) : nil }
    }

    /// One number of the summary as text.
    struct Tile: Equatable, Identifiable, Sendable {
        let title: String
        let value: String
        let detail: String

        var id: String { title }
    }

    struct Row: Equatable, Identifiable, Sendable {
        enum Kind: Equatable, Sendable { case outage, roam, networkChange }

        let id: Int
        let kind: Kind
        let time: String
        let title: String
        let detail: String
    }

    /// What all charts show for one moment.
    struct Readout: Equatable, Sendable {
        /// Where the rule stands: in the middle of the nearest bucket, or at the pointer if
        /// nothing was measured there.
        let at: Date
        let time: String
        let isOutage: Bool
        /// nil when nothing was measured then.
        let point: HistoryPoint?

        func text(_ kind: Kind) -> String {
            [time, isOutage ? "Outage" : nil, point.map(kind.text) ?? HistoryText.notMeasured]
                .compactMap { $0 }.joined(separator: " · ")
        }
    }

    let range: HistoryRange
    /// The shared time axis. It ends at the moment of the read.
    let interval: DateInterval
    let metrics: [Metric]
    let ticks: [Tick]
    let outages: [Outage]
    /// The measured time of all outages, each at least as wide as the smallest mark.
    let shades: [DateInterval]
    let markers: [Marker]
    let summary: Summary
    let tiles: [Tile]
    /// Newest first.
    let rows: [Row]
    /// Events of the range that did not fit into `rows`.
    let unlistedEvents: Int

    private let buckets: [Bucket]
    private let offline: [DateInterval]
    private let clock: HistoryClock
    private let pointerReach: TimeInterval

    /// True when the range has neither a reading nor an event.
    var isEmpty: Bool { buckets.isEmpty && rows.isEmpty }

    /// `events` may begin before the range, so that an outage has its real start.
    init(range: HistoryRange, interval: DateInterval, points: [HistoryPoint], events: [HistoryEvent],
         config: HistoryWindowConfig = Configuration.historyWindow,
         quality: SignalQualityConfig = Configuration.signal,
         calendar: Calendar = .current, locale: Locale = .current) {
        self.range = range
        self.interval = interval
        clock = HistoryClock(now: interval.end, calendar: calendar, locale: locale)
        pointerReach = interval.duration * config.pointerReach
        ticks = clock.ticks(in: interval, for: range)

        let buckets = Self.buckets(points, in: interval)
        self.buckets = buckets
        let crack = config.longestCrack * (median(buckets.map(\.span.duration)) ?? 0)
        metrics = Kind.allCases.map { Metric($0, buckets, crack: crack, quality: quality) }

        let probed = buckets.filter(\.point.isProbed)
        outages = Self.outages(events, probed, in: interval, config)
        offline = outages.flatMap(\.parts).merged()
        let smallest = interval.duration * config.smallestMark
        shades = offline.map { $0.widened(to: smallest, in: interval) }.merged()

        let current = events.filter { interval.contains($0.at) }
        markers = Self.markers(current, apart: smallest)
        summary = Self.summary(buckets, (probed.map(\.span) + offline).merged(), offline: offline.seconds,
                               outages: outages.count, events: current, in: interval,
                               allowance: config.edgeAllowance)
        let noLatency = metrics.first { $0.kind == .latency }?.note ?? HistoryText.notMeasured
        tiles = summary.tiles(quality, noLatency: noLatency)
        (rows, unlistedEvents) = Self.rows(outages, current, in: interval, limit: config.listedEvents, clock)
    }

    /// Place on the time axis, from 0 at the left edge to 1 at the right edge.
    func position(of time: Date) -> Double {
        guard interval.duration > 0 else { return 0 }
        return time.timeIntervalSince(interval.start) / interval.duration
    }

    /// `position` is the pointer's place on the time axis. A gap has no value to show, so none is
    /// borrowed from a bucket that is not close to the pointer.
    func readout(at position: Double) -> Readout {
        let time = interval.start.addingTimeInterval(min(max(position, 0), 1) * interval.duration)
        let nearest = buckets.min { $0.distance(to: time) < $1.distance(to: time) }
        let bucket = nearest.flatMap { $0.distance(to: time) <= pointerReach ? $0 : nil }
        let span = bucket?.span ?? DateInterval(start: time, duration: 0)
        return Readout(at: span.start.addingTimeInterval(span.duration / 2), time: clock.period(span),
                       isOutage: offline.contains { $0.start < span.end && $0.end > span.start },
                       point: bucket?.point)
    }

    /// Reads one range that ends now. This does file work: call it off the main thread.
    static func read(_ range: HistoryRange, from history: any HistoryReading, now: Date,
                     config: HistoryWindowConfig = Configuration.historyWindow) throws -> HistoryModel {
        let interval = DateInterval(start: now.addingTimeInterval(-config[range].length), end: now)
        let points = try history.points(in: interval, maxPoints: config[range].maxPoints)
        var events = try history.events(in: interval)
        if let start = try earlierStart(buckets(points, in: interval), events, in: interval, from: history,
                                        maxPoints: config[range].maxPoints, config) {
            events.insert(start, at: 0)
        }
        return HistoryModel(range: range, interval: interval, points: points, events: events, config: config)
    }

    /// The start of an outage that was going on when the range began. It costs more reads, so it is
    /// looked for only if the range begins with bad readings or if its first outage event is an end.
    private static func earlierStart(_ buckets: [Bucket], _ events: [HistoryEvent], in interval: DateInterval,
                                     from history: any HistoryReading, maxPoints: Int,
                                     _ config: HistoryWindowConfig) throws -> HistoryEvent? {
        let hasEnd = events.first(where: \.isAboutOutage)?.isEndOfOutage ?? false
        guard hasEnd || buckets.lastSign(ofOutageAt: interval.start, before: interval.end, config) != nil else { return nil }
        let earlier = DateInterval(start: interval.start.addingTimeInterval(-config.outageLookback), end: interval.start)
        guard let last = try history.events(in: earlier).last(where: \.isAboutOutage), !last.isEndOfOutage else { return nil }
        guard !hasEnd, let since = DateInterval.between(last.at, interval.start) else { return last }
        // Its end may have been missed, for example because the app was closed.
        let points = try history.points(in: since, maxPoints: maxPoints)
        return Self.buckets(points, in: since).contains { $0.sign(ofOutageAt: last.at, config) == .over } ? nil : last
    }
}

private extension HistoryEvent {
    var isAboutOutage: Bool {
        switch self {
        case .outageStarted, .outageEnded: return true
        case .roam, .networkChanged: return false
        }
    }

    var isEndOfOutage: Bool { if case .outageEnded = self { return true } else { return false } }
}

// MARK: - Buckets

/// A stored point, cut to the range.
private struct Bucket: Equatable, Sendable {
    /// What a reading says about an outage that has no recorded end.
    enum Sign { case down, over, unclear }

    let point: HistoryPoint
    let span: DateInterval

    func distance(to time: Date) -> TimeInterval {
        max(0, span.start.timeIntervalSince(time), time.timeIntervalSince(span.end))
    }

    /// Once an outage is confirmed, health is 0. Pings can still answer then, for example when only
    /// names are not resolved. Any other health is a poor or a good connection that came later.
    func sign(ofOutageAt start: Date, _ config: HistoryWindowConfig) -> Sign {
        guard point.isProbed else { return .unclear }
        if point.gotNoReply || point.health == 0 { return .down }
        if span.start.timeIntervalSince(start) > config.edgeAllowance { return .over }
        return point.health ?? 100 < config.outageHealth ? .down : .unclear
    }
}

private extension HistoryPoint {
    /// Wi-Fi values alone do not tell whether the internet worked.
    var isProbed: Bool { health != nil || latencyMs != nil || loss != nil }

    var gotNoReply: Bool { latencyMs == nil && loss ?? 0 > 0 }
}

private extension [Bucket] {
    /// The last reading of an outage that began at `start` and has no recorded end. nil if no
    /// reading shows it.
    func lastSign(ofOutageAt start: Date, before limit: Date, _ config: HistoryWindowConfig) -> Bucket? {
        prefix { $0.span.start < limit && $0.sign(ofOutageAt: start, config) != .over }
            .last { $0.sign(ofOutageAt: start, config) == .down }
    }
}

private extension HistoryModel {
    /// In order and without overlaps, which a clock that was set back can cause. A point without
    /// any value leaves a gap.
    static func buckets(_ points: [HistoryPoint], in interval: DateInterval) -> [Bucket] {
        var end = interval.start
        return points.compactMap { point in
            guard point.isProbed || point.rssi != nil,
                  let span = DateInterval.between(max(point.at, end),
                                                  min(point.at.addingTimeInterval(point.seconds), interval.end))
            else { return nil }
            end = span.end
            return Bucket(point: point, span: span)
        }
    }
}

private extension DateInterval {
    /// nil where `DateInterval(start:end:)` would stop the app, because a clock change has put the
    /// end before the start.
    static func between(_ start: Date, _ end: Date) -> DateInterval? {
        end > start ? DateInterval(start: start, end: end) : nil
    }

    func widened(to smallest: TimeInterval, in interval: DateInterval) -> DateInterval {
        guard duration < smallest else { return self }
        let latest = interval.end.addingTimeInterval(-smallest)
        let centered = start.addingTimeInterval((duration - smallest) / 2)
        return DateInterval(start: max(interval.start, min(centered, latest)), duration: smallest)
    }
}

private extension [DateInterval] {
    var seconds: TimeInterval { reduce(0) { $0 + $1.duration } }

    /// In order and without overlaps. A crack of less than a second is only rounding.
    func merged() -> [DateInterval] {
        sorted { $0.start < $1.start }.reduce(into: []) { result, span in
            if let last = result.last, span.start.timeIntervalSince(last.end) < 1 {
                result[result.count - 1] = DateInterval(start: last.start, end: Swift.max(last.end, span.end))
            } else {
                result.append(span)
            }
        }
    }

    func cut(from start: Date, to end: Date) -> [DateInterval] {
        compactMap { .between(Swift.max($0.start, start), Swift.min($0.end, end)) }
    }
}

// MARK: - Lines and axes

private extension HistoryModel.Metric {
    init(_ kind: HistoryModel.Kind, _ buckets: [Bucket], crack: TimeInterval, quality: SignalQualityConfig) {
        self.kind = kind
        lines = Self.lines(buckets, crack: crack, kind.reading)
        let gotNoReply = kind == .latency && buckets.contains(where: \.point.gotNoReply)
        note = !lines.isEmpty ? nil : gotNoReply ? HistoryText.noReply : HistoryText.notMeasured
        let lowest = lines.flatMap(\.vertices).map(\.low).min()
        let highest = lines.flatMap(\.vertices).map(\.value).max()
        switch kind {
        case .signal:
            limits = [(quality.excellentRSSI, SignalQuality.excellent), (quality.goodRSSI, .good),
                      (quality.fairRSSI, .fair)].map { .init(value: Double($0), label: $1.label) }
            // Usual indoor values fit into the fixed part, so the chart does not rescale each time.
            let low = min(-90, ((lowest ?? 0) / 10).rounded(.down) * 10)
            let high = max(-40, ((highest ?? -100) / 10).rounded(.up) * 10)
            domain = low...high
            marks = [low, high]
        case .latency:
            limits = []
            // At least 50 ms, so that small changes of a fast link stay small.
            let needed = max(50, (highest ?? 0) * 1.05)
            let power = pow(10, log10(needed).rounded(.down))
            let top = ([1, 1.5, 2, 3, 4, 5, 6, 8].first { $0 * power >= needed } ?? 10) * power
            domain = 0...top
            marks = [0, top / 2, top]
        case .loss:
            limits = []
            // At least 10%, so that one lost ping does not fill the chart.
            let top = [10, 20, 40, 60, 80].first { $0 >= highest ?? 0 } ?? 100
            domain = 0...top
            marks = [0, top / 2, top]
        }
    }

    /// A bucket is level, and the line crosses to its neighbor over half of the shorter one. Equal
    /// buckets give a plain line from middle to middle. A short outage beside long buckets stays
    /// as narrow as it was, and a single bucket is a short level line.
    static func lines(_ buckets: [Bucket], crack: TimeInterval,
                      _ reading: (HistoryPoint) -> (value: Double, low: Double)?) -> [HistoryModel.Line] {
        var runs: [[(span: DateInterval, value: Double, low: Double)]] = []
        var end: Date?
        for bucket in buckets {
            guard let (value, low) = reading(bucket.point) else { end = nil; continue }
            if end.map({ bucket.span.start.timeIntervalSince($0) > crack }) ?? true { runs.append([]) }
            runs[runs.count - 1].append((bucket.span, value, low))
            end = bucket.span.end
        }
        var id = 0
        return runs.enumerated().map { number, run in
            var vertices: [HistoryModel.Line.Vertex] = []
            for (index, item) in run.enumerated() {
                func add(_ at: Date) {
                    vertices.append(.init(id: id, at: at, value: item.value, low: item.low))
                    id += 1
                }
                let length = item.span.duration
                let rise = index > 0 ? min(length, run[index - 1].span.duration) / 2 : 0
                let fall = index + 1 < run.count ? min(length, run[index + 1].span.duration) / 2 : 0
                add(item.span.start.addingTimeInterval(rise))
                if rise + fall < length { add(item.span.end.addingTimeInterval(-fall)) }
            }
            return HistoryModel.Line(id: number, vertices: vertices)
        }
    }
}

private extension HistoryModel {
    /// Rules that are closer than the smallest mark look like one, so only the first is drawn.
    static func markers(_ events: [HistoryEvent], apart: TimeInterval) -> [Marker] {
        var last: [Marker.Kind: Date] = [:]
        return events.enumerated().compactMap { index, event in
            let kind: Marker.Kind
            switch event {
            case .roam: kind = .roam
            case .networkChanged: kind = .networkChange
            case .outageStarted, .outageEnded: return nil
            }
            if let previous = last[kind], event.at.timeIntervalSince(previous) < apart { return nil }
            last[kind] = event.at
            return Marker(id: index, at: event.at, kind: kind)
        }
    }
}

// MARK: - Outages

private extension HistoryModel {
    static func outages(_ events: [HistoryEvent], _ probed: [Bucket], in interval: DateInterval,
                        _ config: HistoryWindowConfig) -> [Outage] {
        typealias Open = (start: Date?, location: FaultLocation?)
        let measured = probed.map(\.span).merged()
        var outages: [Outage] = []

        /// Follows an outage without an end until something worked again, the next one began or the
        /// range ends. The app may have been closed when it ended. The newest readings are not
        /// stored yet, so a short time without any at the end belongs to it.
        func follow(_ outage: Open, to limit: Date) -> (parts: [DateInterval], lasts: Bool) {
            let start = max(outage.start ?? interval.start, interval.start)
            let after = probed.filter { $0.span.end > start && $0.span.start < limit }
            let down = after.lastSign(ofOutageAt: outage.start ?? start, before: limit, config)
            let end = min(down?.span.end ?? start, limit)
            let lasts = (down == nil || down == after.last) && limit.timeIntervalSince(end) <= config.edgeAllowance
            let parts = measured.cut(from: start, to: end) + [lasts ? .between(end, limit) : nil].compactMap { $0 }
            return (parts.merged(), lasts)
        }

        func add(_ outage: Open, parts: [DateInterval], isGoing: Bool = false) {
            guard !parts.isEmpty || outage.start.map({ $0 >= interval.start }) ?? false else { return }
            outages.append(Outage(start: outage.start, end: nil, location: outage.location, isGoing: isGoing, parts: parts))
        }

        // An end without a start: the outage began before the events that could be read.
        var open: Open? = events.first(where: \.isAboutOutage)?.isEndOfOutage == true ? (nil, nil) : nil
        for event in events {
            switch event {
            case .outageStarted(let at, let location):
                // Before the range there are no points to compare with, so the latest start counts.
                if let current = open, at > interval.start {
                    let (parts, lasts) = follow(current, to: at)
                    let start = max(current.start ?? interval.start, interval.start)
                    // The app was opened again, and nearly all the time in between was down.
                    if lasts, at.timeIntervalSince(start) - parts.seconds <= config.edgeAllowance {
                        open = (current.start, location)
                        continue
                    }
                    add(current, parts: parts)
                }
                open = (at, location)
            case .outageEnded(let at):
                if let (start, location) = open, at > interval.start {
                    outages.append(Outage(start: start, end: at, location: location, isGoing: false,
                                          parts: measured.cut(from: start ?? interval.start, to: at)))
                }
                open = nil
            case .roam, .networkChanged:
                continue
            }
        }
        if let open {
            let (parts, lasts) = follow(open, to: interval.end)
            add(open, parts: parts, isGoing: lasts)
        }
        return outages
    }
}

// MARK: - Summary and list

private extension HistoryModel {
    static func summary(_ buckets: [Bucket], _ measured: [DateInterval], offline: TimeInterval, outages: Int,
                        events: [HistoryEvent], in interval: DateInterval, allowance: TimeInterval) -> Summary {
        var measurable = interval.duration
        if let first = measured.first, let last = measured.last {
            let edges = [first.start.timeIntervalSince(interval.start), interval.end.timeIntervalSince(last.end)]
            measurable -= edges.filter { $0 <= allowance }.reduce(0, +)
        }
        // Buckets differ in length, so each latency counts for as long as it was measured.
        let latencies = buckets.compactMap { bucket in bucket.point.latencyMs.map { ($0, bucket.span.duration) } }
            .sorted { $0.0 < $1.0 }
        var rest = latencies.reduce(0) { $0 + $1.1 } / 2
        let middle = latencies.first { rest -= $0.1; return rest <= 0 }
        let measuredShare = measurable > 0 ? min(1, measured.seconds / measurable) : 0
        return Summary(
            measured: measured.seconds, measuredShare: measuredShare, offline: offline,
            outages: outages, roams: events.filter { if case .roam = $0 { return true } else { return false } }.count,
            medianLatencyMs: middle?.0,
            weakestSignal: buckets.compactMap { Kind.signal.reading($0.point)?.low }.min())
    }

    /// The newest events, newest first, and the number of the others.
    static func rows(_ outages: [Outage], _ events: [HistoryEvent], in interval: DateInterval, limit: Int,
                     _ clock: HistoryClock) -> ([Row], Int) {
        // An outage that still goes on comes first. Texts are made only for what is listed.
        var entries: [(at: Date, row: (Int) -> Row)] = outages.map { outage in
            (outage.isGoing ? interval.end : outage.start ?? interval.start, { id in
                Row(id: id, kind: .outage,
                    time: outage.start.map { clock.moment($0) } ?? "Before \(clock.moment(interval.start))",
                    title: outage.title, detail: outage.detail(in: interval, clock))
            })
        }
        for event in events {
            switch event {
            case .roam(let roam):
                entries.append((roam.at, { id in
                    Row(id: id, kind: .roam, time: clock.moment(roam.at), title: "Roam on \(roam.ssid)", detail: roam.detail)
                }))
            case .networkChanged(let at, let name):
                entries.append((at, { id in
                    Row(id: id, kind: .networkChange, time: clock.moment(at),
                        title: name.map { "Network changed to \($0)" } ?? "Network changed", detail: "")
                }))
            case .outageStarted, .outageEnded:
                continue
            }
        }
        let listed = entries.sorted { $0.at > $1.at }.prefix(limit)
        return (listed.enumerated().map { $1.row($0) }, entries.count - listed.count)
    }
}

private extension HistoryModel.Outage {
    var title: String {
        switch location {
        case .wifi: return "Outage: Wi-Fi"
        case .router: return "Outage: router"
        case .internet: return "Outage: internet"
        case .dns: return "Outage: DNS"
        case .loginPage: return "Outage: login page"
        case .offline: return "Outage: no network"
        case .none?, .unknown, nil: return "Outage"
        }
    }

    func detail(in interval: DateInterval, _ clock: HistoryClock) -> String {
        // The start stands in the same row, so its date is not repeated.
        let state = end.map { "Until \(clock.moment($0, near: start))" } ?? (isGoing ? "Still going" : "End not recorded")
        // Before the range nothing was read, so a length would be too short.
        guard let start, start >= interval.start, parts.seconds >= 1 else { return state }
        let known = end ?? (isGoing ? interval.end : nil)
        let isWhole = known.map { $0.timeIntervalSince(start) - parts.seconds < 1 } ?? false
        return state + " · " + HistoryText.duration(parts.seconds) + (isWhole ? "" : " measured")
    }
}

private extension RoamEvent {
    var detail: String {
        var details: [String] = []
        if let fromChannel, let toChannel { details.append("Channel \(fromChannel) to \(toChannel)") }
        if let rssiBefore, let rssiAfter { details.append("\(rssiBefore) to \(rssiAfter) dBm") }
        return details.joined(separator: " · ")
    }
}

// MARK: - Layout

/// Where the charts stand, in screen points. All use the same columns, so that their time axes
/// line up and one pointer serves all of them.
struct HistoryLayout: Equatable, Sendable {
    /// Left of the charts, for the numbers of the axis.
    var numbers = 36.0
    /// Right of the charts, for the names of the signal limits.
    var names = 72.0
    var gap = 6.0

    /// The pointer's place on the time axis, from 0 to 1. nil when it is beside the charts.
    func place(ofX x: Double, inWidth width: Double) -> Double? {
        let plotWidth = width - numbers - names - 2 * gap
        guard plotWidth > 0 else { return nil }
        let place = (x - numbers - gap) / plotWidth
        return (0...1).contains(place) ? place : nil
    }

    /// The three charts share what the rest leaves of the page. A small window scrolls instead
    /// of flattening them.
    func chartHeight(inPage height: Double) -> Double { min(max((height - 330) / 3, 90), 240) }
}

// MARK: - Text

extension HistoryModel.Kind {
    /// With the unit, so that VoiceOver says it too.
    var title: String {
        switch self {
        case .signal: return "Signal (dBm)"
        case .latency: return "Latency (ms)"
        case .loss: return "Packet loss (%)"
        }
    }

    /// The value to draw, and the weakest one that stands behind it.
    fileprivate func reading(_ point: HistoryPoint) -> (value: Double, low: Double)? {
        switch self {
        case .signal: return point.rssi.map { ($0, min($0, point.rssiMin ?? $0)) }
        case .latency: return point.latencyMs.map { ($0, $0) }
        case .loss: return point.loss.map { ($0 * 100, $0 * 100) }
        }
    }

    fileprivate func text(_ point: HistoryPoint) -> String {
        switch self {
        case .signal:
            guard let (value, low) = reading(point) else { return HistoryText.notMeasured }
            let text = HistoryText.signal(value)
            return low.rounded() < value.rounded() ? text + ", lowest \(HistoryText.signal(low))" : text
        case .latency:
            if let latencyMs = point.latencyMs { return HistoryText.latency(latencyMs) }
            return point.gotNoReply ? HistoryText.noReply : HistoryText.notMeasured
        case .loss:
            return point.loss.map(HistoryText.percent) ?? HistoryText.notMeasured
        }
    }
}

extension HistoryModel.Summary {
    var coverage: String {
        guard measured > 0 else { return "The internet connection was not measured in this time." }
        let share = HistoryText.percent(measuredShare)
        return share == "100%" ? "Measured for the whole time."
            : "Measured for \(share) of the time. Gaps count as neither online nor offline."
    }

    fileprivate func tiles(_ quality: SignalQualityConfig, noLatency: String) -> [HistoryModel.Tile] {
        let signal = weakestSignal.map { Int($0.rounded()) }
        // No outage and no roam are results only if there was a measurement.
        let noOutage = measured == 0 && outages == 0, noRoam = signal == nil && roams == 0
        return [
            .init(title: "Online", value: onlineShare.map(HistoryText.percent) ?? HistoryText.notMeasured,
                  detail: onlineShare == nil ? "" : "of the measured time"),
            .init(title: "Outages", value: noOutage ? HistoryText.notMeasured : "\(outages)",
                  detail: offline > 0 ? HistoryText.duration(offline) + " in total" : ""),
            .init(title: "Median latency", value: medianLatencyMs.map(HistoryText.latency) ?? noLatency, detail: ""),
            .init(title: "Weakest signal", value: weakestSignal.map(HistoryText.signal) ?? HistoryText.notMeasured,
                  detail: SignalQuality.rate(rssi: signal, noise: nil, config: quality)?.label ?? ""),
            .init(title: "Roams", value: noRoam ? HistoryText.notMeasured : "\(roams)", detail: ""),
        ]
    }
}

enum HistoryText {
    static let notMeasured = "Not measured"
    /// The probes ran, but no answer came back.
    static let noReply = "No reply"

    static func signal(_ dBm: Double) -> String { String(format: "%.0f dBm", dBm) }

    static func latency(_ ms: Double) -> String { String(format: "%.0fms", ms) }

    /// Rounds down, so that 100% means all of it.
    static func percent(_ share: Double) -> String {
        let tenths = (share * 1000 + 1e-6).rounded(.down)
        if tenths < 1, share > 0 { return "under 0.1%" }
        return String(format: tenths.truncatingRemainder(dividingBy: 10) == 0 ? "%.0f%%" : "%.1f%%", tenths / 10)
    }

    /// The two largest units, because a sum of outages does not need more.
    static func duration(_ seconds: TimeInterval) -> String {
        let whole = Int(seconds.rounded())
        let units = [(whole / 86_400, "d"), (whole / 3600 % 24, "h"), (whole / 60 % 60, "min"), (whole % 60, "s")]
        let parts = units.drop { $0.0 == 0 }.prefix(2).filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
        return parts.isEmpty ? "under 1 s" : parts.joined(separator: " ")
    }
}

/// Local times as text. Fixed for one read, so that all texts of a model agree.
struct HistoryClock: Equatable, Sendable {
    let now: Date
    let calendar: Calendar
    let locale: Locale

    /// The time of day, with the date unless that is the day of `other`, which is today if left out.
    func moment(_ date: Date, near other: Date? = nil) -> String {
        text(date, hasDate: !calendar.isDate(date, inSameDayAs: other ?? now))
    }

    /// The time that a bucket covers. A short one has only its start, with seconds.
    func period(_ span: DateInterval) -> String {
        if span.duration == 0 { return moment(span.start) }
        let hasDate = !calendar.isDate(span.start, inSameDayAs: now)
        if span.duration < 60 { return text(span.start, hasDate: hasDate, hasSeconds: true) }
        return "\(text(span.start, hasDate: hasDate)) to \(text(span.end))"
    }

    /// Round times of the local clock, except close to the edges, where a label has no room.
    func ticks(in interval: DateInterval, for range: HistoryRange) -> [HistoryModel.Tick] {
        let margin = interval.duration * 0.03
        let inside = interval.start.addingTimeInterval(margin)...interval.end.addingTimeInterval(-margin)
        let first = calendar.startOfDay(for: interval.start)
        let days = (0...7).compactMap { calendar.date(byAdding: .day, value: $0, to: first) }
        let times: [Date]
        switch range {
        case .hour:
            let hour = calendar.dateInterval(of: .hour, for: interval.start)?.start ?? interval.start
            times = stride(from: 0, to: 7200, by: 600).map(hour.addingTimeInterval)
        case .day:
            // By the clock on the wall, because a day can have 23 or 25 hours.
            times = days.flatMap { day in
                stride(from: 0, to: 24, by: 4).compactMap {
                    calendar.date(bySettingHour: $0, minute: 0, second: 0, of: day)
                }
            }
        case .week:
            times = days
        }
        return times.filter(inside.contains).map {
            .init(at: $0, label: range == .week ? $0.formatted(style.weekday(.abbreviated).day()) : text($0))
        }
    }

    private var style: Date.FormatStyle {
        Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
    }

    private func text(_ date: Date, hasDate: Bool = false, hasSeconds: Bool = false) -> String {
        var style = self.style.hour().minute()
        if hasSeconds { style = style.second() }
        if hasDate { style = style.month(.abbreviated).day() }
        return date.formatted(style)
    }
}

// MARK: - Feed

/// Keeps the selected range up to date while the window can be seen. At most one read runs at a
/// time, and a result for a range that is no longer selected is dropped.
@MainActor
final class HistoryFeed {
    enum Content: Equatable {
        case loading, failed(String), ready(HistoryModel)
    }

    typealias Outcome = Result<HistoryModel, any Error>

    /// What the feed needs from the system. Tests replace it to control time and order.
    struct Runner {
        var now: () -> Date
        /// Runs the work off the main thread, and then `done` on the main thread.
        var read: (_ work: @escaping @Sendable () -> Outcome, _ done: @escaping @MainActor @Sendable (Outcome) -> Void) -> Void
        /// Calls `fire` once on the main thread. The returned closure cancels that.
        var after: (_ delay: TimeInterval, _ fire: @escaping @MainActor () -> Void) -> () -> Void
    }

    private(set) var content = Content.loading
    private(set) var range = HistoryRange.hour
    /// Called after every change of `content` or `range`.
    var onChange: (() -> Void)?

    private let history: any HistoryReading
    private let config: HistoryWindowConfig
    private let runner: Runner
    private var isVisible = false
    private var isClosed = false
    private var isReading = false
    /// When the last read of the selected range finished. nil means that it must be read now.
    private var readAt: Date?
    private var cancelTimer: (() -> Void)?

    init(history: any HistoryReading, config: HistoryWindowConfig = Configuration.historyWindow, runner: Runner? = nil) {
        self.history = history
        self.config = config
        self.runner = runner ?? .live()
    }

    func select(_ range: HistoryRange) {
        guard range != self.range else { return }
        self.range = range
        reload()
    }

    /// Nothing is read while the window is closed, minimized or covered.
    func setVisible(_ visible: Bool) {
        guard visible != isVisible else { return }
        isVisible = visible
        update()
    }

    /// Reads at once, and shows that after an error.
    func reload() {
        readAt = nil
        // The last picture stays until the new one is there. An error has nothing worth keeping.
        if case .failed = content { content = .loading }
        onChange?()
        update()
    }

    /// Drops the data and stops the timer for good. A read that still runs has no effect any more.
    func close() {
        isClosed = true
        onChange = nil
        content = .loading
        update()
    }

    /// Reads now, or sets the timer for the next read, or does neither.
    private func update() {
        cancelTimer?()
        cancelTimer = nil
        guard isVisible, !isClosed, !isReading else { return }
        var pause = config[range].refresh
        if case .failed = content { pause = min(pause, config.retryAfter) }
        let age = readAt.map { runner.now().timeIntervalSince($0) } ?? .infinity
        // A negative age means that the clock was set back.
        guard age >= 0, age < pause else { return read() }
        cancelTimer = runner.after(pause - age) { [weak self] in self?.update() }
    }

    private func read() {
        isReading = true
        let now = runner.now()
        runner.read({ [history, config, range] in
            Outcome { try HistoryModel.read(range, from: history, now: now, config: config) }
        }, { [weak self, range] outcome in
            self?.finish(range, outcome)
        })
    }

    private func finish(_ range: HistoryRange, _ outcome: Outcome) {
        isReading = false
        guard !isClosed else { return }
        if range == self.range {
            readAt = runner.now()
            switch outcome {
            case .success(let model): content = .ready(model)
            case .failure(let error):
                content = .failed(error.localizedDescription)
                DiagLog.shared.error("history", "unable to read: \(error.localizedDescription)",
                                     throttleKey: "history-read")
            }
            onChange?()
        }
        update()
    }
}

extension HistoryFeed.Runner {
    static func live() -> Self {
        let queue = DispatchQueue(label: "beacon.history-window", qos: .userInitiated, autoreleaseFrequency: .workItem)
        return Self(now: Date.init, read: { work, done in
            queue.async {
                let outcome = work()
                DispatchQueue.main.async { done(outcome) }
            }
        }, after: { delay, fire in
            let timer = DispatchSource.makeTimerSource(queue: .main)
            // The wall clock also runs while the Mac sleeps, so a window left open is read after a wake.
            timer.schedule(wallDeadline: .now() + delay, leeway: .milliseconds(Int(delay * 100)))
            timer.setEventHandler { MainActor.assumeIsolated(fire) }
            timer.resume()
            return { timer.cancel() }
        })
    }
}
