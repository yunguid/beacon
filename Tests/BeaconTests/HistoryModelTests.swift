#if os(macOS)
import AppKit
#endif
import Foundation
import Testing
@testable import Beacon

// Times are seconds from the start of the range, which is 08:00 on 15 January 2027 in UTC.
private let start = Date(timeIntervalSince1970: 1_800_000_000)
private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }
private func span(_ from: TimeInterval, _ to: TimeInterval) -> DateInterval { DateInterval(start: at(from), end: at(to)) }

private func calendar(_ zone: String) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: zone)!
    return calendar
}

/// One hour, unless a test says otherwise.
private func model(_ points: [HistoryPoint], _ events: [HistoryEvent] = [], range: HistoryRange = .hour,
                   length: TimeInterval = 3600) -> HistoryModel {
    HistoryModel(range: range, interval: DateInterval(start: start, duration: length), points: points, events: events,
                 calendar: calendar("UTC"), locale: Locale(identifier: "en_GB"))
}

/// Buckets without a gap between them.
private func buckets(_ times: Range<TimeInterval>, every step: TimeInterval = 60, rssi: Double? = -60,
                     latencyMs: Double? = 20, loss: Double? = 0, health: Double? = 98) -> [HistoryPoint] {
    stride(from: times.lowerBound, to: times.upperBound, by: step).map {
        HistoryPoint(at: at($0), seconds: step, rssi: rssi, rssiMin: rssi.map { $0 - 4 }, latencyMs: latencyMs,
                     loss: loss, health: health)
    }
}

private func down(_ times: Range<TimeInterval>, every step: TimeInterval = 60) -> [HistoryPoint] {
    buckets(times, every: step, latencyMs: nil, loss: 1, health: 0)
}

private func roam(_ seconds: TimeInterval) -> HistoryEvent {
    .roam(RoamEvent(at: at(seconds), ssid: "Example Network", fromBSSID: "02:00:00:00:00:01",
                    toBSSID: "02:00:00:00:00:02", rssiBefore: -80, rssiAfter: -55, fromChannel: 1, toChannel: 149))
}

private extension HistoryModel {
    func lines(_ kind: Kind) -> [Line] { metrics.first { $0.kind == kind }?.lines ?? [] }
    func axis(_ kind: Kind) -> Metric { metrics.first { $0.kind == kind }! }
    func tile(_ title: String) -> String? { tiles.first { $0.title == title }?.value }
    var parts: [[DateInterval]] { outages.map(\.parts) }
}

private extension HistoryModel.Line {
    /// Seconds from the start of the range.
    var times: [TimeInterval] { vertices.map { $0.at.timeIntervalSince(start) } }
    var values: [Double] { vertices.map(\.value) }
}

// MARK: - Lines

@Suite struct HistoryLineTests {
    @Test func aLineBreaksWhereBucketsAreMissing() {
        let model = model(buckets(0..<600) + buckets(1200..<3600))
        let lines = model.lines(.signal)
        #expect(lines.count == 2)
        #expect(lines.map { $0.times.first } == [0, 1200])
        #expect(lines.map { $0.times.last } == [600, 3600])
    }

    @Test func aValueThatIsNilBreaksOnlyItsOwnLine() {
        let model = model(buckets(0..<1200) + buckets(1200..<1260, latencyMs: nil) + buckets(1260..<3600))
        #expect(model.lines(.signal).count == 1)
        #expect(model.lines(.latency).map { $0.times.last } == [1200, 3600])
    }

    @Test func aPauseShorterThanHalfABucketIsNotAGap() {
        #expect(model(buckets(0..<600) + buckets(625..<3625)).lines(.latency).count == 1)
        #expect(model(buckets(0..<600) + buckets(635..<3635)).lines(.latency).count == 2)
    }

    @Test func equalBucketsGiveALineFromMiddleToMiddleThatFillsTheMeasuredTime() {
        let line = model(buckets(0..<180)).lines(.latency).first
        // The first and the last bucket also reach their outer edge.
        #expect(line?.times == [0, 30, 90, 150, 180])
    }

    @Test func aShortOutageBesideLongBucketsStaysNarrow() {
        let points = buckets(0..<600, every: 600) + down(600..<660) + buckets(660..<1260, every: 600)
        let line = model(points).lines(.loss).first
        #expect(line?.times == [0, 570, 630, 690, 1260])
        #expect(line?.values == [0, 0, 100, 0, 0])
    }

    @Test func aSingleBucketIsAShortLevelLine() {
        let line = model(buckets(600..<660)).lines(.signal).first
        #expect(line?.times == [600, 660])
        #expect(line?.values == [-60, -60])
        #expect(line?.vertices.map(\.low) == [-64, -64])
    }

    /// Swift Charts on macOS 27 loses lines whose points share an identifier.
    @Test func noTwoVerticesOfAChartShareAnIdentifier() {
        let model = model(buckets(0..<600) + buckets(1200..<1800) + buckets(2400..<2460))
        for metric in model.metrics {
            let ids = metric.lines.flatMap(\.vertices).map(\.id)
            #expect(metric.lines.count == 3)
            #expect(Set(ids).count == ids.count)
        }
    }

    @Test func bucketsThatOverlapAfterAClockChangeCountOnce() {
        let model = model(buckets(0..<1200) + buckets(1170..<3570))
        #expect(model.summary.measured == 3570)
        let times = model.lines(.signal).flatMap(\.times)
        #expect(times == times.sorted())
    }

    @Test func bucketsAreCutToTheRangeAndEmptyOnesAreGaps() {
        let nothing = HistoryPoint(at: at(600), seconds: 60)
        let model = model(buckets(-30..<600, every: 30) + [nothing] + buckets(660..<3660, every: 100))
        #expect(model.lines(.signal).map { $0.times.first } == [0, 660])
        #expect(model.lines(.signal).last?.times.last == 3600)
        #expect(model.summary.measured == 3540)
    }
}

