import Foundation
import Testing
@testable import Beacon

/// A whole multiple of every bucket length used here.
private let base = 1_800_000_000.0

private func date(_ offset: Double) -> Date { Date(timeIntervalSince1970: base + offset) }

private func wifi(_ offset: Double, rssi: Int?, noise: Int? = nil, rate: Double? = nil) -> WiFiReading {
    WiFiReading(at: date(offset), state: .joined,
                sample: WiFiSample(at: date(offset), interface: "en0", rssi: rssi, noise: noise, txRateMbps: rate))
}

@Suite struct HistoryAccumulatorTests {
    @Test func averagesOneBucketAndReturnsItWhenTheNextBegins() {
        var buckets = HistoryAccumulator()
        var early = [buckets.add(wifi(3, rssi: -50, noise: -90, rate: 800))]
        early.append(buckets.add(latencyMs: 10, loss: 0, health: 100, at: date(5)))
        early.append(buckets.add(wifi(8, rssi: -70, noise: -92, rate: 600)))
        early.append(buckets.add(latencyMs: 30, loss: 0.5, health: 50, at: date(11)))
        early.append(buckets.add(wifi(14.9, rssi: -60, noise: -94, rate: 400)))
        #expect(early.allSatisfy { $0 == nil })

        let point = buckets.add(wifi(15, rssi: -40))
        #expect(point == HistoryPoint(at: date(0), seconds: 15, rssi: -60, rssiMin: -70, noise: -92,
                                      txRateMbps: 600, latencyMs: 20, loss: 0.25, health: 75))
        let next = buckets.finish()
        #expect(next == HistoryPoint(at: date(15), seconds: 15, rssi: -40, rssiMin: -40))
    }

    @Test func missingValuesStayNilAndZeroStaysZero() {
        var buckets = HistoryAccumulator()
        var early = buckets.add(latencyMs: nil, loss: 1, health: 0, at: date(1))
        #expect(early == nil)
        early = buckets.add(latencyMs: .nan, loss: nil, health: .infinity, at: date(2))
        #expect(early == nil)
        let point = buckets.finish()
        #expect(point == HistoryPoint(at: date(0), seconds: 15, loss: 1, health: 0))
    }

    @Test func aBucketWithoutMeasurementsIsNeverReturned() {
        var buckets = HistoryAccumulator()
        var returned: [HistoryPoint] = []
        func keep(_ point: HistoryPoint?) { if let point { returned.append(point) } }
        keep(buckets.add(wifi(1, rssi: -50)))
        // Time still moves on, so the first bucket is not held back.
        keep(buckets.add(WiFiReading(at: date(16), state: .off)))
        #expect(returned.map(\.at) == [date(0)])
        for second in stride(from: 20.0, to: 80, by: 5) {
            keep(buckets.add(WiFiReading(at: date(second), state: .off)))
            keep(buckets.add(wifi(second, rssi: nil)))
            keep(buckets.add(latencyMs: nil, loss: nil, health: nil, at: date(second)))
        }
        keep(buckets.finish())
        #expect(returned.count == 1)
        keep(buckets.add(wifi(81, rssi: -50)))
        keep(buckets.finish())
        #expect(returned.map(\.at) == [date(0), date(75)])
    }

    @Test func finishReturnsTheOpenBucketOnce() {
        var buckets = HistoryAccumulator()
        let nothing = buckets.finish()
        #expect(nothing == nil)
        _ = buckets.add(wifi(20, rssi: -50))
        let first = buckets.finish()
        let second = buckets.finish()
        #expect(first?.at == date(15) && first?.seconds == 15)
        #expect(second == nil)
    }

    /// Sleep, a clock set forward and a clock set back all look like a jump in time.
    @Test(arguments: [8 * 3600 + 7.5, 3600, 31, -17, -3600, -86_400 * 365.0])
    func aJumpEndsTheBucketAndMixesNothing(jump: Double) throws {
        var buckets = HistoryAccumulator()
        _ = buckets.add(wifi(1, rssi: -50))
        let before = buckets.add(wifi(1 + jump, rssi: -80))
        #expect(before == HistoryPoint(at: date(0), seconds: 15, rssi: -50, rssiMin: -50))
        let last = buckets.finish()
        let after = try #require(last)
        #expect(after.rssi == -80)
        #expect(after.at <= date(1 + jump) && date(1 + jump) < after.at.addingTimeInterval(15))
        #expect(after.at.timeIntervalSince1970.truncatingRemainder(dividingBy: 15) == 0)
    }

    @Test func aReadingThatArrivesLateJoinsTheOpenBucket() {
        var buckets = HistoryAccumulator()
        _ = buckets.add(wifi(14, rssi: -50))
        let first = buckets.add(latencyMs: 10, loss: 0, health: 100, at: date(15.1))
        #expect(first?.at == date(0))
        // Read before the bucket began, delivered after it. The same happens when the clock is
        // set back by a second or two. Neither may split the bucket.
        let late = buckets.add(wifi(14.8, rssi: -60))
        #expect(late == nil)
        let second = buckets.finish()
        #expect(second == HistoryPoint(at: date(15), seconds: 15, rssi: -60, rssiMin: -60,
                                       latencyMs: 10, loss: 0, health: 100))
    }

    @Test func theBucketLengthComesFromTheConfig() {
        var config = HistoryStoreConfig()
        config.bucketSeconds = 60
        var buckets = HistoryAccumulator(config: config)
        _ = buckets.add(wifi(61, rssi: -50))
        let early = buckets.add(wifi(119, rssi: -60))
        let point = buckets.add(wifi(120, rssi: -70))
        #expect(early == nil)
        #expect(point == HistoryPoint(at: date(60), seconds: 60, rssi: -55, rssiMin: -60))
    }
}

