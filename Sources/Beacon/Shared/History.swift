import Foundation

/// Averages over one time bucket. nil means no reading in that bucket, so charts show a gap.
struct HistoryPoint: Codable, Equatable, Sendable {
    /// Start of the bucket.
    var at: Date
    /// Length of the part of the bucket that was measured.
    var seconds: Double
    var rssi: Double? = nil
    /// Weakest signal in the bucket, so that averaging does not hide a short dip.
    var rssiMin: Double? = nil
    var noise: Double? = nil
    var txRateMbps: Double? = nil
    var latencyMs: Double? = nil
    /// 0 to 1.
    var loss: Double? = nil
    /// 0 to 100. It is 0 while an outage is confirmed, but heavy loss can also make it 0, so only
    /// the events say when an outage started and ended.
    var health: Double? = nil
}

enum HistoryEvent: Codable, Equatable, Sendable {
    case outageStarted(at: Date, location: FaultLocation)
    case outageEnded(at: Date)
    case roam(RoamEvent)
    case networkChanged(at: Date, name: String?)

    var at: Date {
        switch self {
        case .outageStarted(let at, _), .outageEnded(let at), .networkChanged(let at, _): return at
        case .roam(let event): return event.at
        }
    }
}

/// Reads do file work: call them off the main thread.
protocol HistoryReading: Sendable {
    /// Oldest first, at most `maxPoints`. Longer ranges use wider buckets.
    func points(in range: DateInterval, maxPoints: Int) throws -> [HistoryPoint]
    /// Oldest first.
    func events(in range: DateInterval) throws -> [HistoryEvent]
}

protocol HistoryRecording: Sendable {
    func record(_ point: HistoryPoint) throws
    func record(_ event: HistoryEvent) throws
}
