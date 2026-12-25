// History on disk: one file of points and one of events, both JSON lines written by `StatsLog`.
//
// Points wait in memory and share one write a minute. Events are written at once. A query reads
// from the file and adds what still waits, so a write in between never hides or repeats a line.
//
// Lines are in time order, except after the clock was set back. A line that is older than one
// above it then names the newest time above it:
//     {"after":1800003600,"at":1800000000,...}
// The larger of its two times is never below the time of any line above. A search for the start
// of a range may therefore skip everything above a line whose larger time is too old.

import Foundation

struct HistoryStoreConfig {
    /// Length of one stored point.
    var bucketSeconds: TimeInterval = 15
    /// Points are written together once they cover this long, or once the first has waited this long.
    var writeInterval: TimeInterval = 60
    /// Byte limits of the two files. Compaction keeps the newest 90%.
    var pointsMaxBytes = 24_000_000
    var eventsMaxBytes = 4_000_000
    /// Lines kept in memory while the disk refuses them: one day of points.
    var maxWaitingLines = 5_760
    /// Average health below this marks an outage, which merging keeps apart from the time around it.
    var outageHealth = 50.0
    /// Shortest time without Wi-Fi values, or without probe values, that merging keeps apart.
    var shortestValueGap: TimeInterval = 60
}

extension Configuration {
    /// Default history resolution, write cadence and size limits.
    static let historyStore = HistoryStoreConfig()
}

/// `record` only puts a value into memory, so any thread may call it, the main thread included.
/// `points`, `events` and `flush` do file work and wait for it.
final class HistoryStore: HistoryReading, HistoryRecording, @unchecked Sendable {
    private let config: HistoryStoreConfig
    private let pointLog: HistoryLog<PointLine>
    private let eventLog: HistoryLog<EventLine>

    /// Opens nothing yet. The first write creates the directory and the files.
    init(directory: URL, config: HistoryStoreConfig = Configuration.historyStore) {
        self.config = config
        pointLog = HistoryLog(url: directory.appendingPathComponent("history.jsonl"), maxBytes: config.pointsMaxBytes,
                              linesPerWrite: max(1, Int(config.writeInterval / config.bucketSeconds)), config: config)
        eventLog = HistoryLog(url: directory.appendingPathComponent("history-events.jsonl"),
                              maxBytes: config.eventsMaxBytes, linesPerWrite: 1, config: config)
    }

    func record(_ point: HistoryPoint) {
        guard point.seconds.isFinite, point.seconds > 0 else { return }
        pointLog.add(PointLine(point))
    }

    func record(_ event: HistoryEvent) { eventLog.add(EventLine(event)) }

    /// Writes everything that still waits, and returns when that is done.
    func flush() {
        pointLog.flush()
        eventLog.flush()
    }

    /// Starts of the returned points lie in the range, its end excluded, and never repeat.
    func points(in range: DateInterval, maxPoints: Int) throws -> [HistoryPoint] {
        guard maxPoints > 0 else { return [] }
        var points: [HistoryPoint] = []
        try pointLog.forEachLine(in: range) { points.append($0.point) }
        points.sort { $0.at < $1.at }
        return HistoryMerge.fit(HistoryMerge.joinRepeated(points), in: range, limit: maxPoints, config: config)
    }

    /// Events in the range, its end excluded. They are never merged or left out.
    func events(in range: DateInterval) throws -> [HistoryEvent] {
        var events: [HistoryEvent] = []
        try eventLog.forEachLine(in: range) { events.append($0.event) }
        return events.sorted { $0.at < $1.at }
    }
}

// MARK: - Lines

private protocol HistoryLine: Codable {
    /// Unix seconds.
    var at: Double { get }
    /// Newest time above this line in the file, if that is later than `at`.
    var after: Double? { get set }
}

/// Keys are short because they repeat 5,760 times a day. A value that was not measured has no key.
private struct PointLine: HistoryLine {
    private enum CodingKeys: String, CodingKey {
        case at, after, seconds = "s", rssi, rssiMin = "min", noise, txRateMbps = "tx", latencyMs = "ms", loss, health
    }

    var at: Double
    var after: Double?
    private var seconds: Double
    private var rssi, rssiMin, noise, txRateMbps, latencyMs, loss, health: Double?

    init(_ point: HistoryPoint) {
        // Finer digits are noise in an average, and they would double the file.
        func rounded(_ value: Double?, to scale: Double = 10) -> Double? {
            guard let value, value.isFinite else { return nil }
            return (value * scale).rounded() / scale
        }
        at = point.at.timeIntervalSince1970
        seconds = point.seconds
        rssi = rounded(point.rssi)
        rssiMin = rounded(point.rssiMin)
        noise = rounded(point.noise)
        txRateMbps = rounded(point.txRateMbps)
        latencyMs = rounded(point.latencyMs)
        loss = rounded(point.loss, to: 1000)
        health = rounded(point.health)
    }

    var point: HistoryPoint {
        HistoryPoint(at: Date(timeIntervalSince1970: at), seconds: seconds, rssi: rssi, rssiMin: rssiMin,
                     noise: noise, txRateMbps: txRateMbps, latencyMs: latencyMs, loss: loss, health: health)
    }
}