// MARK: - Outages

@Suite struct HistoryOutageTests {
    private let hour = buckets(0..<2400) + down(2400..<2520) + buckets(2520..<3600)

    @Test func anOutageLastsFromItsStartToItsEnd() {
        let model = model(hour, [.outageStarted(at: at(2410), location: .router), .outageEnded(at: at(2505))])
        #expect(model.outages == [.init(start: at(2410), end: at(2505), location: .router, isGoing: false,
                                        parts: [span(2410, 2505)])])
        #expect(model.summary.offline == 95)
        #expect(model.summary.onlineShare == 1 - 95.0 / 3600)
        #expect(model.rows.map(\.title) == ["Outage: router"])
        #expect(model.rows.map(\.detail) == ["Until 08:41 · 1 min 35 s"])
    }

    @Test func anOutageThatBeganEarlierCountsFromTheStartOfTheRange() {
        let events: [HistoryEvent] = [.outageStarted(at: at(-7200), location: .internet), .outageEnded(at: at(300))]
        let model = model(down(0..<300) + buckets(300..<3600), events)
        #expect(model.parts == [[span(0, 300)]])
        #expect(model.outages.first?.start == at(-7200))
        // Nothing was read before the range, so no length is given.
        #expect(model.rows.first.map { [$0.time, $0.detail] } == ["06:00", "Until 08:05"])
    }

    @Test func anEndWithoutAStartMeansThatTheOutageBeganEarlier() {
        let model = model(down(0..<300) + buckets(300..<3600), [.outageEnded(at: at(300)), .outageEnded(at: at(900))])
        #expect(model.outages == [.init(start: nil, end: at(300), location: nil, isGoing: false, parts: [span(0, 300)])])
        #expect(model.rows.first?.time == "Before 08:00")
    }

    @Test func anOutageWithoutAnEndGoesOnUntilNow() {
        // The newest bucket is not stored yet.
        let model = model(buckets(0..<3000) + down(3000..<3580, every: 20),
                          [roam(3300), .outageStarted(at: at(3010), location: .wifi)].sorted { $0.at < $1.at })
        #expect(model.outages.map(\.isGoing) == [true])
        #expect(model.parts == [[span(3010, 3600)]])
        #expect(model.summary.measuredShare == 1)
        // It comes first although the roam is newer.
        #expect(model.rows.map(\.kind) == [.outage, .roam])
        #expect(model.rows.first?.detail == "Still going · 9 min 50 s")
    }

    @Test func anOutageThatHasJustBegunCountsBeforeItsFirstBucketIsStored() {
        let model = model(buckets(0..<3540), [.outageStarted(at: at(3570), location: .internet)])
        #expect(model.outages.map(\.isGoing) == [true])
        #expect(model.summary.offline == 30)
    }

    /// In a day or a week, the bucket in which an outage begins also holds good seconds.
    @Test func aYoungOutageInAMergedBucketStillGoesOn() {
        let first = HistoryPoint(at: at(81_000), seconds: 300, latencyMs: 20, loss: 0.97, health: 2)
        let model = model(buckets(0..<81_000, every: 405) + [first],
                          [.outageStarted(at: at(81_010), location: .internet)], range: .day, length: 81_320)
        #expect(model.outages.map(\.isGoing) == [true])
        #expect(model.parts == [[span(81_010, 81_320)]])
    }

    @Test func anOutageCanBeginInGoodBuckets() {
        let model = model(buckets(0..<3030, every: 30) + down(3030..<3600, every: 30),
                          [.outageStarted(at: at(2995), location: .internet)])
        #expect(model.outages.map(\.isGoing) == [true])
        #expect(model.parts == [[span(2995, 3600)]])
    }

    @Test func anOutageGoesOnAfterASleep() {
        let model = model(buckets(0..<660) + down(2700..<3600), [.outageStarted(at: at(650), location: .internet)])
        #expect(model.outages.map(\.isGoing) == [true])
        #expect(model.parts == [[span(650, 660), span(2700, 3600)]])
        #expect(model.rows.first?.detail == "Still going · 15 min 10 s measured")
    }

    @Test func theFirstReadingsOfAnOutageCanBeMixed() {
        // The app was opened in an outage. Health is unknown, then falls, and is 0 once it is confirmed.
        let first = [nil, 78, 59, 33].enumerated().map { index, health in
            HistoryPoint(at: at(3000 + Double(index) * 15), seconds: 15, latencyMs: index == 1 ? 900 : nil,
                         loss: 0.9, health: health)
        }
        let model = model(buckets(0..<2400) + first + down(3060..<3600, every: 15),
                          [.outageStarted(at: at(3005), location: .internet)])
        #expect(model.outages.map(\.isGoing) == [true])
        #expect(model.parts == [[span(3005, 3600)]])
    }

    @Test func anOutageWhoseEndWasNotSeenCountsOnlyWhileNothingWorked() {
        // The app was closed from 900 to 1500, and then the internet worked.
        let model = model(buckets(0..<600) + down(600..<900) + buckets(1500..<3600),
                          [.outageStarted(at: at(610), location: .internet)])
        #expect(model.outages == [.init(start: at(610), end: nil, location: .internet, isGoing: false,
                                        parts: [span(610, 900)])])
        #expect(model.rows.first?.detail == "End not recorded · 4 min 50 s measured")
    }

    @Test func anOutageIsOverAsSoonAsAnythingWorksAgain() {
        // The app was closed for a moment, so the end is missing. The newest readings are good.
        let model = model(buckets(0..<600) + down(600..<3540) + buckets(3560..<3580, every: 20),
                          [.outageStarted(at: at(610), location: .internet)])
        #expect(model.outages.map(\.isGoing) == [false])
        #expect(model.parts == [[span(610, 3540)]])
    }

    /// The app was closed in an outage. When it was opened again, replies came, but slowly.
    @Test(arguments: [buckets(1500..<2400), []]) func aPoorConnectionAfterAnUnseenEndIsNoOutage(_ good: [HistoryPoint]) {
        let poor = buckets(2400..<3600, latencyMs: 700, loss: 0.2, health: 5)
        let model = model(buckets(0..<600) + down(600..<900) + good + poor,
                          [.outageStarted(at: at(610), location: .internet)])
        #expect(model.outages.map(\.isGoing) == [false])
        #expect(model.parts == [[span(610, 900)]])
    }

    @Test func pingsCanAnswerInAnOutage() {
        let noNames = buckets(3000..<3600, health: 0)
        let model = model(buckets(0..<3000) + noNames, [.outageStarted(at: at(3010), location: .dns)])
        #expect(model.outages.map(\.isGoing) == [true])
        #expect(model.parts == [[span(3010, 3600)]])
    }

    @Test func openingTheAppAgainInAnOutageDoesNotCountItTwice() {
        let model = model(buckets(0..<600) + down(600..<900) + down(930..<3600, every: 30),
                          [.outageStarted(at: at(610), location: .unknown), .outageStarted(at: at(960), location: .router)])
        #expect(model.outages == [.init(start: at(610), end: nil, location: .router, isGoing: true,
                                        parts: [span(610, 900), span(930, 3600)])])
    }

    @Test func aStartAfterALongPauseIsAnotherOutage() {
        // Nobody knows what happened between 900 and 1500.
        let model = model(buckets(0..<600) + down(600..<900) + down(1500..<3600),
                          [.outageStarted(at: at(610), location: .wifi), .outageStarted(at: at(1560), location: .wifi)])
        #expect(model.outages.map(\.isGoing) == [false, true])
        #expect(model.outages.map(\.start) == [at(610), at(1560)])
        #expect(model.summary.offline == 290 + 2100)
    }

    @Test func aMacThatSleepsInAnOutageLeavesAHole() {
        let model = model(buckets(0..<600) + down(600..<900) + down(2700..<3000) + buckets(3000..<3600),
                          [.outageStarted(at: at(600), location: .internet), .outageEnded(at: at(3000))])
        #expect(model.parts == [[span(600, 900), span(2700, 3000)]])
        #expect(model.shades == [span(600, 900), span(2700, 3000)])
        #expect(model.summary.offline == 600)
        #expect(model.summary.measuredShare == 0.5)
        #expect(model.rows.first?.detail == "Until 08:50 · 10 min measured")
    }

    @Test func aPoorConnectionBeforeALateStartIsNoOutage() {
        let model = model(buckets(0..<1200, health: 30) + down(1200..<1500) + buckets(1500..<3600),
                          [.outageStarted(at: at(1290), location: .internet), .outageEnded(at: at(1500))])
        #expect(model.parts == [[span(1290, 1500)]])
    }

    @Test func outagesOutsideTheRangeAreLeftOut() {
        let model = model(buckets(0..<3600), [
            .outageStarted(at: at(-900), location: .wifi), .outageEnded(at: at(-600)),
            .outageStarted(at: at(-500), location: .wifi), roam(100),
        ])
        #expect(model.outages.isEmpty)
        #expect(model.summary.onlineShare == 1)
    }

    @Test func aShortOutageStaysVisibleInALongRange() {
        let week: TimeInterval = 604_800
        let model = model(buckets(0..<week, every: 1800), [
            .outageStarted(at: at(100_000), location: .wifi), .outageEnded(at: at(100_010)),
            .outageStarted(at: at(101_000), location: .wifi), .outageEnded(at: at(101_010)),
            .outageStarted(at: at(week - 20), location: .wifi), .outageEnded(at: at(week - 10)),
        ], range: .week, length: week)
        let smallest = week * Configuration.historyWindow.smallestMark
        // The first two would overlap, so they are one shade.
        #expect(model.shades.count == 2)
        #expect(model.shades.allSatisfy { $0.duration >= smallest && $0.start >= start && $0.end <= at(week) })
        #expect(model.shades.first.map { $0.contains(at(100_005)) && $0.contains(at(101_005)) } == true)
        // The width is only for the eye.
        #expect(model.summary.offline == 30)
        #expect(model.summary.outages == 3)
    }
}

