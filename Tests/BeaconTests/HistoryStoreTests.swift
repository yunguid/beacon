import Dispatch
import Foundation
import Testing
@testable import Beacon

private let base = 1_800_000_000.0

private func date(_ offset: Double) -> Date { Date(timeIntervalSince1970: base + offset) }

private func range(_ start: Double, _ end: Double) -> DateInterval { DateInterval(start: date(start), end: date(end)) }

private func point(_ offset: Double, latencyMs: Double = 20) -> HistoryPoint {
    HistoryPoint(at: date(offset), seconds: 15, rssi: -60.5, rssiMin: -64, noise: -92, txRateMbps: 780.3,
                 latencyMs: latencyMs, loss: 0.125, health: 98)
}

private func withDirectory(_ body: (URL) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("HistoryStoreTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try body(directory)
}

private extension URL {
    var points: URL { appendingPathComponent("history.jsonl") }
    var events: URL { appendingPathComponent("history-events.jsonl") }
    /// Whole lines in the file, empty when there is none.
    var lines: [String] { ((try? String(contentsOf: self, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }

    func appendBytes(_ bytes: some Sequence<UInt8>) throws {
        let file = try FileHandle(forWritingTo: self)
        defer { try? file.close() }
        try file.seekToEnd()
        try file.write(contentsOf: Data(bytes))
    }
}

private extension HistoryStore {
    /// Starts of all points in the range, in seconds from `base`.
    func starts(_ start: Double, _ end: Double) throws -> [Double] {
        try points(in: range(start, end), maxPoints: .max).map { $0.at.timeIntervalSince1970 - base }
    }

    func eventTimes(_ start: Double, _ end: Double) throws -> [Double] {
        try events(in: range(start, end)).map { $0.at.timeIntervalSince1970 - base }
    }
}

/// `count` starts of points in a row.
private func starts(from first: Int, count: Int) -> [Double] { (first..<first + count).map { Double($0) * 15 } }

/// Waits for work on the store's own queue. The limit only matters when the test fails.
private func waitUntil(_ condition: () -> Bool) -> Bool {
    let limit = DispatchTime.now() + 20
    while !condition() {
        if DispatchTime.now() > limit { return false }
        usleep(2000)
    }
    return true
}

@Suite struct HistoryStoreTests {
    @Test func pointsAndEventsSurviveARestart() throws {
        try withDirectory { directory in
            let points = [point(0), HistoryPoint(at: date(15), seconds: 15, loss: 1, health: 0),
                          HistoryPoint(at: date(45), seconds: 15, rssi: -71)]
            let events: [HistoryEvent] = [
                .outageStarted(at: date(15), location: .router), .outageEnded(at: date(30.25)),
                .roam(RoamEvent(at: date(40), ssid: "Example Network", fromBSSID: "02:00:00:00:00:01",
                                toBSSID: "02:00:00:00:00:02", rssiBefore: -80, fromChannel: 1)),
                .networkChanged(at: date(50), name: "Line\nbreak, \"quotes\" and é"), .networkChanged(at: date(51), name: nil),
            ]
            let store = HistoryStore(directory: directory)
            points.forEach { store.record($0) }
            events.forEach { store.record($0) }
            func check(_ store: HistoryStore) throws {
                let foundPoints = try store.points(in: range(0, 100), maxPoints: 10)
                let foundEvents = try store.events(in: range(0, 100))
                #expect(foundPoints == points)
                #expect(foundEvents == events)
            }
            try check(store)
            store.flush()
            try check(HistoryStore(directory: directory))
            #expect(directory.points.lines.count == 3 && directory.events.lines.count == 5)
            // Nothing waits any more, so nothing is written twice.
            store.flush()
            #expect(directory.points.lines.count == 3 && directory.events.lines.count == 5)
        }
    }

    @Test func anEndOfTheRangeBelongsToTheNextRange() throws {
        try withDirectory { directory in
            let store = HistoryStore(directory: directory)
            for offset in [0.0, 15, 30] {
                store.record(point(offset))
                store.record(.outageEnded(at: date(offset)))
            }
            let starts = try store.starts(0, 30), times = try store.eventTimes(15, 30)
            #expect(starts == [0, 15])
            #expect(times == [15])
            #expect(try store.points(in: range(0, 0), maxPoints: 10).isEmpty)
            #expect(try store.points(in: range(0, 60), maxPoints: 0).isEmpty)
        }
    }

    @Test func pointsWaitInMemoryAndShareOneWrite() throws {
        try withDirectory { directory in
            let store = HistoryStore(directory: directory)
            for index in 0..<3 { store.record(point(Double(index) * 15)) }
            var found = try store.starts(0, 60)
            #expect(found == [0, 15, 30])
            // An event is written at once. A write of points that was due would be done by then.
            store.record(.outageEnded(at: date(0)))
            #expect(waitUntil { directory.events.lines.count == 1 })
            #expect(!FileManager.default.fileExists(atPath: directory.points.path))
            // The fourth completes a minute.
            store.record(point(45))
            #expect(waitUntil { !directory.points.lines.isEmpty })
            #expect(directory.points.lines.count == 4)
            found = try store.starts(0, 60)
            #expect(found == [0, 15, 30, 45])
        }
    }

    @Test func aPointIsWrittenEvenIfNoOtherFollows() throws {
        try withDirectory { directory in
            var config = HistoryStoreConfig()
            config.writeInterval = 0.05
            config.bucketSeconds = 0.01
            let store = HistoryStore(directory: directory, config: config)
            store.record(point(0))
            #expect(waitUntil { directory.points.lines.count == 1 })
            let found = try store.starts(0, 60)
            #expect(found == [0])
        }
    }

    @Test func eventsAreWrittenAtOnce() throws {
        try withDirectory { directory in
            let store = HistoryStore(directory: directory)
            for index in 0..<20 { store.record(.outageEnded(at: date(Double(index)))) }
            #expect(waitUntil { directory.events.lines.count == 20 })
            #expect(!FileManager.default.fileExists(atPath: directory.points.path))
        }
    }

    @Test func missingAndEmptyFilesAreEmptyHistory() throws {
        try withDirectory { directory in
            let store = HistoryStore(directory: directory)
            #expect(try store.points(in: range(0, 60), maxPoints: 10).isEmpty)
            #expect(try store.events(in: range(0, 60)).isEmpty)
            store.flush()
            #expect(!FileManager.default.fileExists(atPath: directory.path))

            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for url in [directory.points, directory.events] { try Data().write(to: url) }
            #expect(try store.points(in: range(0, 60), maxPoints: 10).isEmpty)
            #expect(try store.events(in: range(0, 60)).isEmpty)
            store.record(point(0))
            store.flush()
            #expect(directory.points.lines.count == 1)
        }
    }

    @Test func damagedLinesAreSkipped() throws {
        try withDirectory { directory in
            let store = HistoryStore(directory: directory)
            let damage: [[UInt8]] = [
                Array("not json\n".utf8), Array("\n\n".utf8), Array("[1800000000]\n".utf8), Array("{\"at\":true}\n".utf8),
                Array("{\"at\":1800000000,\"s\":15,\"rssi\":-6{\"at\":1800000015,\"s\":15}\n".utf8),
                [0xff, 0x00, 0xfe, 0x0a], Array(repeating: 0x78, count: 200_000) + [0x0a],
                // An interrupted write, which the next append repairs.
                Array("{\"at\":1800000000,\"s\"".utf8),
            ]
            var recorded: [HistoryPoint] = []
            for (index, bytes) in damage.enumerated() {
                for step in 0..<100 { recorded.append(point(Double(index * 100 + step) * 15)) }
                recorded.suffix(100).forEach { store.record($0) }
                store.record(.outageEnded(at: date(Double(index))))
                store.flush()
                try directory.points.appendBytes(bytes)
                try directory.events.appendBytes(bytes)
                let all = range(-1000, 1_000_000)
                #expect(try store.points(in: all, maxPoints: .max) == recorded)
                #expect(try store.events(in: all).count == index + 1)
                #expect(try HistoryStore(directory: directory).points(in: all, maxPoints: .max) == recorded)
            }
        }
    }

    /// Compares the search in the file with a list of everything recorded, while the clock jumps,
    /// the app restarts and damaged lines appear.
    @Test(arguments: [1, 2, 3, 4]) func aQueryFindsEveryPointInItsRange(seed: UInt64) throws {
        try withDirectory { directory in
            var random = HistoryTestRandom(state: seed)
            var store = HistoryStore(directory: directory)
            var recorded: [HistoryPoint] = []
            var offset = 0.0
            for index in 0..<3000 {
                offset += 15
                switch Int.random(in: 0..<400, using: &random) {
                case 0...2: offset -= Double(Int.random(in: 1..<2000, using: &random)) * 15
                case 3: offset += Double(Int.random(in: 1..<2000, using: &random)) * 15
                case 4...6:
                    store.flush()
                    store = HistoryStore(directory: directory)
                case 7...9:
                    store.flush()
                    try directory.points.appendBytes(Array("{\"at\":17,\"s\"\n".utf8))
                default: break
                }
                recorded.append(point(offset, latencyMs: Double(index)))
                store.record(recorded[index])
            }
            // A second pass over the same time joins the first one.
            let expected = Dictionary(grouping: recorded, by: \.at).mapValues { points in
                points.reduce(0) { $0 + ($1.latencyMs ?? 0) } / Double(points.count)
            }
            let first = recorded.map(\.at).min() ?? date(0), last = recorded.map(\.at).max() ?? date(0)
            for _ in 0..<30 {
                let start = Double.random(in: 0...1, using: &random), end = Double.random(in: start...1, using: &random)
                let length = last.timeIntervalSince(first) + 15
                let range = DateInterval(start: first.addingTimeInterval(start * length), end: first.addingTimeInterval(end * length))
                let wanted = expected.filter { $0.key >= range.start && $0.key < range.end }
                let found = try store.points(in: range, maxPoints: .max)
                #expect(found.map(\.at) == wanted.keys.sorted())
                #expect(found.allSatisfy { abs(($0.latencyMs ?? -1) - (wanted[$0.at] ?? -2)) < 1e-6 })
            }
        }
    }

    @Test func aClockSetFarAheadIsForgottenOnceItsLinesAreGone() throws {
        try withDirectory { directory in
            var config = HistoryStoreConfig()
            config.pointsMaxBytes = 30_000
            let store = HistoryStore(directory: directory, config: config)
            let years = 3 * 365 * 86_400.0
            for index in 0..<8 { store.record(point(years + Double(index) * 15)) }
            for index in 0..<100 { store.record(point(Double(index) * 15)) }
            store.flush()
            #expect(directory.points.lines.last?.contains("\"after\":\(Int(base + years) + 105)") == true)
            var found = try store.starts(600, 1200)
            #expect(found == starts(from: 40, count: 40))

            for index in 100..<1000 {
                store.record(point(Double(index) * 15))
                if index % 4 == 3 { store.flush() }
            }
            #expect(directory.points.lines.last?.contains("after") == false)
            found = try store.starts(years - 1000, years + 1000)
            #expect(found.isEmpty)
            found = try store.starts(14_400, 15_000)
            #expect(found == starts(from: 960, count: 40))
        }
    }

    @Test func anEventDatedBackIsReturnedInOrder() throws {
        try withDirectory { directory in
            let store = HistoryStore(directory: directory)
            store.record(.networkChanged(at: date(60), name: "Example Network"))
            // The outage began before the change, but was confirmed after it.
            store.record(.outageStarted(at: date(50), location: .internet))
            store.record(.outageEnded(at: date(90)))
            store.flush()
            let all = try store.eventTimes(0, 100), later = try store.eventTimes(55, 100)
            #expect(all == [50, 60, 90])
            #expect(later == [60, 90])
        }
    }

    @Test func aFailedWriteLosesNothingAndMemoryStaysBounded() throws {
        try withDirectory { directory in
            // A file where the directory should be.
            try Data().write(to: directory)
            var config = HistoryStoreConfig()
            config.maxWaitingLines = 10
            let store = HistoryStore(directory: directory, config: config)
            for index in 0..<8 { store.record(point(Double(index) * 15)) }
            store.flush()
            for index in 8..<14 { store.record(point(Double(index) * 15)) }
            store.flush()
            try FileManager.default.removeItem(at: directory)
            store.flush()
            #expect(directory.points.lines.count == 10)
            #expect(try store.starts(0, 1000) == starts(from: 4, count: 10))
        }
    }

    @Test func aFailedWriteIsTriedAgainWithoutHelp() throws {
        try withDirectory { directory in
            try Data().write(to: directory)
            var config = HistoryStoreConfig()
            config.writeInterval = 0.05
            let store = HistoryStore(directory: directory, config: config)
            store.record(.outageEnded(at: date(0)))
            store.flush()
            try withDirectory { working in
                // Once this one is written, the first attempt of the other has failed.
                let other = HistoryStore(directory: working)
                other.record(.outageEnded(at: date(0)))
                #expect(waitUntil { working.events.lines.count == 1 })
            }
            try FileManager.default.removeItem(at: directory)
            #expect(waitUntil { directory.events.lines.count == 1 })
        }
    }

    @Test func recordingWhileQueriesRunLosesAndRepeatsNothing() throws {
        try withDirectory { directory in
            var config = HistoryStoreConfig()
            // Small enough for several compactions.
            config.pointsMaxBytes = 60_000
            config.eventsMaxBytes = 60_000
            let store = HistoryStore(directory: directory, config: config)
            let total = 2000
            let lock = NSLock()
            var recorded = 0
            var problems: [String] = []
            DispatchQueue.concurrentPerform(iterations: 4) { worker in
                if worker == 0 {
                    for index in 0..<total {
                        store.record(point(Double(index) * 15))
                        store.record(.outageEnded(at: date(Double(index) * 15)))
                        lock.lock(); recorded = index + 1; lock.unlock()
                        if index % 100 == 99 { store.flush() }
                    }
                    return
                }
                for round in 0..<60 {
                    lock.lock(); let before = recorded; lock.unlock()
                    let found = try? round % 2 == 0 ? store.starts(0, 100_000) : store.eventTimes(0, 100_000)
                    // Compaction drops the oldest, so the list may start later. It never has a
                    // hole or a repeated line, and it ends with the newest.
                    let complete = found.map { zip($0, $0.dropFirst()).allSatisfy { $1 - $0 == 15 } } ?? false
                    if !complete || (found?.last ?? -15) < Double(before - 1) * 15 {
                        lock.lock(); problems.append("round \(round) after \(before)"); lock.unlock()
                    }
                }
            }
            #expect(problems.isEmpty)
            store.flush()
            for kept in [try store.starts(0, 100_000), try store.eventTimes(0, 100_000)] {
                #expect(kept.last == Double(total - 1) * 15 && kept.count > 400 && kept.count < total)
            }
        }
    }

    @Test func theDefaultLimitKeepsThirtyDays() throws {
        try withDirectory { directory in
            let store = HistoryStore(directory: directory)
            // Long but ordinary values.
            for index in 0..<400 {
                store.record(HistoryPoint(at: date(Double(index) * 15), seconds: 15, rssi: -67.3, rssiMin: -71, noise: -92.4,
                                          txRateMbps: 1200.9, latencyMs: 123.4, loss: 0.125, health: 98.7))
            }
            store.flush()
            let bytes = try #require(try FileManager.default.attributesOfItem(atPath: directory.points.path)[.size] as? Int)
            let day = bytes / 400 * 5760
            #expect(day * 30 < Configuration.logging.retainedStatsBytes(maxBytes: Configuration.historyStore.pointsMaxBytes))
        }
    }

    @Test func aLongRangeIsMergedAndAnOutageInItStaysVisible() throws {
        try withDirectory { directory in
            let store = HistoryStore(directory: directory)
            for index in 0..<2880 {
                let down = (1001..<1005).contains(index)
                store.record(down ? HistoryPoint(at: date(Double(index) * 15), seconds: 15, loss: 1, health: 0) : point(Double(index) * 15))
            }
            let points = try store.points(in: range(0, 43_200), maxPoints: 100)
            #expect(points.count <= 100 && points.count > 60)
            #expect(points.first { $0.health == 0 } == HistoryPoint(at: date(15_015), seconds: 60, loss: 1, health: 0))
        }
    }

    @Test func nonFiniteOrNonPositiveSecondsAreRejected() throws {
        try withDirectory { directory in
            let store = HistoryStore(directory: directory)
            for (index, badSeconds) in [Double.nan, .infinity, -.infinity, 0, -15].enumerated() {
                store.record(HistoryPoint(at: date(Double(index) * 15), seconds: badSeconds, latencyMs: 20, loss: 0, health: 100))
            }
            let valid = point(90)
            store.record(valid)
            let recorded = try store.points(in: range(0, 200), maxPoints: 10)
            #expect(recorded == [valid])
            store.flush()
            #expect(directory.points.lines.count == 1)
            let reloaded = try HistoryStore(directory: directory).points(in: range(0, 200), maxPoints: 10)
            #expect(reloaded == [valid])
        }
    }

    @Test func concurrentRecordFlushAndPointsQueriesDoNotRaceOnDecoder() throws {
        try withDirectory { directory in
            var config = HistoryStoreConfig()
            // Frequent compactions reset `newest` and force `newestInFile` decoding on `queue`.
            config.pointsMaxBytes = 20_000
            let store = HistoryStore(directory: directory, config: config)
            let total = 600
            let lock = NSLock()
            var problems: [String] = []
            DispatchQueue.concurrentPerform(iterations: 6) { worker in
                if worker == 0 {
                    for index in 0..<total {
                        store.record(point(Double(index) * 15))
                        if index % 20 == 19 { store.flush() }
                    }
                    return
                }
                for round in 0..<40 {
                    do {
                        let found = try store.points(in: range(0, 20_000), maxPoints: .max)
                        if !zip(found, found.dropFirst()).allSatisfy({ $1.at > $0.at }) {
                            lock.lock(); problems.append("worker \(worker) round \(round) unsorted"); lock.unlock()
                        }
                    } catch {
                        lock.lock(); problems.append("worker \(worker) round \(round): \(error)"); lock.unlock()
                    }
                }
            }
            #expect(problems.isEmpty)
            store.flush()
            let final = try store.points(in: range(0, 20_000), maxPoints: .max)
            #expect(!final.isEmpty && final.last?.at == date(Double(total - 1) * 15))
        }
    }
}

@Suite struct StatsLogReaderTests {
    private func withLog(_ text: String, _ body: (URL) throws -> Void) throws {
        try withDirectory { directory in
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent("log.jsonl")
            try Data(text.utf8).write(to: url)
            try body(url)
        }
    }

    private func lines(_ reader: StatsLogReader, from offset: Int = 0, chunkSize: Int = 64 * 1024) throws -> [String] {
        var lines: [String] = []
        try reader.forEachLine(from: offset, chunkSize: chunkSize) { lines.append(String(decoding: $0, as: UTF8.self)) }
        return lines
    }

    @Test func severalLinesAreStoredTogetherOrNotAtAll() throws {
        try withLog("old\n") { url in
            let log = StatsLog(maxBytes: 20, retainedBytes: 12, chunkSize: 4)
            var compacted = try log.append(["one", "two"], to: url)
            #expect(!compacted && url.lines == ["old", "one", "two"])
            #expect(throws: (any Error).self) { try log.append(["three", "bad\nline"], to: url) }
            #expect(throws: (any Error).self) { try log.append(["12345678", "12345678901"], to: url) }
            #expect(url.lines == ["old", "one", "two"])
            compacted = try log.append(["four", "five"], to: url)
            #expect(compacted && url.lines == ["four", "five"])
        }
    }

    @Test func readsWholeLinesFromAnyOffsetWithAnyChunkSize() throws {
        let text = "a\nbcd\n\nefghij\nk\nunfinished"
        try withLog(text) { url in
            let reader = try #require(try StatsLogReader(url: url))
            let complete = ["a", "bcd", "", "efghij", "k"]
            let starts = [0, 2, 6, 7, 14]
            for chunkSize in 1...30 {
                for offset in 0...text.utf8.count {
                    // A chunk needs room for the line feed too.
                    let wanted = zip(complete, starts).filter { $1 >= offset && $0.utf8.count < chunkSize }.map(\.0)
                    #expect(try lines(reader, from: offset, chunkSize: chunkSize) == wanted)
                }
            }
        }
    }

    @Test func keepsItsViewWhileTheLogGrowsAndIsCompacted() throws {
        try withLog("one\ntwo\n") { url in
            let reader = try #require(try StatsLogReader(url: url))
            let log = StatsLog(maxBytes: 16, retainedBytes: 8, chunkSize: 4)
            try log.append("three", to: url)
            #expect(try lines(reader) == ["one", "two"])
            let compacted = try log.append(["four"], to: url)
            #expect(compacted && url.lines == ["four"])
            #expect(try lines(reader) == ["one", "two"])
        }
    }

    @Test func aMissingLogHasNoReader() throws {
        try withDirectory { directory in
            let reader = try StatsLogReader(url: directory.points)
            #expect(reader == nil)
        }
    }

    @Test func theSearchReadsOnlyAFewLines() throws {
        let count = 20_000
        try withLog((0..<count).map { "\($0) \(String(repeating: "x", count: $0 % 150))\n" }.joined()) { url in
            let reader = try #require(try StatsLogReader(url: url))
            for wanted in [0, 1, 7777, 19_999, 20_000] {
                var asked = 0
                let offset = try reader.offset { line in
                    asked += 1
                    return Int(String(decoding: line.prefix { $0 != 0x20 }, as: UTF8.self)).map { $0 < wanted }
                }
                let read = try lines(reader, from: offset)
                #expect(asked < 12)
                #expect(wanted == count || read.contains { $0.hasPrefix("\(wanted) ") })
                #expect(read.count <= count - wanted + 4096)
            }
        }
    }
}
