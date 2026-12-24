import Foundation
import Testing
@testable import Beacon

@Suite struct RoamDetectorTests {
    private let network = "Example Network"
    private let first = "02:00:00:00:00:01", second = "02:00:00:00:00:02", third = "02:00:00:00:00:03"

    private func time(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + seconds) }

    private func joined(_ bssid: String?, _ rssi: Int? = -60, channel: Int? = 36, ssid: String? = "Example Network",
                        interface: String = "en0", at seconds: TimeInterval) -> WiFiReading {
        WiFiReading(at: time(seconds), state: .joined,
                    sample: WiFiSample(at: time(seconds), interface: interface, ssid: ssid, bssid: bssid, rssi: rssi, channel: channel))
    }

    private func without(_ state: WiFiLinkState, at seconds: TimeInterval) -> WiFiReading {
        WiFiReading(at: time(seconds), state: state)
    }

    /// What each reading reported. Most tests care about when, not only about how many.
    private func observe(_ readings: WiFiReading...) -> [RoamEvent?] {
        var detector = RoamDetector(window: 15)
        return readings.map { detector.observe($0) }
    }

    @Test func aMoveBetweenAccessPointsIsReportedOnce() {
        let found = observe(joined(first, -78, channel: 36, at: 0), joined(second, -52, channel: 149, at: 5),
                            joined(second, -50, channel: 149, at: 5.1), joined(second, -51, channel: 149, at: 10))
        #expect(found == [nil, RoamEvent(at: time(5), ssid: network, fromBSSID: first, toBSSID: second,
                                         rssiBefore: -78, rssiAfter: -52, fromChannel: 36, toChannel: 149), nil, nil])
    }

    @Test func movingBackIsAnotherRoam() {
        let found = observe(joined(first, at: 0), joined(second, at: 5), joined(first, at: 10)).compactMap { $0 }
        #expect(found.map(\.toBSSID) == [second, first])
    }

    @Test func joiningSomethingElseIsNotARoam() {
        #expect(observe(joined(first, at: 0), joined(second, ssid: "Example Network 2", at: 5)) == [nil, nil])
        #expect(observe(joined(first, at: 0), joined(second, interface: "en1", at: 5)) == [nil, nil])
        // It is the place where the next move starts.
        let found = observe(joined(first, at: 0), joined(second, ssid: "Example Network 2", at: 5),
                            joined(third, ssid: "Example Network 2", at: 10)).compactMap { $0 }
        #expect(found.map(\.fromBSSID) == [second])
    }

    @Test func hiddenNamesAreNotARoam() {
        #expect(observe(joined(nil, at: 0), joined(nil, at: 5)) == [nil, nil])
        #expect(observe(joined(nil, at: 0), joined(first, at: 5)) == [nil, nil])
        #expect(observe(joined(first, at: 0), joined(nil, at: 5)) == [nil, nil])
        #expect(observe(joined(first, ssid: nil, at: 0), joined(second, ssid: nil, at: 5)) == [nil, nil])
    }

    @Test func aReadingWithoutNamesDoesNotHideTheRoamAroundIt() {
        let found = observe(joined(first, at: 0), joined(nil, at: 5), joined(second, at: 10))
        #expect(found.map { $0?.toBSSID } == [nil, nil, second])
    }

    @Test func aShortDropOnTheWayIsPartOfTheRoam() {
        let found = observe(joined(first, -84, at: 0), without(.notJoined, at: 3), without(.notJoined, at: 8),
                            joined(second, -55, at: 11))
        #expect(found.map { $0?.toBSSID } == [nil, nil, nil, second])
        #expect(found.last??.rssiBefore == -84)
        // Coming back to the same access point is a drop and not a roam.
        #expect(observe(joined(first, at: 0), without(.notJoined, at: 3), joined(first, at: 6)) == [nil, nil, nil])
    }

    @Test func aLongGapIsANewConnection() {
        #expect(observe(joined(first, at: 0), joined(second, at: 15)).last != .some(nil))
        #expect(observe(joined(first, at: 0), joined(second, at: 15.5)) == [nil, nil])
        #expect(observe(joined(first, at: 0), without(.notJoined, at: 5), without(.notJoined, at: 14),
                        joined(second, at: 16)) == [nil, nil, nil, nil])
        // The new connection is where the next move starts.
        let found = observe(joined(first, at: 0), joined(second, at: 3600), joined(third, at: 3605))
        #expect(found.map { $0?.fromBSSID } == [nil, nil, second])
    }

    @Test(arguments: [WiFiLinkState.off, .noAdapter])
    func switchingWiFiOffStartsANewConnection(_ state: WiFiLinkState) {
        #expect(observe(joined(first, at: 0), without(state, at: 1), joined(second, at: 3)) == [nil, nil, nil])
    }

    @Test func forgettingTheConnectionStartsANewOne() {
        var detector = RoamDetector(window: 15)
        _ = detector.observe(joined(first, at: 0))
        let unfinished = detector.forget()
        #expect(unfinished == nil)
        let afterSleep = detector.observe(joined(second, at: 3))
        #expect(afterSleep == nil)
        let next = detector.observe(joined(third, at: 6))
        #expect(next?.fromBSSID == second)
    }

    @Test func aClockThatWasSetBackIsNotARoam() {
        let found = observe(joined(first, at: 100), joined(second, at: 40), joined(third, at: 45))
        #expect(found.map { $0?.fromBSSID } == [nil, nil, second])
        // A roam that waits for its signal must not wait until the clock has caught up.
        let waiting = observe(joined(first, at: 100), joined(second, nil, at: 105), joined(second, nil, at: 40))
        #expect(waiting.map { $0?.toBSSID } == [nil, nil, second])
    }

    @Test func theSignalBeforeIsTheLastMeasuredOne() {
        // The link often fades out with a reading that has no signal value.
        let faded = observe(joined(first, -83, at: 0), joined(first, nil, at: 5), joined(second, -50, at: 6))
        #expect(faded.last??.rssiBefore == -83)
        let old = observe(joined(first, -83, at: 0), joined(first, nil, at: 5), joined(first, nil, at: 10),
                          joined(first, nil, at: 15), joined(second, -50, at: 20))
        #expect(old.last??.toBSSID == second)
        #expect(old.last??.rssiBefore == nil)
    }

    @Test func waitsForTheFirstRealSignalOnTheNewAccessPoint() {
        let found = observe(joined(first, -80, at: 0), joined(second, nil, channel: nil, at: 5),
                            joined(second, nil, channel: 149, at: 5.2), joined(second, -48, channel: 149, at: 6),
                            joined(second, -47, channel: 149, at: 10))
        #expect(found == [nil, nil, nil, RoamEvent(at: time(5), ssid: network, fromBSSID: first, toBSSID: second,
                                                   rssiBefore: -80, rssiAfter: -48, fromChannel: 36, toChannel: 149), nil])
    }

    @Test func doesNotWaitForASignalForever() {
        let found = observe(joined(first, at: 0), joined(second, nil, at: 5), joined(second, nil, at: 10),
                            joined(second, nil, at: 15), joined(second, nil, at: 20), joined(second, -50, at: 25))
        #expect(found.map { $0?.toBSSID } == [nil, nil, nil, nil, second, nil])
        #expect(found[4]?.rssiAfter == nil)
        #expect(found[4]?.at == time(5))
    }

    @Test func aRoamThatWaitsIsNotLostWhenTheLinkEnds() {
        for ending in [without(.notJoined, at: 6), without(.off, at: 6), joined(nil, at: 6),
                       joined(third, ssid: "Example Network 2", at: 6)] {
            let found = observe(joined(first, at: 0), joined(second, nil, at: 5), ending)
            #expect(found.map { $0?.toBSSID } == [nil, nil, second])
            // A signal from another place is not credited to this one.
            #expect(found.last??.rssiAfter == nil)
        }
        var detector = RoamDetector(window: 15)
        _ = detector.observe(joined(first, at: 0))
        _ = detector.observe(joined(second, nil, at: 5))
        let unfinished = detector.forget()
        #expect(unfinished?.toBSSID == second)
        let again = detector.forget()
        #expect(again == nil)
    }

    @Test func twoQuickRoamsAreBothReportedInOrder() {
        let found = observe(joined(first, -80, at: 0), joined(second, nil, at: 1), joined(third, -55, at: 2),
                            joined(third, -57, at: 3), joined(third, -58, at: 8))
        #expect(found.map { $0?.fromBSSID } == [nil, nil, first, second, nil])
        #expect(found.map { $0?.toBSSID } == [nil, nil, second, third, nil])
        #expect(found.map { $0?.rssiAfter } == [nil, nil, nil, -55, nil])
        // Nothing was measured on the second access point.
        #expect(found[3]?.rssiBefore == nil)
    }
}