// MARK: - Summary and texts

@Suite struct HistorySummaryTests {
    @Test func timeThatWasNotMeasuredIsNeitherOnlineNorOffline() {
        // The Mac slept in the second half hour.
        let asleep = model(buckets(0..<1800))
        #expect(asleep.summary.measuredShare == 0.5)
        #expect(asleep.summary.onlineShare == 1)
        #expect(asleep.summary.coverage.contains("50%"))
        // Neither the newest bucket nor the first one, which began before the range, is missing.
        let awake = model(buckets(10..<3570, every: 20))
        #expect(awake.summary.measuredShare == 1)
        #expect(awake.summary.coverage == "Measured for the whole time.")
    }

    @Test func onlineIsAShareOfTheMeasuredTimeOnly() {
        // Three of the 30 measured minutes were an outage. Then the Mac slept.
        let model = model(buckets(0..<600) + down(600..<780) + buckets(780..<1800),
                          [.outageStarted(at: at(600), location: .internet), .outageEnded(at: at(780))])
        #expect(model.summary.measured == 1800)
        #expect(model.summary.offline == 180)
        #expect(model.tile("Online") == "90%")
    }

    @Test func nothingMeasuredIsNotZero() {
        let empty = model([])
        #expect(empty.isEmpty)
        #expect(empty.summary.onlineShare == nil)
        #expect(empty.summary.coverage.contains("not measured"))
        #expect(empty.tiles.allSatisfy { $0.value == "Not measured" })
        // Only the radio was read, so nothing is known about the internet.
        let wifiOnly = model(buckets(0..<3600, latencyMs: nil, loss: nil, health: nil))
        #expect(!wifiOnly.isEmpty)
        #expect(wifiOnly.tiles.map(\.value) == ["Not measured", "Not measured", "Not measured", "-64 dBm", "0"])
        // And the other way round on a cable.
        let cable = model(buckets(0..<3600, rssi: nil))
        #expect(cable.tiles.map(\.value) == ["100%", "0", "20ms", "Not measured", "Not measured"])
    }

