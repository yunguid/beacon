import Foundation

/// Invented, repeatable history for tests and UI development. Never show it as measured data.
/// Each hour holds one weak-signal period, one outage and one roam.
struct SampleHistory: HistoryReading {
    private static let hour: TimeInterval = 3600
    private static let outage: Range<TimeInterval> = 2400..<2520
    private static let weak: Range<TimeInterval> = 1200..<1800

    func points(in range: DateInterval, maxPoints: Int) throws -> [HistoryPoint] {
        guard maxPoints > 0, range.duration > 0 else { return [] }
        let step = max(60, range.duration / Double(maxPoints))
        let count = min(maxPoints, Int((range.duration / step).rounded(.up)))
        return (0..<count).map { index in
            let at = range.start.addingTimeInterval(Double(index) * step)
            let second = Self.secondOfHour(at)
            guard !Self.outage.contains(second) else {
                return HistoryPoint(at: at, seconds: step, loss: 1, health: 0)
            }
            let weak = Self.weak.contains(second)
            let wave = sin(second / 200)
            let rssi = (weak ? -80 : -55) + 3 * wave
            return HistoryPoint(at: at, seconds: step, rssi: rssi, rssiMin: rssi - 4, noise: -92,
                                txRateMbps: weak ? 58 : 780, latencyMs: (weak ? 95 : 18) + 4 * wave,
                                loss: weak ? 0.04 : 0, health: weak ? 60 : 99)
        }
    }

    func events(in range: DateInterval) throws -> [HistoryEvent] {
        var events: [HistoryEvent] = []
        var start = (range.start.timeIntervalSince1970 / Self.hour).rounded(.down) * Self.hour
        while start <= range.end.timeIntervalSince1970 {
            let hour = Date(timeIntervalSince1970: start)
            events.append(.roam(RoamEvent(at: hour.addingTimeInterval(Self.weak.upperBound), ssid: "Sample Network",
                                          fromBSSID: "02:00:00:00:00:01", toBSSID: "02:00:00:00:00:02",
                                          rssiBefore: -80, rssiAfter: -55, fromChannel: 1, toChannel: 149)))
            events.append(.outageStarted(at: hour.addingTimeInterval(Self.outage.lowerBound), location: .internet))
            events.append(.outageEnded(at: hour.addingTimeInterval(Self.outage.upperBound)))
            start += Self.hour
        }
        return events.filter { $0.at >= range.start && $0.at < range.end }
    }

    private static func secondOfHour(_ date: Date) -> TimeInterval {
        let seconds = date.timeIntervalSince1970
        return seconds - (seconds / hour).rounded(.down) * hour
    }
}
