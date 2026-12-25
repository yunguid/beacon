import Foundation
import Testing
@testable import Beacon

@Suite struct WakeScheduleTests {
    private let activity = Configuration.activity

    /// One simulated run. `lateness` is the part of the allowed leeway that the timer uses.
    private struct Run {
        var wakes: [(at: TimeInterval, jobs: Set<WakeJob>)] = []

        /// Seconds between the runs of one job, without the first ones after a level change.
        func gaps(_ job: WakeJob) -> [TimeInterval] {
            let times = wakes.filter { $0.jobs.contains(job) }.map(\.at)
            return Array(zip(times, times.dropFirst()).map { $1 - $0 }.dropFirst(2))
        }
    }

    private func simulate(_ schedule: inout WakeSchedule, from start: TimeInterval, seconds: TimeInterval,
                          lateness: Double = 0) -> Run {
        var run = Run(), now = start
        while true {
            let next = schedule.nextWake(after: now)
            now = next + (next - now) * Configuration.wake.leewayShare * lateness
            guard now < start + seconds else { return run }
            run.wakes.append((now, schedule.wake(at: now)))
        }
    }

    @Test(arguments: [(ActivityLevel.menuOpen, 60), (.trouble, 60), (.normal, 20), (.onBattery, 12)])
    func wakesPerMinute(level: ActivityLevel, expected: Int) {
        var schedule = WakeSchedule(intervals: activity[level])
        let run = simulate(&schedule, from: 0, seconds: 600)
        #expect(run.wakes.count == expected * 10)
        #expect(run.wakes.allSatisfy { !$0.jobs.isEmpty })
        #expect(run.wakes.first?.jobs == Set(WakeJob.allCases))
    }

    /// Whatever the phases were when the level changed, and however late macOS fires the timer,
    /// the jobs find a common rhythm again and none runs much later than its interval.
    @Test(arguments: [0, 0.5, 1])
    func jobsShareWakesAfterEveryLevelChange(lateness: Double) {
        let limits: [ActivityLevel: Int] = [.menuOpen: 61, .trouble: 61, .normal: 20, .onBattery: 12]
        for old in ActivityLevel.allCases {
            for new in ActivityLevel.allCases where new != old {
                for phase in stride(from: 0, to: 15, by: 0.7) {
                    var schedule = WakeSchedule(intervals: activity[old])
                    _ = simulate(&schedule, from: 0, seconds: 30 + phase)
                    schedule.intervals = activity[new]
                    _ = simulate(&schedule, from: 30 + phase, seconds: 30, lateness: lateness)
                    let run = simulate(&schedule, from: 60 + phase, seconds: 600, lateness: lateness)
                    #expect(run.wakes.count <= limits[new]! * 10, "\(old) to \(new) at \(phase)")
                    for job in WakeJob.allCases {
                        let interval = activity[new][job], gaps = run.gaps(job)
                        #expect(gaps.max()! <= interval * 1.5, "\(job) late: \(old) to \(new) at \(phase)")
                        #expect(gaps.min()! >= interval * 0.84, "\(job) early: \(old) to \(new) at \(phase)")
                    }
                }
            }
        }
    }

    @Test func probesKeepTheirPaceWhileTicksFollowThem() {
        var schedule = WakeSchedule(intervals: activity[.normal])
        let run = simulate(&schedule, from: 0, seconds: 60)
        #expect(run.gaps(.probe).allSatisfy { $0 == 3 })
        // Five seconds is not a multiple of three, so ticks wait for every second probe.
        #expect(run.gaps(.tick).allSatisfy { $0 == 6 } && run.gaps(.wifi).allSatisfy { $0 == 6 })
    }

    @Test func shorterIntervalsTakeEffectAtOnce() {
        var schedule = WakeSchedule(intervals: activity[.onBattery])
        _ = schedule.wake(at: 100)
        #expect(schedule.nextWake(after: 100) == 105)
        schedule.intervals = activity[.trouble]
        #expect(schedule.nextWake(after: 100.4) == 101, "The tick must not wait for the old interval")
        // Four seconds after the last probe the new three-second interval has already passed.
        schedule.intervals = activity[.onBattery]
        schedule.intervals = activity[.menuOpen]
        #expect(schedule.nextWake(after: 104) == 104)
        #expect(schedule.wake(at: 104) == Set(WakeJob.allCases))
    }

    @Test func longerIntervalsCauseNoExtraRun() {
        var schedule = WakeSchedule(intervals: activity[.menuOpen])
        _ = schedule.wake(at: 100)
        #expect(schedule.wake(at: 101) == [.tick])
        schedule.intervals = activity[.onBattery]
        // The radio is due at 105 and the tick at 106: one wake serves both.
        #expect(schedule.nextWake(after: 101) == 106)
        #expect(schedule.wake(at: 106) == [.tick, .wifi])
    }

