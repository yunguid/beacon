import Foundation
import Testing
@testable import Beacon

@Suite struct SharedTypesTests {
    private let hour = DateInterval(start: Date(timeIntervalSince1970: 1_800_000_000), duration: 3600)

    @Test func signalToNoiseNeedsBothReadings() {
        var sample = WiFiSample(at: hour.start, interface: "en0", rssi: -60, noise: -92)
        #expect(sample.snr == 32)
        sample.noise = nil
        #expect(sample.snr == nil)
    }

    @Test func noiseLowersTheRatingAndNeverRaisesIt() {
        #expect(SignalQuality.rate(rssi: -50, noise: -92) == .excellent)
        #expect(SignalQuality.rate(rssi: -60, noise: nil) == .good)
        #expect(SignalQuality.rate(rssi: -50, noise: -62) == .weak)
        #expect(SignalQuality.rate(rssi: -80, noise: -120) == .weak)
        #expect(SignalQuality.rate(rssi: nil, noise: -92) == nil)
        #expect(SignalQuality.weak < .fair && SignalQuality.good < .excellent)
    }

    @Test func aSampleIsNoisyOnlyWhenNoiseLowersItsRating() {
        func isNoisy(_ rssi: Int?, _ noise: Int?) -> Bool { WiFiSample(at: hour.start, interface: "en0", rssi: rssi, noise: noise).isNoisy }
        #expect(isNoisy(-50, -62) && isNoisy(-60, -80))
        #expect(!isNoisy(-50, -92) && !isNoisy(-82, -92) && !isNoisy(-50, nil) && !isNoisy(nil, -92))
    }

    @Test func troubleOverridesBatterySaving() {
        #expect(ActivityLevel.current(menuOpen: false, trouble: true, onBattery: true) == .trouble)
        #expect(ActivityLevel.current(menuOpen: false, trouble: false, onBattery: true) == .onBattery)
        #expect(ActivityLevel.current(menuOpen: true, trouble: true, lasting: true, onBattery: true) == .menuOpen)
        let lasting = ActivityLevel.current(menuOpen: false, trouble: true, lasting: true, onBattery: true)
        let config = Configuration.activity
        #expect(config[.trouble].probe < config[.onBattery].probe)
        #expect(config[lasting].probe == config[.trouble].probe && config[lasting].tick > config[.trouble].tick)
        #expect(ActivityLevel.allCases.filter { config[$0].sampleApps } == [.menuOpen])
    }

    @Test func sampleHistoryIsOrderedBoundedAndHasGaps() throws {
        let points = try SampleHistory().points(in: hour, maxPoints: 60)
        #expect(points.count == 60)
        #expect(zip(points, points.dropFirst()).allSatisfy { $0.at < $1.at })
        #expect(points.contains { $0.rssi == nil && $0.health == 0 })
        #expect(try SampleHistory().points(in: hour, maxPoints: 7).count <= 7)
        #expect(try SampleHistory().points(in: hour, maxPoints: 0).isEmpty)
    }

    @Test func historyEventsSurviveEncodingInOrder() throws {
        let events = try SampleHistory().events(in: hour)
        #expect(events.count == 3)
        #expect(zip(events, events.dropFirst()).allSatisfy { $0.at <= $1.at })
        let decoded = try JSONDecoder().decode([HistoryEvent].self, from: JSONEncoder().encode(events))
        #expect(decoded == events)
    }
}
