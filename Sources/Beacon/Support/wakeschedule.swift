// One timer for all repeated work. Waking the Mac costs energy even when little is done, so jobs
// that are almost due run in the same wake. `WakeSchedule` holds the rule as a plain value that
// tests can run without waiting. `WakeClock` runs it on the main queue.

import Foundation

/// The repeated jobs. Their intervals come from the current `ActivityLevel`.
enum WakeJob: String, CaseIterable, Sendable {
    case tick, probe, wifi
}

struct WakeConfig: Sendable {
    /// How early a job may join a wake, as a share of the shortest interval. A job that would miss
    /// this wake by more than that is soon served by the next one anyway.
    var earlyShare = 0.15
    /// How long past its due time a job may wait to share a wake, as a share of its interval. Early
    /// and late together are half an interval, so two jobs with equal intervals always end up in
    /// the same wake.
    var lateShare = 0.35
    /// How late macOS may fire the timer to join wakes of other apps, as a share of the wait.
    var leewayShare = 0.1
}

extension Configuration {
    /// Tolerances for running repeated jobs together.
    static let wake = WakeConfig()
}

extension ActivityIntervals {
    subscript(job: WakeJob) -> TimeInterval {
        switch job {
        case .tick: return tick
        case .probe: return probe
        case .wifi: return wifi
        }
    }
}

/// Decides which jobs run at a wake and when to wake next. Times are seconds on a clock that keeps
/// running while the Mac sleeps, so that every job is due right after sleep.
struct WakeSchedule {
    /// A change keeps the times of the last runs. A shorter interval therefore takes effect at
    /// once, and a longer one causes no extra run.
    var intervals: ActivityIntervals
    private let config: WakeConfig
    private var lastRun: [WakeJob: TimeInterval] = [:]

    init(intervals: ActivityIntervals, config: WakeConfig = Configuration.wake) {
        self.intervals = intervals
        self.config = config
    }

    /// The jobs to run at this wake. A late job runs once and does not catch up on missed runs.
    mutating func wake(at now: TimeInterval) -> Set<WakeJob> {
        let jobs = ready(at: now)
        jobs.forEach { lastRun[$0] = now }
        return jobs
    }

    /// The job that can wait the shortest time decides which jobs share the next wake. The wake is
    /// then the earliest due time that still serves all of them.
    func nextWake(after now: TimeInterval) -> TimeInterval {
        let limits = WakeJob.allCases.map { due($0) + config.lateShare * intervals[$0] }
        let latest = max(now, limits.min() ?? now)
        let most = ready(at: latest).count
        let dueTimes = WakeJob.allCases.map { max(now, due($0)) }
        return dueTimes.filter { $0 < latest && ready(at: $0).count == most }.min() ?? latest
    }

    private func due(_ job: WakeJob) -> TimeInterval {
        lastRun[job].map { $0 + intervals[job] } ?? -.infinity
    }

    private func ready(at time: TimeInterval) -> Set<WakeJob> {
        let early = config.earlyShare * min(intervals.tick, intervals.probe, intervals.wifi)
        return Set(WakeJob.allCases.filter { due($0) - early <= time })
    }
}

/// Runs a `WakeSchedule` on one timer. Use it on its queue only, which is the main queue in the app.
/// The main queue also runs while a menu is open. It does not run inside one of its own blocks, so
/// do not open a menu or a modal window from the handler.
final class WakeClock {
    private(set) var level: ActivityLevel
    var intervals: ActivityIntervals { schedule.intervals }

    private var schedule: WakeSchedule
    private let activity: ActivityConfig
    private let leewayShare: Double
    private let queue: DispatchQueue
    private let now: () -> TimeInterval
    private var timer: DispatchSourceTimer?

    init(level: ActivityLevel, activity: ActivityConfig = Configuration.activity,
         config: WakeConfig = Configuration.wake, queue: DispatchQueue = .main,
         now: @escaping () -> TimeInterval = BandwidthClock.now) {
        self.level = level
        self.activity = activity
        schedule = WakeSchedule(intervals: activity[level], config: config)
        leewayShare = config.leewayShare
        self.queue = queue
        self.now = now
    }

    deinit { timer?.cancel() }

    /// Runs every job soon, then keeps calling `handler` with the jobs of each wake.
    func start(handler: @escaping (Set<WakeJob>) -> Void) {
        timer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            handler(self.schedule.wake(at: self.now()))
            self.arm()
        }
        self.timer = timer
        arm()
        timer.resume()
    }

    /// Takes effect at once, also from inside the handler: work that is overdue under the new
    /// intervals runs right away.
    func change(to level: ActivityLevel) {
        guard level != self.level else { return }
        self.level = level
        schedule.intervals = activity[level]
        arm()
    }

    /// Call after the Mac wakes. The timer pauses during sleep and would wait out its old delay.
    func resync() { arm() }

    private func arm() {
        guard let timer else { return }
        let now = now()
        let wait = max(0, schedule.nextWake(after: now) - now)
        timer.schedule(deadline: .now() + wait, leeway: .milliseconds(Int(wait * leewayShare * 1000)))
    }
}

/// Whether the Mac should save energy, from what macOS reports about its power supply. Apart from
/// `PowerMonitor` so that the rules can be tested without a battery.
struct PowerState {
    /// The name IOKit gives the battery (`kIOPMBatteryPowerKey`).
    static let battery = "Battery Power"

    /// Low Power Mode counts as battery, because the person asked the Mac to save energy. A Mac
    /// without a battery names another source, or none.
    private(set) var onBattery = false

    /// Returns whether `onBattery` changed.
    mutating func update(source: String?, lowPowerMode: Bool) -> Bool {
        let before = onBattery
        onBattery = lowPowerMode || source == Self.battery
        return onBattery != before
    }
}