    @Test func latencyCountsForAsLongAsItWasMeasured() {
        // Five short buckets, one that is six times as long as all of them, and a slow one.
        let model = model(buckets(0..<300, latencyMs: 10) + buckets(300..<2100, every: 1800, latencyMs: 20)
                          + buckets(2100..<2160, latencyMs: 300))
        #expect(model.summary.medianLatencyMs == 20)
    }

    @Test func countsRoamsAndFindsTheWeakestReading() {
        let model = model(buckets(0..<1800) + buckets(1800..<3600, rssi: -78), [roam(-10), roam(100), roam(200)])
        #expect(model.summary.roams == 2)
        #expect(model.summary.weakestSignal == -82)
        #expect(model.tiles.first { $0.title == "Weakest signal" }?.detail == "Weak")
    }

    @Test func roamsThatShareAPlaceAreDrawnOnceAndCountedAll() {
        // An hour has room for one rule in 14.4 seconds.
        let roams = (0..<10).map { roam(Double($0) * 10) }
        let model = model(buckets(0..<3600), roams + [.networkChanged(at: at(95), name: nil)])
        #expect(model.markers.filter { $0.kind == .roam }.map(\.at) == [0, 20, 40, 60, 80].map(at))
        #expect(model.markers.filter { $0.kind == .networkChange }.map(\.at) == [at(95)])
        #expect(model.summary.roams == 10)
    }