private struct EventLine: HistoryLine {
    var at: Double
    var after: Double?
    var event: HistoryEvent

    init(_ event: HistoryEvent) {
        at = event.at.timeIntervalSince1970
        self.event = event
    }
}

// MARK: - File and buffer

/// One file of lines, and the lines that wait in memory to be written together.
private final class HistoryLog<Line: HistoryLine>: @unchecked Sendable {
    private let url: URL
    private let log: StatsLog
    private let config: HistoryStoreConfig
    private let linesPerWrite: Int
    private let encoder = JSONEncoder()
    /// Owned exclusively by `queue` (used in `newestInFile`).
    private let queueDecoder: JSONDecoder
    /// Does all writing. The main thread never waits for it, except in `flush` at quit.
    private let queue = DispatchQueue(label: "beacon.history", qos: .utility, autoreleaseFrequency: .workItem)
    private let timer: DispatchSourceTimer
    /// Newest time in the file, nil when it must be read again. Owned by `queue`.
    private var newest: Double?
    /// Guards `waiting` and the timer's deadline, and is never held during file work.
    private let lock = NSLock()
    private var waiting: [Line] = []

    init(url: URL, maxBytes: Int, linesPerWrite: Int, config: HistoryStoreConfig) {
        self.url = url
        self.config = config
        self.linesPerWrite = linesPerWrite
        log = StatsLog(maxBytes: maxBytes)
        queueDecoder = Self.makeDecoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = .sortedKeys
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .distantFuture)
        timer.setEventHandler { [weak self] in self?.write() }
        timer.resume()
    }

    deinit { timer.cancel() }

    func add(_ line: Line) {
        guard line.at.isFinite else { return }
        lock.lock(); defer { lock.unlock() }
        waiting.append(line)
        if waiting.count == linesPerWrite {
            timer.schedule(deadline: .now())
        } else if waiting.count == 1 {
            timer.schedule(deadline: .now() + config.writeInterval)
        }
    }

    func flush() { queue.sync { write() } }

    /// Every line in the range, its end excluded, in the order of recording.
    func forEachLine(in range: DateInterval, _ body: (Line) -> Void) throws {
        let start = range.start.timeIntervalSince1970, end = range.end.timeIntervalSince1970
        let decoder = Self.makeDecoder()
        func take(_ line: Line) {
            if line.at >= start, line.at < end { body(line) }
        }
        // No write is under way on the queue, so each line is either in the file or waiting.
        let (reader, waiting) = try queue.sync { (try StatsLogReader(url: url), linesWaiting()) }
        if let reader {
            let offset = try reader.offset { line in Self.decode(line, using: decoder).map { max($0.at, $0.after ?? $0.at) < start } }
            try reader.forEachLine(from: offset) { if let line = Self.decode($0, using: decoder) { take(line) } }
        }
        waiting.forEach(take)
    }

    private func linesWaiting() -> [Line] {
        lock.lock(); defer { lock.unlock() }
        return waiting
    }

    /// Runs on `queue`.
    private func write() {
        let batch = linesWaiting()
        guard !batch.isEmpty else { return }
        var failed = false
        do {
            var newest = try self.newest ?? newestInFile()
            let lines = batch.compactMap { line -> String? in
                var line = line
                line.after = newest > line.at ? newest : nil
                newest = max(newest, line.at)
                return (try? encoder.encode(line)).map { String(decoding: $0, as: UTF8.self) }
            }
            let compacted = try log.append(lines, to: url)
            // Compaction may have dropped the newest line, if that came from a clock set ahead.
            self.newest = compacted ? nil : newest
        } catch {
            failed = true
            DiagLog.shared.error("history", "unable to write \(url.lastPathComponent): \(error.localizedDescription)",
                                 throttleKey: "history-write")
        }
        lock.lock(); defer { lock.unlock() }
        if !failed { waiting.removeFirst(batch.count) }
        if waiting.count > config.maxWaitingLines { waiting.removeFirst(waiting.count - config.maxWaitingLines) }
        let isFull = !failed && waiting.count >= linesPerWrite
        timer.schedule(deadline: waiting.isEmpty ? .distantFuture : isFull ? .now() : .now() + config.writeInterval)
    }

    private func newestInFile() throws -> Double {
        guard let reader = try StatsLogReader(url: url) else { return -.infinity }
        var last: Line?
        try reader.forEachLine(from: reader.size - 4096) { last = Self.decode($0, using: queueDecoder) ?? last }
        // A last line without `after` is the newest one. Otherwise the clock was set back, and
        // only the whole file tells whether the later lines are still there.
        if let last, last.after == nil { return last.at }
        var newest = -Double.infinity
        try reader.forEachLine { newest = max(newest, Self.decode($0, using: queueDecoder)?.at ?? newest) }
        return newest
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }

    /// nil for a line that is damaged or from another version.
    private static func decode(_ line: UnsafeRawBufferPointer, using decoder: JSONDecoder) -> Line? {
        guard !line.isEmpty, let base = line.baseAddress else { return nil }
        let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: line.count, deallocator: .none)
        return try? decoder.decode(Line.self, from: data)
    }
}
