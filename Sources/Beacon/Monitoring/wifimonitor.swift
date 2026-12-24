import Foundation

/// Finds moves between access points of one named network.
///
/// A short loss of the link on the way is part of the roam. A Mac that loses one access point before
/// it finds the next goes through exactly that, and those are the roams people notice. A reading
/// can also fall into the gap of any roam, so counting only unbroken moves would leave the answer
/// to chance. After `roamWindow` the Mac has made a new connection, and the last signal from before
/// says nothing about the move.
struct RoamDetector {
    private let window: TimeInterval
    /// The last reading that named its network and access point.
    private var last: WiFiSample?
    /// The last measured signal on that access point.
    private var signal: (rssi: Int, at: Date)?
    /// A roam that has no signal value from the new access point yet, or has to follow another roam.
    private var waiting: RoamEvent?

    init(window: TimeInterval = Configuration.wifiSampler.roamWindow) { self.window = window }

    /// Returns each roam once, and at most one for each reading. The radio can answer without a
    /// signal value just after a roam. The event then waits for the first real one, for as long as
    /// the Mac stays on the new access point and at most for `window`.
    mutating func observe(_ reading: WiFiReading) -> RoamEvent? {
        switch reading.state {
        case .noAdapter, .off: return forget()
        case .notJoined, .joined: break
        }
        // Without names there is nothing to compare. The last named reading stays until it is too old.
        guard let sample = reading.sample, sample.ssid != nil, sample.bssid != nil else { return release(nil, at: nil) }
        let roam = move(to: sample)
        if sample.bssid != last?.bssid { signal = nil }
        if let rssi = sample.rssi { signal = (rssi, sample.at) }
        last = sample
        return release(roam, at: sample)
    }

    /// Call after sleep. What the Mac joins next is a new connection, as it is when Wi-Fi was off.
    /// Returns a roam that was still waiting for its signal value.
    mutating func forget() -> RoamEvent? {
        last = nil; signal = nil
        return release(nil, at: nil)
    }

    private func move(to sample: WiFiSample) -> RoamEvent? {
        guard let last, let ssid = sample.ssid, let from = last.bssid, let to = sample.bssid, from != to,
              last.ssid == ssid, last.interface == sample.interface else { return nil }
        // Negative when the clock was set back. The real gap is unknown then.
        let gap = sample.at.timeIntervalSince(last.at)
        guard gap >= 0, gap <= window else { return nil }
        let before = signal.flatMap { sample.at.timeIntervalSince($0.at) <= window ? $0.rssi : nil }
        return RoamEvent(at: sample.at, ssid: ssid, fromBSSID: from, toBSSID: to, rssiBefore: before,
                         rssiAfter: sample.rssi, fromChannel: last.channel, toChannel: sample.channel)
    }

    /// The roam to report now, if any. `found` is a new one, which waits if another is ahead of it.
    private mutating func release(_ found: RoamEvent?, at sample: WiFiSample?) -> RoamEvent? {
        guard var roam = waiting else {
            if let found, found.rssiAfter == nil { waiting = found; return nil }
            return found
        }
        waiting = found
        if roam.rssiAfter == nil, let sample, sample.bssid == roam.toBSSID {
            roam.rssiAfter = sample.rssi
            roam.toChannel = roam.toChannel ?? sample.channel
            let waited = sample.at.timeIntervalSince(roam.at)
            if roam.rssiAfter == nil, waited >= 0, waited < window { waiting = roam; return nil }
        }
        return roam
    }
}

/// Keeps the latest reading of the radio and reports roams. Use it on the main thread, which is
/// also where it calls back. It has no timer. The clock of the app calls `poll()`, and a change
/// that macOS reports is read at once.
final class WiFiMonitor {
    var onReading: ((WiFiReading) -> Void)?
    /// Called after `onReading` for the same reading.
    var onRoam: ((RoamEvent) -> Void)?
    /// nil until the first reading after `start()`.
    private(set) var latest: WiFiReading?

    private let source: WiFiSource
    private let config: WiFiSamplerConfig
    private let timeAsleep: () -> TimeInterval
    private var detector: RoamDetector
    private var asleepBefore: TimeInterval = 0
    private var running = false
    /// Identifies a reading that was requested before `stop()` and arrives after a new `start()`.
    private var session = 0
    /// Set while a reading is under way. There is never more than one, however slow it is.
    private var requestedAt: TimeInterval?
    private var readAgain = false

    init(source: WiFiSource = CoreWLANSource.shared, config: WiFiSamplerConfig = Configuration.wifiSampler,
         timeAsleep: @escaping () -> TimeInterval = WiFiMonitor.timeAsleep) {
        self.source = source; self.config = config; self.timeAsleep = timeAsleep
        detector = RoamDetector(window: config.roamWindow)
    }

    func start() {
        guard !running else { return }
        running = true
        session &+= 1
        detector = RoamDetector(window: config.roamWindow)
        asleepBefore = timeAsleep()
        source.start { [weak self] in
            DispatchQueue.main.async { self?.readNow() }
        }
        readNow()
    }

    func stop() {
        guard running else { return }
        running = false
        source.stop()
        latest = nil
    }

    /// Call when a reading is due. One that is still under way takes its place.
    func poll() {
        guard let requestedAt else { return readNow() }
        let waited = BandwidthClock.now() - requestedAt
        if running, waited >= config.slowReading {
            DiagLog.shared.warn("wifi", "no answer from the Wi-Fi service of macOS for \(Int(waited))s", throttleKey: "wifi-slow")
        }
    }

    private func readNow() {
        guard running else { return }
        // The reading under way may have started before the change, so one more has to follow it.
        guard requestedAt == nil else { readAgain = true; return }
        readAgain = false
        requestedAt = BandwidthClock.now()
        let session = session
        source.read { [weak self] reading in
            DispatchQueue.main.async { self?.finish(reading, session: session) }
        }
    }

    private func finish(_ reading: WiFiReading?, session: Int) {
        requestedAt = nil
        if readAgain { readNow() }
        guard running, session == self.session, let reading else { return }
        latest = reading
        // The detector sees a long sleep as a gap. This also catches one too short for that.
        let asleep = timeAsleep()
        let unfinished = asleep - asleepBefore > 1 ? detector.forget() : nil
        asleepBefore = asleep
        let roam = detector.observe(reading)
        onReading?(reading)
        for event in [unfinished, roam].compactMap({ $0 }) { onRoam?(event) }
    }

    /// Grows only while the Mac sleeps, because one of the two clocks stops then. Only the change
    /// between two calls means something.
    static func timeAsleep() -> TimeInterval { BandwidthClock.now() - ProcessInfo.processInfo.systemUptime }
}
