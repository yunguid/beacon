import Foundation

/// How much background work the app may do now. Trouble wins over battery, so that a fault is
/// measured at full speed on any power source.
enum ActivityLevel: String, Sendable, CaseIterable {
    case menuOpen, trouble, normal, onBattery

    static func current(menuOpen: Bool, trouble: Bool, onBattery: Bool) -> Self {
        if menuOpen { return .menuOpen }
        if trouble { return .trouble }
        return onBattery ? .onBattery : .normal
    }
}

/// Intervals in seconds for one level.
struct ActivityIntervals: Equatable, Sendable {
    var tick: TimeInterval
    var probe: TimeInterval
    var wifi: TimeInterval
    /// `nettop` and process-ancestry sampling are allowed.
    var sampleApps: Bool
}

struct ActivityConfig: Sendable {
    var menuOpen = ActivityIntervals(tick: 1, probe: 3, wifi: 2, sampleApps: true)
    var trouble = ActivityIntervals(tick: 1, probe: 3, wifi: 5, sampleApps: false)
    var normal = ActivityIntervals(tick: 5, probe: 3, wifi: 5, sampleApps: false)
    var onBattery = ActivityIntervals(tick: 5, probe: 10, wifi: 5, sampleApps: false)

    subscript(level: ActivityLevel) -> ActivityIntervals {
        switch level {
        case .menuOpen: return menuOpen
        case .trouble: return trouble
        case .normal: return normal
        case .onBattery: return onBattery
        }
    }
}