    @Test func sleepAndLateTimersCauseOneRunNotABurst() {
        var schedule = WakeSchedule(intervals: activity[.normal])
        _ = schedule.wake(at: 0)
        #expect(schedule.nextWake(after: 28_800) == 28_800)
        #expect(schedule.wake(at: 28_800) == Set(WakeJob.allCases))
        #expect(schedule.nextWake(after: 28_800) == 28_803)
        #expect(schedule.wake(at: 28_800.1).isEmpty)
    }
}

/// These use their own queue, because the main queue is not drained by tests on Linux.
@Suite struct WakeClockTests {
    private let queue = DispatchQueue(label: "beacon.tests.wakeclock")

    /// Intervals far longer than the test: a wake can only come from a change or a resync.
    private var idle: ActivityConfig {
        let slow = ActivityIntervals(tick: 3600, probe: 3600, wifi: 3600, sampleApps: false)
        var config = ActivityConfig(menuOpen: slow, trouble: slow, normal: slow, onBattery: slow)
        config.menuOpen.tick = 0.02
        config.trouble.probe = 0
        return config
    }

    private func wakes(of clock: WakeClock, onWake: @escaping (Set<WakeJob>) -> Void = { _ in })
        -> AsyncStream<Set<WakeJob>>.Iterator {
        let (stream, continuation) = AsyncStream<Set<WakeJob>>.makeStream()
        queue.sync {
            clock.start { jobs in
                onWake(jobs)
                continuation.yield(jobs)
            }
        }
        return stream.makeAsyncIterator()
    }

    @Test(.timeLimit(.minutes(1))) func repeatsAndChangesLevelAtOnce() async {
        let clock = WakeClock(level: .normal, activity: idle, queue: queue)
        var wakes = wakes(of: clock)
        #expect(await wakes.next() == Set(WakeJob.allCases))
        queue.sync { clock.change(to: .menuOpen) }
        for _ in 0..<5 { #expect(await wakes.next() == [.tick]) }
        queue.sync {
            #expect(clock.level == .menuOpen && clock.intervals.tick == 0.02)
        }
    }

    @Test(.timeLimit(.minutes(1))) func levelCanChangeInsideTheHandler() async {
        let clock = WakeClock(level: .normal, activity: idle, queue: queue)
        var first = true
        var wakes = wakes(of: clock) { [unowned clock] _ in
            if first { first = false; clock.change(to: .menuOpen) }
        }
        #expect(await wakes.next() == Set(WakeJob.allCases))
        #expect(await wakes.next() == [.tick])
    }

    @Test(.timeLimit(.minutes(1))) func resyncRunsOverdueWorkAfterSleep() async {
        let slept = Locked<TimeInterval>(0)
        let clock = WakeClock(level: .normal, activity: idle, queue: queue, now: { BandwidthClock.now() + slept.value })
        var wakes = wakes(of: clock)
        #expect(await wakes.next() == Set(WakeJob.allCases))
        slept.mutate { $0 = 28_800 }
        queue.sync { clock.resync() }
        #expect(await wakes.next() == Set(WakeJob.allCases))
    }

    @Test(.timeLimit(.minutes(1))) func releasingTheClockStopsTheTimer() async {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        var clock: WakeClock? = WakeClock(level: .menuOpen, activity: idle, queue: queue)
        weak var released: WakeClock?
        released = clock
        queue.sync { clock?.start { _ in continuation.yield() } }
        var wakes = stream.makeAsyncIterator()
        await wakes.next()
        queue.sync { clock = nil }
        #expect(released == nil, "The timer's own handler must not keep the clock alive")
    }
}

@Suite struct PowerStateTests {
    @Test func onlyTheBatteryAndLowPowerModeSaveEnergy() {
        // What IOKit reports with a charger, with a UPS, and when it cannot tell.
        for source in ["AC Power", "UPS Power", nil] {
            var state = PowerState()
            _ = state.update(source: source, lowPowerMode: false)
            #expect(!state.onBattery)
            _ = state.update(source: source, lowPowerMode: true)
            #expect(state.onBattery)
        }
        var state = PowerState()
        _ = state.update(source: "Battery Power", lowPowerMode: false)
        #expect(state.onBattery)
    }

    @Test func reportsOnlyRealChanges() {
        var state = PowerState()
        let readings: [(source: String, lowPowerMode: Bool)] = [
            ("AC Power", false), ("Battery Power", false), ("Battery Power", false), ("Battery Power", true),
            ("AC Power", true), ("AC Power", false)]
        let changes = readings.map { state.update(source: $0.source, lowPowerMode: $0.lowPowerMode) }
        #expect(changes == [false, true, false, false, false, true])
        #expect(!state.onBattery)
    }
}
