// Last-resort self-healing for a menu bar app that runs for weeks. Known leaks are fixed at the
// source; this catches the unknown ones before they corrupt measurements. Once a minute, off the
// main thread, it checks this process's descriptors, threads, memory, and main-thread
// responsiveness. Past a limit it logs why and relaunches a fresh copy of the app. It never
// relaunches within `minUptime` of launch, so a fault present at startup cannot loop.

import AppKit
import Foundation

final class Watchdog: @unchecked Sendable {
    typealias Limits = ReliabilityConfig

    struct Reading {
        var fileDescriptors: Int?
        var threads: Int?
        var footprintBytes: UInt64?
        var mainUnresponsive: TimeInterval
        var fileLimit: UInt64? = nil
    }

    static let interval = Configuration.reliability.watchdogInterval

    /// How long the main thread leaves a question open. The watchdog asks at each of its checks.
    struct MainThread {
        /// The first question without an answer. The time since the last answer would be too long,
        /// because it includes the time in which nobody asked. That alone can be 90 seconds, because a
        /// check waits for a wake that happens anyway.
        private var askedAt: TimeInterval?
        private var lastCheck: TimeInterval

        init(at now: TimeInterval) { lastCheck = now }

        /// Asks again. Returns how long the first open question has been waiting.
        mutating func check(at now: TimeInterval, interval: TimeInterval) -> TimeInterval {
            // The timer does not fire during sleep. A long gap means that the Mac just woke, and that
            // time does not count.
            if now - lastCheck > interval * 2 { askedAt = nil }
            lastCheck = now
            let first = askedAt ?? now
            askedAt = first
            return now - first
        }
        mutating func answered() { askedAt = nil }
    }

    private let limits: Limits
    private let queue = DispatchQueue(label: "beacon.watchdog", qos: .utility, autoreleaseFrequency: .workItem)
    private var timer: DispatchSourceTimer?
    private let lock = NSLock()
    private var mainThread = MainThread(at: BandwidthClock.now())
    private let startedAt = BandwidthClock.now()
    private var relaunching = false

    init(limits: Limits = Configuration.reliability) { self.limits = limits }

    deinit {
        timer?.cancel()
    }

    func start() {
        lock.lock()
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + limits.watchdogInterval, repeating: limits.watchdogInterval,
                   leeway: .milliseconds(Int(limits.watchdogLeeway * 1000)))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
        lock.unlock()
    }

    /// Reasons to relaunch, empty when healthy. Pure, for tests.
    static func problems(_ r: Reading, limits: Limits) -> [String] {
        var out: [String] = []
        // Leave headroom below the process limit too, or spawns would fail before we notice.
        let fdLimit = r.fileLimit.map { min(limits.maxFileDescriptors, Int(min($0, UInt64(Int.max))) / 2) }
            ?? limits.maxFileDescriptors
        if let fds = r.fileDescriptors, fds > fdLimit { out.append("\(fds) open file descriptors") }
        if let n = r.threads, n > limits.maxThreads { out.append("\(n) threads") }
        if let b = r.footprintBytes, b > limits.maxFootprintBytes { out.append("\(b / 1_000_000) MB memory") }
        if r.mainUnresponsive > limits.mainHang { out.append("main thread unresponsive for \(Int(r.mainUnresponsive))s") }
        return out
    }

    private func tick() {
        let now = BandwidthClock.now()
        lock.lock()
        let unresponsive = mainThread.check(at: now, interval: limits.watchdogInterval)
        lock.unlock()

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.mainThread.answered(); self.lock.unlock()
        }

        let reading = Reading(fileDescriptors: ResourceUsage.openFileDescriptors(),
                              threads: ResourceUsage.threadCount(),
                              footprintBytes: ResourceUsage.footprintBytes(),
                              mainUnresponsive: unresponsive,
                              fileLimit: ResourceUsage.softFileLimit())
        let problems = Self.problems(reading, limits: limits)
        guard !problems.isEmpty else { return }
        let uptime = now - startedAt
        guard uptime >= limits.minUptime else {
            DiagLog.shared.error("watchdog", "unhealthy but up only \(Int(uptime))s, not relaunching: "
                                 + problems.joined(separator: ", "), throttleKey: "watchdog-young")
            return
        }
        relaunch(reason: problems.joined(separator: ", "), mainResponsive: unresponsive < limits.mainHang)
    }

    private func relaunch(reason: String, mainResponsive: Bool) {
        lock.lock()
        guard !relaunching else { lock.unlock(); return }
        relaunching = true
        lock.unlock()

        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app" else {
            DiagLog.shared.error("watchdog", "unhealthy (\(reason)); not an app bundle, cannot relaunch")
            return
        }
        DiagLog.shared.error("watchdog", "relaunching: \(reason)")
        let opened = runProcess("/usr/bin/open", ["-n", bundle.path, "--args", LaunchOption.noWindow], timeout: limits.relaunchTimeout).succeeded
        DiagLog.shared.flush()
        guard opened else {
            DiagLog.shared.error("watchdog", "relaunch failed; continuing")
            lock.lock(); relaunching = false; lock.unlock()
            return
        }
        // _exit, not exit: atexit handlers could deadlock on locks a hung main thread holds,
        // leaving this copy's menu bar item next to the new one. Logs are already flushed.
        if mainResponsive {
            DispatchQueue.main.async { NSApp.terminate(nil) }
            // terminate can be vetoed or stall; the new copy is already running.
            queue.asyncAfter(deadline: .now() + limits.restartExitGrace) { _exit(0) }
        } else {
            _exit(0)
        }
    }
}