@Suite struct HistoryMergeTests {
    private let week = DateInterval(start: date(0), duration: 7 * 86_400)

    private func good(_ offset: Double, seconds: Double = 15) -> HistoryPoint {
        HistoryPoint(at: date(offset), seconds: seconds, rssi: -60, rssiMin: -64, noise: -92,
                     txRateMbps: 780, latencyMs: 20, loss: 0, health: 99)
    }

    /// A week of good points, changed or left out by `body`.
    private func points(_ body: (Double) -> HistoryPoint?) -> [HistoryPoint] {
        stride(from: 0, to: week.duration, by: 15).compactMap(body)
    }

    /// Time without a point between two neighbors.
    private func gaps(_ points: [HistoryPoint]) -> [DateInterval] {
        zip(points, points.dropFirst()).compactMap { before, after in
            let end = before.at.addingTimeInterval(before.seconds)
            return after.at > end ? DateInterval(start: end, end: after.at) : nil
        }
    }

    @Test func averagesAreWeightedByLengthAndIgnoreNil() throws {
        let range = DateInterval(start: date(0), duration: 60)
        let merged = HistoryMerge.fit([
            HistoryPoint(at: date(0), seconds: 15, rssi: -50, rssiMin: -52, txRateMbps: 100, loss: 1),
            HistoryPoint(at: date(15), seconds: 45, rssi: -70, rssiMin: -88, latencyMs: 20, loss: 0),
        ], in: range, limit: 1)
        #expect(merged == [HistoryPoint(at: date(0), seconds: 60, rssi: -65, rssiMin: -88,
                                        txRateMbps: 100, latencyMs: 20, loss: 0.25)])
    }

    @Test func pointsThatFitAreNotChanged() {
        let few = [good(0), good(15), good(90)]
        #expect(HistoryMerge.fit(few, in: week, limit: 3) == few)
        #expect(HistoryMerge.fit([], in: week, limit: 3).isEmpty)
        #expect(HistoryMerge.fit(few, in: week, limit: 0).isEmpty)
    }

    @Test func aGapInsideOneWideBucketStaysAGap() {
        // Ten minutes asleep, inside one bucket of half an hour. A week has 336 of those.
        let asleep = 200_010.0..<200_610.0
        let merged = HistoryMerge.fit(points { asleep.contains($0) ? nil : good($0) }, in: week, limit: 337)
        #expect(merged.count == 337)
        #expect(gaps(merged) == [DateInterval(start: date(200_010), end: date(200_610))])
        #expect(merged.allSatisfy { abs(($0.rssi ?? 0) + 60) < 1e-9 && $0.rssiMin == -64 })
    }

    @Test func aGapBehindTheFirstBucketStaysWhenThatJoinsTheNext() {
        let range = DateInterval(start: date(437), duration: week.duration)
        let asleep = 1800.0..<2400.0
        let raw = stride(from: 450, to: 437 + week.duration, by: 15).compactMap { asleep.contains($0) ? nil : good($0) }
        let merged = HistoryMerge.fit(raw, in: range, limit: 336)
        #expect(gaps(merged) == [DateInterval(start: date(1800), end: date(2400))])
    }

    @Test func aShortOutageKeepsItsOwnPoint() throws {
        let down = 200_010.0..<200_070.0
        let merged = HistoryMerge.fit(points {
            guard down.contains($0) else { return good($0) }
            return HistoryPoint(at: date($0), seconds: 15, rssi: -60, rssiMin: -64, noise: -92, txRateMbps: 780, loss: 1, health: 0)
        }, in: week, limit: 300)
        #expect(merged.count <= 300 && gaps(merged).isEmpty)
        let outage = merged.filter { $0.health == 0 }
        #expect(outage.map(\.at) == [date(200_010)] && outage.first?.seconds == 60)
        #expect(outage.first?.loss == 1 && outage.first?.latencyMs == nil)
        // The time around it is not blamed.
        #expect(merged.filter { $0.health != 0 }.allSatisfy { $0.loss == 0 && abs(($0.health ?? 0) - 99) < 1e-9 })
    }

    @Test func aLongPauseInOneKindOfValueStaysNilAndAShortOneIsIgnored() {
        let radioOff = 200_010.0..<200_610.0
        let noProbes = 400_005.0..<400_035.0
        let merged = HistoryMerge.fit(points {
            var point = good($0)
            if radioOff.contains($0) { (point.rssi, point.rssiMin, point.noise, point.txRateMbps) = (nil, nil, nil, nil) }
            if noProbes.contains($0) { (point.latencyMs, point.loss, point.health) = (nil, nil, nil) }
            return point
        }, in: week, limit: 300)
        let silent = merged.filter { $0.rssi == nil }
        #expect(silent.map(\.at) == [date(200_010)] && silent.first?.seconds == 600)
        #expect(silent.first?.health != nil)
        #expect(merged.allSatisfy { $0.latencyMs != nil })
    }

    @Test func withoutRoomTheLongestBreaksStay() {
        // One pause of 15 seconds in every hour, and one of half an hour.
        let long = 300_000.0..<301_800.0
        let raw = points { long.contains($0) || $0.truncatingRemainder(dividingBy: 3600) == 1800 ? nil : good($0) }
        #expect(gaps(raw).count > 150)
        let merged = HistoryMerge.fit(raw, in: week, limit: 100)
        #expect(merged.count <= 100)
        #expect(gaps(merged).contains { $0.duration >= long.upperBound - long.lowerBound })
    }

    /// With points for some of the dips only, the days that have them look worse than the others.
    @Test func tooManyShortDipsAreLeftOutOnEveryDay() {
        let outage = 200_010.0..<200_190.0
        let merged = HistoryMerge.fit(points {
            guard outage.contains($0) || $0.truncatingRemainder(dividingBy: 1800) == 600 else { return good($0) }
            return HistoryPoint(at: date($0), seconds: 15, rssi: -60, rssiMin: -64, noise: -92, txRateMbps: 780, loss: 1, health: 0)
        }, in: week, limit: 500)
        // Half an hour for each point, and one more point on each side of the outage.
        #expect(merged.count == 336 + 2)
        #expect(merged.filter { $0.health == 0 }.map(\.at) == [date(200_010)])
        #expect(merged.allSatisfy { $0.health == 0 || ($0.health ?? 0) > 90 })
    }

    @Test(arguments: [15.0, 600, 1785]) func mergedPointsStayInPlaceWhileTheRangeMoves(by step: Double) {
        let raw = stride(from: 0, to: week.duration + step, by: 15).enumerated().map { index, offset in
            var point = good(offset)
            point.latencyMs = Double(index % 7)
            return point
        }
        func merged(from offset: Double) -> [HistoryPoint] {
            let range = DateInterval(start: date(offset), duration: week.duration)
            return HistoryMerge.fit(raw.filter { $0.at >= range.start && $0.at < range.end }, in: range, limit: 336)
        }
        let before = merged(from: 0), after = merged(from: step)
        #expect(before.count == 336 && after.count == 336)
        // The first bucket, which the range has begun to leave, joins the second. The last one is new.
        let others = before.dropFirst(2) == after.dropFirst().dropLast()
        #expect(others)
        #expect(after.first?.at == date(step) && after.first?.seconds == 3600 - step)
        #expect(after.last?.at == date(week.duration) && after.last?.seconds == step)
    }

    private static let roundLengths: [(duration: Double, limit: Int, length: Double)] = [
        (86_400, 288, 300), (604_800, 336, 1800), (604_800, 500, 1800), (604_800, 335, 3600),
        (604_800, 3, 3 * 86_400), (604_800, 1, 604_800),
    ]

    /// A range ends now, so it hardly ever begins together with a bucket. The limit still means
    /// what it says: 288 points of a day are 5 minutes each.
    @Test(arguments: roundLengths)
    func mergedPointsHaveRoundTimes(duration: Double, limit: Int, length: Double) {
        let range = DateInterval(start: date(437), duration: duration)
        let raw = stride(from: 450, to: 437 + duration, by: 15).map { good($0) }
        let merged = HistoryMerge.fit(raw, in: range, limit: limit)
        #expect(merged.count == min(limit, Int(duration / length) + 1))
        #expect(merged.first?.at == raw.first?.at)
        #expect(merged.dropFirst().allSatisfy {
            $0.at.timeIntervalSince1970.truncatingRemainder(dividingBy: length) == 0
        })
        #expect(merged.dropFirst().dropLast().allSatisfy { $0.seconds == length })
        #expect(merged.reduce(0) { $0 + $1.seconds } == raw.reduce(0) { $0 + $1.seconds })
    }

    @Test func randomHistoriesNeverExceedTheLimitOrLoseTime() {
        var random = HistoryTestRandom(state: 7)
        for round in 0..<60 {
            var raw: [HistoryPoint] = []
            var offset = Double(Int.random(in: 0..<400, using: &random)) * 15
            while offset < 40_000 {
                var point = good(offset)
                switch Int.random(in: 0..<20, using: &random) {
                case 0: offset += Double(Int.random(in: 1..<200, using: &random)) * 15
                case 1: (point.loss, point.health, point.latencyMs) = (1, 0, nil)
                case 2: (point.rssi, point.rssiMin, point.noise) = (nil, nil, nil)
                default: break
                }
                raw.append(point)
                offset += 15
            }
            raw.sort { $0.at < $1.at }
            raw = HistoryMerge.joinRepeated(raw).filter { $0.at < date(40_000) }
            let range = DateInterval(start: date(0), end: date(40_000))
            let limit = round < 10 ? round + 1 : Int.random(in: 1..<500, using: &random)
            let merged = HistoryMerge.fit(raw, in: range, limit: limit)
            #expect(!merged.isEmpty && merged.count <= limit)
            #expect(merged.first?.at == raw.first?.at)
            #expect(zip(merged, merged.dropFirst()).allSatisfy { $0.at.addingTimeInterval($0.seconds) <= $1.at })
            // Merged points cover all measured time. With room for every cut, they cover nothing else.
            let measured = raw.reduce(0) { $0 + $1.seconds }, covered = merged.reduce(0) { $0 + $1.seconds }
            #expect(covered >= measured)
            #expect(gaps(merged).allSatisfy { gap in gaps(raw).contains(gap) })
            if gaps(merged).count == gaps(raw).count { #expect(covered == measured) }
        }
    }

    @Test func repeatedBucketsBecomeOne() {
        var second = good(15)
        second.health = 49
        let joined = HistoryMerge.joinRepeated([good(0), good(15), second, good(30)])
        #expect(joined.map(\.at) == [date(0), date(15), date(30)])
        #expect(joined[1].health == 74 && joined[1].seconds == 15)
        #expect(HistoryMerge.joinRepeated([]).isEmpty)
    }
}

/// Repeatable random numbers, so that a failure can be reproduced.
struct HistoryTestRandom: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