    @Test func listsTheNewestEventsFirstAndCountsTheRest() {
        let model = model(buckets(0..<3600), (0..<25).map { roam(Double($0) * 60) }
                          + [.networkChanged(at: at(1800), name: "Example Network"), .networkChanged(at: at(1860), name: nil)])
        #expect(model.rows.count == 20)
        #expect(model.unlistedEvents == 7)
        #expect(model.rows.prefix(3).map(\.title)
            == ["Network changed", "Network changed to Example Network", "Roam on Example Network"])
        #expect(model.rows[2].detail == "Channel 1 to 149 · -80 to -55 dBm")
        #expect(model.rows.map(\.time).prefix(3) == ["08:31", "08:30", "08:24"])
    }

    @Test func aRoamWithoutValuesHasNoDetail() {
        let event = RoamEvent(at: at(60), ssid: "Example Network", fromBSSID: "02:00:00:00:00:01",
                              toBSSID: "02:00:00:00:00:02", rssiBefore: -70, toChannel: 36)
        #expect(model(buckets(0..<3600), [.roam(event)]).rows.map(\.detail) == [""])
    }

    @Test func percentNeverRoundsUpToAll() {
        let expected: [(Double, String)] = [(1, "100%"), (0.99999, "99.9%"), (0.57, "57%"), (0.285, "28.5%"),
                                            (0.04, "4%"), (0.0004, "under 0.1%"), (0, "0%")]
        for (share, text) in expected { #expect(HistoryText.percent(share) == text) }
    }

    @Test func durationsHaveTwoUnits() {
        let expected: [(TimeInterval, String)] = [
            (0.4, "under 1 s"), (45, "45 s"), (80, "1 min 20 s"), (120, "2 min"), (3645, "1 h"),
            (7500, "2 h 5 min"), (93_600, "1 d 2 h"),
        ]
        for (seconds, text) in expected { #expect(HistoryText.duration(seconds) == text) }
    }

    @Test func measuredShareStaysFiniteInShortOrEmptyIntervals() {
        let allowance = Configuration.historyWindow.edgeAllowance
        let zero = model([], length: 0)
        #expect(zero.summary.measuredShare.isFinite)
        #expect((0...1).contains(zero.summary.measuredShare))
        #expect(zero.summary.measuredShare == 0)

        let short = model(buckets(40..<60, every: 20), length: allowance * 1.5)
        #expect(short.summary.measuredShare.isFinite)
        #expect((0...1).contains(short.summary.measuredShare))
        #expect(short.summary.measuredShare == 1)

        let exactTwoAllowances = model(buckets(55..<65, every: 10), length: allowance * 2)
        #expect(exactTwoAllowances.summary.measuredShare.isFinite)
        #expect((0...1).contains(exactTwoAllowances.summary.measuredShare))
        #expect(exactTwoAllowances.summary.measuredShare == 1)

        let unmeasuredShort = model([], length: allowance)
        #expect(unmeasuredShort.summary.measuredShare.isFinite)
        #expect((0...1).contains(unmeasuredShort.summary.measuredShare))
        #expect(unmeasuredShort.summary.measuredShare == 0)
    }
}

// MARK: - Axes and pointer

@Suite struct HistoryAxisTests {
    @Test func theSignalAxisHoldsAllReadingsAndNamesTheLimits() {
        let usual = model(buckets(0..<3600)).axis(.signal)
        #expect(usual.domain == -90 ... -40)
        #expect(usual.marks == [-90, -40])
        #expect(usual.limits.map(\.label) == ["Excellent", "Good", "Fair"])
        #expect(usual.limits.map(\.value) == [-55, -67, -75])
        #expect(usual.position(of: -65) == 0.5)
        // The weakest reading counts, not only the average.
        #expect(model(buckets(0..<3600, rssi: -89)).axis(.signal).domain == -100 ... -40)
        #expect(model(buckets(0..<3600, rssi: -31)).axis(.signal).domain == -90 ... -30)
    }

    @Test func latencyAndLossBeginAtZeroAndEndAtARoundValue() {
        func latencyTop(_ ms: Double) -> Double { model(buckets(0..<3600, latencyMs: ms)).axis(.latency).domain.upperBound }
        #expect([12, 49, 110, 700, 960].map(latencyTop) == [50, 60, 150, 800, 1500])
        func lossTop(_ loss: Double) -> Double { model(buckets(0..<3600, loss: loss)).axis(.loss).domain.upperBound }
        #expect([0, 0.1, 0.11, 0.8, 0.81, 1].map(lossTop) == [10, 10, 20, 80, 100, 100])
        #expect(model(buckets(0..<3600)).axis(.latency).marks == [0, 25, 50])
    }

    @Test func anEmptyChartHasAnAxisAndTellsWhyItIsEmpty() {
        for metric in model([]).metrics {
            #expect(metric.lines.isEmpty)
            #expect(metric.domain.lowerBound < metric.domain.upperBound)
            #expect(metric.note == "Not measured")
        }
        // A cable, and no answer for the whole hour.
        let outage = model(buckets(0..<3600, rssi: nil, latencyMs: nil, loss: 1, health: 0))
        #expect(outage.metrics.map(\.note) == ["Not measured", "No reply", nil])
        // Nothing was lost, so the missing latency does not mean that the internet was silent.
        #expect(model(buckets(0..<3600, latencyMs: nil)).metrics.map(\.note) == [nil, "Not measured", nil])
        #expect(model(buckets(0..<3600, latencyMs: nil)).tile("Median latency") == "Not measured")
        #expect(model(buckets(0..<3600)).metrics.allSatisfy { $0.note == nil })
    }

    @Test func thePointerIsOnTheTimeAxisOnlyBetweenTheLabels() {
        let layout = HistoryLayout(numbers: 40, names: 50, gap: 5)
        // The charts are 100 points wide here.
        #expect([45, 70, 145].map { layout.place(ofX: $0, inWidth: 200) } == [0, 0.25, 1])
        #expect([0, 44, 146, 200].allSatisfy { layout.place(ofX: $0, inWidth: 200) == nil })
    }

    @Test func thePointerReturnsNilWhenThePlotHasNoWidth() {
        let layout = HistoryLayout(numbers: 40, names: 50, gap: 5)
        for width in [0.0, 50.0, 99.0, 100.0] {
            for x in [-10.0, 0.0, 45.0, width] {
                #expect(layout.place(ofX: x, inWidth: width) == nil, "x=\(x) width=\(width)")
            }
        }
        #expect(HistoryLayout().place(ofX: 0, inWidth: 0) == nil)
    }

    @Test func chartsGrowWithTheWindowWithinLimits() {
        #expect([400, 780, 2000].map(HistoryLayout().chartHeight(inPage:)) == [90, 150, 240])
    }

    @Test func ticksStandAtRoundTimesOfTheLocalClock() throws {
        func ticks(_ range: HistoryRange, until end: String, in zone: String) throws -> [HistoryModel.Tick] {
            let end = try Date(end, strategy: .iso8601)
            let interval = DateInterval(start: end.addingTimeInterval(-Configuration.historyWindow[range].length), end: end)
            return HistoryClock(now: end, calendar: calendar(zone), locale: Locale(identifier: "en_GB"))
                .ticks(in: interval, for: range)
        }
        // Kathmandu is 5 hours and 45 minutes ahead. A label at the edge would be cut off.
        #expect(try ticks(.hour, until: "2027-01-15T08:16:00Z", in: "Asia/Kathmandu").map(\.label)
            == ["13:10", "13:20", "13:30", "13:40", "13:50"])
        // This night had 23 hours, so 00:00 to 04:00 took only three of them.
        #expect(try ticks(.day, until: "2027-03-28T12:00:00Z", in: "Europe/Berlin").map(\.label)
            == ["16:00", "20:00", "00:00", "04:00", "08:00", "12:00"])
        let week = try ticks(.week, until: "2027-03-31T12:00:00Z", in: "Europe/Berlin")
        #expect(week.count == 7)
        #expect(week.allSatisfy { calendar("Europe/Berlin").component(.hour, from: $0.at) == 0 })
        #expect(week.first?.label.contains("25") == true)
    }

    @Test func thePointerFindsTheNearestBucket() {
        let model = model(buckets(0..<600) + buckets(3000..<3600, every: 15))
        let readout = model.readout(at: 130.0 / 3600)
        #expect(readout.at == at(150))
        #expect(readout.text(.signal) == "08:02 to 08:03 · -60 dBm, lowest -64 dBm")
        #expect(readout.text(.latency) == "08:02 to 08:03 · 20ms")
        #expect(readout.text(.loss) == "08:02 to 08:03 · 0%")
        #expect(model.readout(at: 3010.0 / 3600).time == "08:50:00")
        // Close to the edge of the gap, and beyond both ends of the chart.
        #expect(model.readout(at: 620.0 / 3600).at == at(570))
        #expect(model.readout(at: -1).at == at(30))
        #expect(model.readout(at: 2).at == at(3592.5))
    }

    @Test func thePointerFindsNoValueInAGap() {
        let readout = model(buckets(0..<600) + buckets(3000..<3600)).readout(at: 0.5)
        #expect(readout.at == at(1800))
        #expect(readout.point == nil)
        #expect(HistoryModel.Kind.allCases.map(readout.text) == Array(repeating: "08:30 · Not measured", count: 3))
        #expect(model([]).readout(at: 0.5).point == nil)
    }

    @Test func thePointerNamesAnOutage() {
        let model = model(buckets(0..<2400) + down(2400..<2520) + buckets(2520..<3600),
                          [.outageStarted(at: at(2400), location: .internet), .outageEnded(at: at(2520))])
        #expect(model.readout(at: 2430.0 / 3600).text(.latency) == "08:40 to 08:41 · Outage · No reply")
        #expect(model.readout(at: 2430.0 / 3600).text(.loss) == "08:40 to 08:41 · Outage · 100%")
        // The next bucket only touches it.
        #expect(!model.readout(at: 2550.0 / 3600).isOutage)
    }

    @Test func timesOfAnotherDayHaveADate() {
        let clock = HistoryClock(now: at(0), calendar: calendar("UTC"), locale: Locale(identifier: "en_GB"))
        #expect(clock.moment(at(-3600)) == "07:00")
        let yesterday = clock.moment(at(-86_400))
        #expect(yesterday.contains("14") && yesterday.contains("Jan") && yesterday.contains("08:00"))
        // The row of an outage has the date of its start already.
        #expect(clock.moment(at(-86_400), near: at(-90_000)) == "08:00")
        #expect(clock.moment(at(0), near: at(-90_000)).contains("15"))
        #expect(clock.period(span(-86_400, -86_385)).hasSuffix("08:00:00"))
        #expect(clock.period(span(-86_400, -86_000)).hasSuffix("08:00 to 08:06"))
    }
}

// MARK: - Reading

/// `Thread.isMainThread` does not tell on Linux, where other threads serve the main queue.
private enum MainQueue {
    private static let key = DispatchSpecificKey<Bool>()
    private static let mark: Void = DispatchQueue.main.setSpecific(key: key, value: true)
    static var isCurrent: Bool { _ = mark; return DispatchQueue.getSpecific(key: key) == true }
}

/// Keeps what it was asked. The feed reads from another queue, so a lock guards it.
private final class StubHistory: HistoryReading, @unchecked Sendable {
    struct Failure: LocalizedError { var errorDescription: String? { "The disk is gone." } }

    private let lock = NSLock()
    private let points: [HistoryPoint]
    private let events: [HistoryEvent]
    private var _queries: [(range: DateInterval, maxPoints: Int?, onMain: Bool)] = []
    private var _fails = false

    init(_ points: [HistoryPoint] = [], _ events: [HistoryEvent] = []) {
        self.points = points
        self.events = events
    }

    var queries: [(range: DateInterval, maxPoints: Int?, onMain: Bool)] { lock.withLock { _queries } }
    var fails: Bool {
        get { lock.withLock { _fails } }
        set { lock.withLock { _fails = newValue } }
    }

    func points(in range: DateInterval, maxPoints: Int) throws -> [HistoryPoint] {
        try note(range, maxPoints)
        return points.filter { $0.at >= range.start && $0.at < range.end }
    }

    func events(in range: DateInterval) throws -> [HistoryEvent] {
        try note(range, nil)
        return events.filter { $0.at >= range.start && $0.at < range.end }
    }

    private func note(_ range: DateInterval, _ maxPoints: Int?) throws {
        lock.withLock { _queries.append((range, maxPoints, MainQueue.isCurrent)) }
        if fails { throw Failure() }
    }
}

@Suite struct HistoryReadTests {
    @Test func readsTheLengthOfTheRangeOnce() throws {
        let history = StubHistory(buckets(0..<3600))
        for range in HistoryRange.allCases {
            let before = history.queries.count
            let model = try HistoryModel.read(range, from: history, now: at(3600))
            let length = Configuration.historyWindow[range].length
            #expect(model.interval == DateInterval(start: at(3600 - length), end: at(3600)))
            #expect(history.queries.dropFirst(before).map(\.maxPoints) == [Configuration.historyWindow[range].maxPoints, nil])
        }
    }

    @Test func looksFurtherBackOnlyInAnOutage() throws {
        // The outage began two hours before the range and has left no event in it.
        let history = StubHistory(down(-7200..<3600), [.outageStarted(at: at(-7200), location: .internet)])
        let model = try HistoryModel.read(.hour, from: history, now: at(3600))
        #expect(model.outages == [.init(start: at(-7200), end: nil, location: .internet, isGoing: true, parts: [span(0, 3600)])])
        #expect(model.summary.onlineShare == 0)
        #expect(model.tile("Median latency") == "No reply")
        #expect(history.queries.count == 4)
    }

    @Test func anEndInTheRangeFindsItsStartBeforeIt() throws {
        let history = StubHistory(buckets(0..<3600), [
            .outageStarted(at: at(-9000), location: .wifi), .outageEnded(at: at(-8000)),
            .outageStarted(at: at(-600), location: .router), roam(-300), .outageEnded(at: at(5)),
        ])
        let model = try HistoryModel.read(.hour, from: history, now: at(3600))
        #expect(model.outages == [.init(start: at(-600), end: at(5), location: .router, isGoing: false, parts: [span(0, 5)])])
    }

    /// Heavy loss alone can bring health to 0.
    @Test func aVeryPoorConnectionIsNoOutageWithoutAnEvent() throws {
        let poor = buckets(-7200..<3600, latencyMs: 700, loss: 0.5, health: 0)
        let ended: [HistoryEvent] = [.outageStarted(at: at(-9000), location: .wifi), .outageEnded(at: at(-8000))]
        for events in [[], ended] {
            let model = try HistoryModel.read(.hour, from: StubHistory(poor, events), now: at(3600))
            #expect(model.outages.isEmpty)
            #expect(model.summary.onlineShare == 1)
        }
    }

    @Test func anOutageWhoseEndWasNotSeenDoesNotComeBackDaysLater() throws {
        // The app was closed in an outage. It worked for a day, and now the connection is poor.
        let points = down(-100_200 ..< -99_000) + buckets(-90_000 ..< -600, every: 600)
            + buckets(-600..<3600, latencyMs: 700, loss: 0.5, health: 0)
        let history = StubHistory(points, [.outageStarted(at: at(-100_200), location: .internet)])
        #expect(try HistoryModel.read(.hour, from: history, now: at(3600)).outages.isEmpty)
        // The week still shows it.
        let week = try HistoryModel.read(.week, from: history, now: at(3600))
        #expect(week.outages.map(\.parts) == [[span(-100_200, -99_000)]])
        #expect(week.outages.map(\.isGoing) == [false])
    }

    @Test func anOutageIsFoundWhenTheMacWakesInIt() throws {
        // After a wake, health is not calibrated for some seconds.
        let calibrating = buckets(1800..<1860, latencyMs: nil, loss: 1, health: nil)
        let history = StubHistory(calibrating + down(1860..<3600), [.outageStarted(at: at(-60), location: .router)])
        let model = try HistoryModel.read(.hour, from: history, now: at(3600))
        #expect(model.outages.map(\.start) == [at(-60)])
        #expect(model.parts == [[span(1800, 3600)]])
    }

    @Test func anErrorReachesTheCaller() {
        let history = StubHistory()
        history.fails = true
        #expect(throws: StubHistory.Failure.self) { try HistoryModel.read(.hour, from: history, now: at(0)) }
    }

    @Test(arguments: HistoryRange.allCases) func sampleHistoryFillsEveryRange(_ range: HistoryRange) throws {
        let model = try HistoryModel.read(range, from: SampleHistory(), now: at(0))
        let hours = Int(Configuration.historyWindow[range].length / 3600)
        #expect(model.summary.outages == hours)
        #expect(model.summary.roams == hours)
        #expect(model.summary.offline == Double(hours) * 120)
        #expect(model.summary.measuredShare == 1)
        #expect(model.metrics.allSatisfy { !$0.lines.isEmpty })
        #expect(model.ticks.count >= 5)
    }
}

// MARK: - Feed

/// Runs reads and timers when the test says so.
@MainActor private final class ManualRunner {
    private(set) var now = start
    private(set) var reads: [(work: () -> HistoryFeed.Outcome, done: (HistoryFeed.Outcome) -> Void)] = []
    private var timers: [Int: (due: Date, fire: () -> Void)] = [:]
    private var timerCount = 0

    /// Seconds until each timer fires.
    var waits: [TimeInterval] { timers.values.map { $0.due.timeIntervalSince(now) } }

    var runner: HistoryFeed.Runner {
        .init(now: { self.now }, read: { work, done in self.reads.append((work, done)) }, after: { delay, fire in
            self.timerCount += 1
            let id = self.timerCount
            self.timers[id] = (self.now.addingTimeInterval(delay), fire)
            return { self.timers[id] = nil }
        })
    }

    func finishRead() {
        let read = reads.removeFirst()
        read.done(read.work())
    }

    func pass(_ seconds: TimeInterval) {
        now = now.addingTimeInterval(seconds)
        for (id, timer) in timers where timer.due <= now {
            timers[id] = nil
            timer.fire()
        }
    }
}

private extension HistoryFeed.Content {
    var model: HistoryModel? { if case .ready(let model) = self { return model } else { return nil } }
}

@Suite @MainActor struct HistoryFeedTests {
    private let system = ManualRunner()
    private let history = StubHistory(buckets(-7200..<7200))

    private func openFeed() -> HistoryFeed {
        let feed = HistoryFeed(history: history, runner: system.runner)
        feed.setVisible(true)
        return feed
    }

    @Test(arguments: HistoryRange.allCases) func readsAtOnceAndThenAtTheIntervalOfTheRange(_ range: HistoryRange) {
        let feed = HistoryFeed(history: history, runner: system.runner)
        feed.select(range)
        #expect(system.reads.isEmpty)
        feed.setVisible(true)
        #expect(feed.content == .loading)
        system.finishRead()
        #expect(feed.content.model?.range == range)
        let refresh = Configuration.historyWindow[range].refresh
        #expect(system.waits == [refresh])
        system.pass(refresh - 1)
        #expect(system.reads.isEmpty)
        system.pass(1)
        #expect(system.reads.count == 1)
        system.finishRead()
        #expect(feed.content.model?.interval.end == system.now)
    }

    @Test func aHiddenWindowReadsNothing() {
        let feed = openFeed()
        system.finishRead()
        system.pass(10)
        feed.setVisible(false)
        #expect(system.waits.isEmpty)
        // Still fresh when it comes back: only the rest of the pause remains.
        feed.setVisible(true)
        #expect(system.reads.isEmpty)
        #expect(system.waits == [20])
        feed.setVisible(false)
        system.pass(3600)
        #expect(system.reads.isEmpty)
        feed.setVisible(true)
        #expect(system.reads.count == 1)
    }

    @Test func aResultOfAnotherRangeIsDroppedAndOnlyOneReadRunsAtATime() {
        let feed = openFeed()
        feed.select(.week)
        feed.select(.day)
        #expect(system.reads.count == 1)
        system.finishRead()
        #expect(feed.content == .loading)
        #expect(system.reads.count == 1)
        system.finishRead()
        #expect(feed.content.model?.range == .day)
        #expect(system.reads.isEmpty)
        #expect(system.waits == [120])
    }

    @Test func thePictureStaysUntilTheNextRangeIsRead() {
        let feed = openFeed()
        system.finishRead()
        var changes = 0
        feed.onChange = { changes += 1 }
        feed.select(.week)
        #expect(feed.range == .week)
        #expect(feed.content.model?.range == .hour)
        system.finishRead()
        #expect(feed.content.model?.range == .week)
        #expect(changes == 2)
    }

    @Test func closingDropsTheDataTheTimerAndALateResult() {
        let feed = openFeed()
        system.finishRead()
        system.pass(30)
        #expect(system.reads.count == 1)
        feed.close()
        #expect(feed.content == .loading)
        system.finishRead()
        #expect(feed.content == .loading)
        #expect(system.waits.isEmpty)
        // A late message about the window must not wake it again.
        feed.setVisible(false)
        feed.setVisible(true)
        #expect(system.reads.isEmpty)
    }

    @Test func aFailureIsShownAndTriedAgainSoon() {
        let feed = HistoryFeed(history: history, runner: system.runner)
        feed.select(.week)
        history.fails = true
        feed.setVisible(true)
        system.finishRead()
        #expect(feed.content == .failed("The disk is gone."))
        #expect(system.waits == [30])
        history.fails = false
        feed.reload()
        #expect(feed.content == .loading)
        #expect(system.waits.isEmpty)
        system.finishRead()
        #expect(feed.content.model != nil)
        #expect(system.waits == [600])
    }

    @Test func aClockThatWasSetBackDoesNotStopTheUpdates() {
        let feed = openFeed()
        system.finishRead()
        feed.setVisible(false)
        system.pass(-86_400)
        feed.setVisible(true)
        #expect(system.reads.count == 1)
    }

    @Test func theRealRunnerReadsOffTheMainThreadAndAnswersOnIt() async throws {
        let feed = HistoryFeed(history: history)
        await withCheckedContinuation { finished in
            feed.onChange = {
                #expect(MainQueue.isCurrent)
                finished.resume()
                feed.onChange = nil
            }
            feed.setVisible(true)
        }
        #expect(feed.content.model != nil)
        #expect(!history.queries.isEmpty)
        #expect(history.queries.allSatisfy { !$0.onMain })
        feed.close()
    }

    @Test func theRealTimerFiresOnceOnTheMainThreadUnlessItIsCancelled() async {
        let runner = HistoryFeed.Runner.live()
        var fired: [String] = []
        let cancel = runner.after(0.01) { fired.append("cancelled") }
        cancel()
        await withCheckedContinuation { finished in
            // Later than the first one would have been.
            var last: (() -> Void)?
            last = runner.after(0.05) {
                #expect(MainQueue.isCurrent)
                fired.append("last")
                last?()
                finished.resume()
            }
        }
        #expect(fired == ["last"])
    }
}

// MARK: - Window

#if os(macOS)
/// Runs the real views in a real window, because Linux has neither. A chart stops the app if a value
/// or an axis is wrong, so each state is drawn at the smallest, the first and a large size.
@Suite(.serialized) @MainActor struct HistoryWindowTests {
    enum Case: CaseIterable { case readings, nothing, failure }

    @Test(arguments: Case.allCases) func oneWindowDrawsAndLeavesNothingBehind(_ kind: Case) async throws {
        let now = Date().timeIntervalSince(start)
        let history = kind == .readings
            ? StubHistory(buckets(now - 3600..<now - 1200) + down(now - 1200..<now - 900) + buckets(now - 600..<now),
                          [roam(now - 2000), .outageStarted(at: at(now - 1200), location: .internet),
                           .outageEnded(at: at(now - 900)), .networkChanged(at: at(now - 300), name: nil)])
            : StubHistory()
        history.fails = kind == .failure
        let controller = HistoryWindowController(history: history)
        var overview = Overview()
        overview.diagnosis = .diagnosis(Diagnosis(location: .internet, summary: "The internet connection is down.", evidence: ["No website loads"]))
        overview.speedTest = .detail(.result, "Testing download… 100 Mbps")
        controller.currentOverview = { overview }
        controller.show()
        #expect(controller.overview == overview)
        let window = try #require(controller.window)
        let feed = try #require(controller.feed)
        #expect(window.isVisible)
        controller.show()
        #expect(controller.window === window)

        await withCheckedContinuation { changed in
            let draw = feed.onChange
            feed.onChange = {
                draw?()
                feed.onChange = draw
                changed.resume()
            }
        }
        switch kind {
        case .readings: #expect(feed.content.model?.isEmpty == false)
        case .nothing: #expect(feed.content.model?.isEmpty == true)
        case .failure: #expect(feed.content == .failed("The disk is gone."))
        }
        for (width, height) in [(480, 420), (760, 720), (1600, 1200)] {
            window.setContentSize(.init(width: width, height: height))
            window.layoutIfNeeded()
            window.displayIfNeeded()
        }

        window.performClose(nil)
        #expect(!window.isVisible)
        #expect(controller.window == nil)
        #expect(controller.feed == nil)
        await withCheckedContinuation { turn in DispatchQueue.main.async { turn.resume() } }
        #expect(window.contentView == nil)
    }

    /// Beacon hides itself when nothing is left that could get the keys. The About panel must stay.
    @Test func theKeyboardGoesToTheNextAppWithTheLastWindow() {
        func open(_ style: NSWindow.StyleMask) -> NSWindow {
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100), styleMask: style, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.orderFrontRegardless()
            return window
        }
        let history = open([.titled, .closable]), about = open([.titled, .closable])
        let menuBarItem = open(.borderless), menu = open(.borderless)
        func mustHide(after closed: NSWindow) -> Bool {
            closed.close()
            return HistoryWindowController.isLeftWithoutAWindow(after: closed, windows: [history, about, menuBarItem, menu])
        }
        #expect(!mustHide(after: history))
        #expect(mustHide(after: about))
        // The command that closed the menu can be about to open a window.
        #expect(!mustHide(after: menu))
        menuBarItem.close()
    }
}
#endif
