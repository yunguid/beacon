// Beacon — macOS menu bar network monitor
// Human setup (not agent tasks):
// 1. First GUI launch (`make run`) prompts Location (SSID/BSSID) and on macOS 15+ Local Network (gateway). Deny → null fields.
// 2. TCC ties grants to signing identity. Ad-hoc (SIGN_ID=-) resets each rebuild. Persist: Keychain Access → Certificate Assistant
//    → Create a Certificate → name `beacon-selfsign`, type Code Signing; then `make app SIGN_ID=beacon-selfsign`.

import AppKit
import CoreLocation
import Network

/// Removes temporary files a crashed run left behind, also those of a log that was being shortened
/// in `dataFolder`. Recent ones may belong to a running copy.
func removeStaleTempFiles(dataFolder: URL, olderThan age: TimeInterval = Configuration.reliability.staleTempFileAge) {
    let fm = FileManager.default
    func names(in folder: URL) -> [String] { (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] }
    let files = names(in: fm.temporaryDirectory).filter { $0.hasPrefix(Latency.tempPrefix) }
        .map(fm.temporaryDirectory.appendingPathComponent)
        + names(in: dataFolder).filter { $0.hasPrefix(StatsLog.tempPrefix) && $0.hasSuffix(StatsLog.tempSuffix) }
        .map(dataFolder.appendingPathComponent)
    var removed = 0
    for url in files {
        guard let modified = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
              Date().timeIntervalSince(modified) > age else { continue }
        if (try? fm.removeItem(at: url)) != nil { removed += 1 }
    }
    if removed > 0 { DiagLog.shared.info("app", "removed \(removed) stale temporary files") }
}

/// Work that is needed only now and then. It runs in the first tick after it is due, or a little
/// before that, instead of waking the Mac for itself.
struct OccasionalJob {
    let interval: TimeInterval
    private var last = BandwidthClock.now()

    init(every interval: TimeInterval) { self.interval = interval }

    mutating func isDue(at now: TimeInterval) -> Bool {
        guard now - last >= interval - min(1, interval / 10) else { return false }
        last = now
        return true
    }
}

/// Connects the parts: measures, asks `ConnectionWatch` what it means, and shows it. The menu is in
/// appmenu.swift, the window and the Dock in appwindow.swift and the speed test in speedtestmenu.swift.
class AppDelegate: NSObject, NSApplicationDelegate, CLLocationManagerDelegate {
    var statusRenderer: StatusBarRenderer?
    /// The one of the item in the menu bar. The window can open it too.
    var menu: NSMenu?
    var diagnosisItem: MenuReadoutItem?
    var wifiItem: MenuReadoutItem?
    var weakWiFiAlertsItem: NSMenuItem?
    var alertsBlockedItem: NSMenuItem?
    /// Rows change only while they can be seen.
    var menuIsOpen = false
    /// The one timer for everything that repeats. It does nothing before the launch has finished.
    var clock = WakeClock(level: .normal)
    var isRunning = false
    var identityJob = OccasionalJob(every: Configuration.monitoring.identityInterval)
    var statsJob = OccasionalJob(every: Configuration.logging.statsInterval)
    var heartbeatJob = OccasionalJob(every: Configuration.logging.heartbeatInterval)
    /// Keeps App Nap from delaying the clock.
    var napGuard: NSObjectProtocol?
    // Created at launch, so that a delegate in a test never reaches macOS or the real files.
    var power: PowerMonitor?
    var history: HistoryStore?
    var historyWindow: HistoryWindowController?
    var notifier: Notifier?
    let alertSettings = AlertSettings()
    let wifiMonitor = WiFiMonitor()
    var watch = ConnectionWatch()
    var loggedDiagnosis: Diagnosis?
    var wifiState: WiFiLinkState?
    /// The reports of the last refresh. The menu, the history and the alerts all use these.
    var reports: (internet: HealthReport?, router: HealthReport?) = (nil, nil)
    var peakItem: MenuReadoutItem?
    var rateItem: MenuReadoutItem?
    var topAppsItem: MenuReadoutItem?
    let appBandwidthMonitor = AppBandwidthMonitor()
    var appBandwidthDisplay = AppBandwidthDisplay()
    var connectionDisplay = ConnectionDisplay()
    static let menuBarStyleKey = "menuBarStyle"
    var menuBarStyle = UserDefaults.standard.string(forKey: AppDelegate.menuBarStyleKey).flatMap(MenuBarStyle.init) ?? .icon
    var localHealthItem: MenuReadoutItem?
    var localHealth = LocalHealthTracker()
    var localHealthDisplay = HealthDisplay()
    var healthItem: MenuReadoutItem?
    var speedItem: MenuReadoutItem?
    var speedResultExpiresAt: TimeInterval?
    var locationManager: CLLocationManager?
    let statsLog = StatsLog()
    let statsQ = DispatchQueue(label: "beacon.stats", qos: .utility, autoreleaseFrequency: .workItem)
    let identityLock = NSLock()
    var speedTestRunning = false
    var speedTestCancelling = false
    var speedControl: SpeedTestControl?
    var speedActionItem: NSMenuItem?
    /// Low Data Mode or a metered (e.g. iPhone hotspot) path: smaller speed test budget.
    var pathIsLowData = false
    var speedTestCooldownUntil: TimeInterval = 0
    var bandwidth = BandwidthTracker()
    var lastLatMs: Double?; var lastLatSrc: String?; var lastLatAt: TimeInterval?
    var recentLats: [Double] = []
    var health = LiveHealthTracker()
    let liveProbes = LiveProbes()
    var recentTrouble = RecentTrouble()
    var reconnects = ReconnectHistory()
    var reconnectsItem: MenuReadoutItem?
    var healthDisplay = HealthDisplay()
    var lastInternetChecks: [String: Bool]?
    /// Bumped on wake and network path changes; a probe cycle that started under an older epoch
    /// straddled the change and is discarded. Guarded by `identityLock`.
    var probeEpoch = 0
    var pathMonitor: NWPathMonitor?
    var lastPathSummary: String?
    /// Bumped on every network path change; a speed test compares it with its start value.
    /// Guarded by `identityLock`. Separate from `probeEpoch`, which the speed test bumps itself.
    var pathGeneration = 0
    var watchdog = Watchdog()
    var workspaceObservers: [NSObjectProtocol] = []
    var notificationObservers: [NSObjectProtocol] = []
    var observesWindowClose = false
    let launchedAt = BandwidthClock.now()
    var lastCycleAt: TimeInterval?
    var lastWakeAt = BandwidthClock.now()
    static let runningPIDKey = "runningPID"
    var termSource: DispatchSourceSignal?
    var lastCaptive: Bool?
    var hasResolvedIdentity = false
    var identity = Identity(iface: nil, type: NetType.offline, network: nil, bssid: nil, router: nil, rssi: nil, noise: nil, txRate: nil, channel: nil)
    /// Snapshot for probe queue — avoids DispatchQueue.main.sync (deadlock risk).
    var identityForProbe = Identity(iface: nil, type: NetType.offline, network: nil, bssid: nil, router: nil, rssi: nil, noise: nil, txRate: nil, channel: nil)
    var probeStats = ProbeStatsWindow()
    var idQ = DispatchQueue(label: "beacon.id", qos: .utility, autoreleaseFrequency: .workItem)

    var statsURL: URL { dataFolder.appendingPathComponent("stats.jsonl") }

    deinit {
        removeObservers()
    }

    func removeObservers() {
        if observesWindowClose {
            NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
            observesWindowClose = false
        }
        if !workspaceObservers.isEmpty {
            let center = NSWorkspace.shared.notificationCenter
            for observer in workspaceObservers { center.removeObserver(observer) }
            workspaceObservers.removeAll()
        }
        if !notificationObservers.isEmpty {
            let center = NotificationCenter.default
            for observer in notificationObservers { center.removeObserver(observer) }
            notificationObservers.removeAll()
        }
    }

    var dataFolder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let d = base.appendingPathComponent("Beacon", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
        // killall and package upgrades send SIGTERM; quit normally so logs are flushed.
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { DiagLog.shared.info("app", "SIGTERM received"); NSApp.terminate(nil) }
        term.resume()
        termSource = term
        ResourceUsage.raiseFileLimit()
        DiagLog.shared.enable()
        logLaunch()
        statsQ.async { [self] in
            do { try statsLog.trimIfNeeded(at: statsURL) }
            catch { DiagLog.shared.error("stats", "unable to trim stats log: \(error.localizedDescription)") }
            removeStaleTempFiles(dataFolder: dataFolder)
        }
        let history = HistoryStore(directory: dataFolder)
        self.history = history
        makeWindow(history: history)
        let notifier = Notifier()
        self.notifier = notifier
        notifier.onClick = { [weak self] in self?.showHistory(nil) }
        notifier.onPermissionChange = { [weak self] in
            self?.askForAlertPermission()
            self?.updateAlertItems()
        }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusRenderer = StatusBarRenderer(statusItem: item)
        updateTitle()
        menu = makeMenu()
        item.menu = menu
        notifier.refreshPermission()

        let lm = CLLocationManager()
        lm.delegate = self
        locationManager = lm
        DiagLog.shared.info("network", "location access: \(Self.describe(lm.authorizationStatus))")
        if lm.authorizationStatus == .notDetermined {
            lm.requestWhenInUseAuthorization()
        }

        let counters = readCounters(); let now = BandwidthClock.now()
        bandwidth = BandwidthTracker(counters: counters, at: now); probeStats = ProbeStatsWindow(at: now)
        idQ.async { [weak self] in self?.refreshIdentity() }
        startClock()
        observeSleepAndWake()
        observeAppActivation()
        startPathMonitor()
        watchdog.start()
        updateTitle()
        heartbeat()
        if Self.opensWindow(event: NSAppleEventManager.shared().currentAppleEvent, arguments: CommandLine.arguments) { showHistory(nil) }
    }

    /// Starts everything that repeats or reports by itself.
    private func startClock() {
        napGuard = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                         reason: "Monitoring the network")
        let power = PowerMonitor()
        power.changed = { [weak self] _ in self?.updateLevel() }
        self.power = power
        liveProbes.receive = { [weak self] epoch, event in self?.receiveProbe(epoch: epoch, event: event) }
        liveProbes.troubleChanged = { [weak self] in self?.updateLevel() }
        wifiMonitor.onReading = { [weak self] in self?.receiveWiFi($0) }
        wifiMonitor.onRoam = { [weak self] roam in
            guard let self else { return }
            self.keep(self.watch.add(roam))
        }
        isRunning = true
        wifiMonitor.start()
        updateLevel()
        clock.start { [weak self] jobs in self?.wake(jobs) }
    }

    /// One wake of the clock. `jobs` are those that are due.
    func wake(_ jobs: Set<WakeJob>, counters: @autoclosure () -> Counters? = readCounters(), at now: TimeInterval = BandwidthClock.now()) {
        if jobs.contains(.wifi) { wifiMonitor.poll() }
        // At every wake: router trials and the HTTPS fallback have their own times.
        pollProbes(at: now)
        guard jobs.contains(.tick) else { return }
        // First, because it finds out whether the Mac has slept.
        tick(counters: counters(), at: now)
        if identityJob.isDue(at: now) { idQ.async { [weak self] in self?.refreshIdentity() } }
        if statsJob.isDue(at: now) { flushLog(at: now) }
        if heartbeatJob.isDue(at: now) { heartbeat(at: now) }
    }

    /// Call this whenever something changed that decides how much work the app may do.
    func updateLevel() {
        clock.change(to: .current(menuOpen: menuIsOpen, trouble: liveProbes.trouble, lasting: liveProbes.troubleIsLasting,
                                  onBattery: power?.onBattery ?? false))
        health.probeInterval = clock.intervals.probe
        localHealth.probeInterval = clock.intervals.probe
        appBandwidthMonitor.setSampling(clock.intervals.sampleApps)
    }

    /// Also call this after `bumpEpoch`, so that a new start does not wait for the next wake.
    func pollProbes(at now: TimeInterval = BandwidthClock.now()) {
        guard isRunning, hasResolvedIdentity else { return }
        liveProbes.poll(identity: identity, epoch: snapshotProbeContext().epoch, paused: speedTestRunning,
                        interval: clock.intervals.probe, now: now)
    }

    func applicationWillTerminate(_ notification: Notification) {
        isRunning = false
        speedControl?.cancel()
        speedControl = nil
        speedTestRunning = false
        speedTestCancelling = false
        clock = WakeClock(level: clock.level)
        watchdog = Watchdog()
        termSource?.cancel()
        termSource = nil
        power = nil
        if let napGuard {
            ProcessInfo.processInfo.endActivity(napGuard)
            self.napGuard = nil
        }
        removeObservers()
        appBandwidthMonitor.stop()
        wifiMonitor.stop()
        pathMonitor?.cancel()
        pathMonitor = nil
        keep(watch.finish())
        history?.flush()
        // Finish queued writes or an in-progress compaction before the process exits.
        statsQ.sync {}
        let defaults = UserDefaults.standard
        if defaults.integer(forKey: Self.runningPIDKey) == Int(getpid()) { defaults.removeObject(forKey: Self.runningPIDKey) }
        ProbeLog.shared.flush()
        DiagLog.shared.info("app", "quit after \(String(format: "%.1f", (BandwidthClock.now() - launchedAt) / 3600))h")
        DiagLog.shared.flush()
    }

    // MARK: - Diagnostics

    func logLaunch() {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = "\(info["CFBundleShortVersionString"] as? String ?? "?") (\(info["CFBundleVersion"] as? String ?? "?"))"
        DiagLog.shared.info("app", "launch Beacon \(version) pid=\(getpid()) macOS \(ProcessInfo.processInfo.operatingSystemVersionString)"
            + " path=\(Bundle.main.bundlePath) fd_limit=\(ResourceUsage.softFileLimit().map(String.init) ?? "?")")
        // A previous copy that is gone but never cleared its pid ended without quitting normally.
        let defaults = UserDefaults.standard
        let previous = Int32(truncatingIfNeeded: defaults.integer(forKey: Self.runningPIDKey))
        if previous > 0, previous != getpid(), kill(previous, 0) != 0, errno == ESRCH {
            DiagLog.shared.warn("app", "previous run (pid \(previous)) ended without quitting normally;"
                                + " crash reports, if any, are in ~/Library/Logs/DiagnosticReports")
        }
        defaults.set(Int(getpid()), forKey: Self.runningPIDKey)
    }

    func heartbeat(at now: TimeInterval = BandwidthClock.now()) {
        let mb = ResourceUsage.footprintBytes().map { String(format: "%.1f", Double($0) / 1e6) } ?? "?"
        let sinceCycle = lastCycleAt.map { String(format: "%.0fs", now - $0) } ?? "never"
        let cpu = ResourceUsage.cpuSeconds()
        let uptime = max(1, now - launchedAt)
        let cpuText = String(format: " cpu=%.1fs(%.2f%%) helpers_cpu=%.1fs(%.2f%%)",
                             cpu.own, cpu.own / uptime * 100, cpu.helpers, cpu.helpers / uptime * 100)
        DiagLog.shared.info("heartbeat", String(format: "uptime=%.2fh", (now - launchedAt) / 3600)
            + " fds=\(ResourceUsage.openFileDescriptors().map(String.init) ?? "?")"
            + " threads=\(ResourceUsage.threadCount().map(String.init) ?? "?") footprint=\(mb)MB"
            + " last_probe=\(sinceCycle) ago\(cpuText) \(Diagnostics.shared.summary)"
            + " network=\(identity.network ?? "-") type=\(identity.type) level=\(clock.level.rawValue)"
            + " menu_bar=[\(menuBarPlace(at: now)?.text ?? "not known yet")]")
        // The probe loop has no unbounded waits, so a long silence while awake means a bug.
        let quiet = now - max(lastCycleAt ?? launchedAt, lastWakeAt)
        if quiet > Configuration.logging.probeQuietWarning {
            DiagLog.shared.error("probe", "no probe results for \(Int(quiet))s while awake", throttleKey: "probe-stall")
        }
    }

    func observeSleepAndWake() {
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                DiagLog.shared.info("power", "sleep")
                guard let self else { return }
                self.keep(self.watch.sleep())
                self.statsQ.async { [history = self.history] in history?.flush() }
            }
        )
        workspaceObservers.append(
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                DiagLog.shared.info("power", "wake")
                self.lastWakeAt = BandwidthClock.now()
                self.reconnects.wake()
                RouteCache.shared.invalidate()
                // Wi-Fi takes a few seconds to rejoin; that is not loss on the network we measure.
                self.watch.wake()
                // Before the refresh below, or the alerts take this wake for a lost connection.
                self.restartHealth(reason: "wake")
                // The timer stood still during the sleep.
                self.clock.resync()
                self.wifiMonitor.poll()
                self.pollProbes()
                self.refresh()
                self.idQ.async { [weak self] in self?.refreshIdentity() }
            }
        )
    }

    func observeAppActivation() {
        notificationObservers.append(
            NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.notifier?.refreshPermission()
            }
        )
    }

    /// Network framework reports path changes at once; the 15s identity poll would lag.
    func startPathMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let lowData = path.isExpensive || path.isConstrained
            let isSatisfied = path.status == .satisfied
            let ifaces = path.availableInterfaces.map { "\($0.name):\($0.type)" }.joined(separator: ",")
            let summary = "\(path.status) [\(ifaces)]" + (path.isExpensive ? " expensive" : "")
                + (path.isConstrained ? " constrained" : "")
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if lowData != self.pathIsLowData {
                    self.pathIsLowData = lowData
                    self.updateSpeedAction()
                }
                self.reconnects.observe(connected: isSatisfied)
                // Every update, not only a changed summary: a quick switch between two networks
                // can leave the same interfaces and status behind.
                RouteCache.shared.invalidate()
                guard summary != self.lastPathSummary else { return }
                let first = self.lastPathSummary == nil
                self.lastPathSummary = summary
                self.updateTitle()
                DiagLog.shared.info("network", "path \(summary)")
                guard !first else { return }
                self.identityLock.lock(); self.pathGeneration &+= 1; self.identityLock.unlock()
                self.bumpEpoch()
                self.health.settle()
                self.localHealth.settle()
                self.pollProbes()
                self.idQ.async { [weak self] in self?.refreshIdentity() }
            }
        }
        monitor.start(queue: DispatchQueue(label: "beacon.path", qos: .utility))
        pathMonitor = monitor
    }

    /// Wi-Fi names need Location access; re-read them as soon as it changes, not on the next poll.
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        DiagLog.shared.info("network", "location access: \(Self.describe(manager.authorizationStatus))")
        RouteCache.shared.invalidate()
        idQ.async { [weak self] in self?.refreshIdentity() }
        wifiMonitor.poll()
        askForAlertPermission()
    }

    static func describe(_ status: CLAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "not yet decided (prompt pending)"
        case .restricted: return "restricted"
        case .denied: return "denied (Wi-Fi names unavailable)"
        case .authorizedAlways, .authorized: return "granted"
        @unknown default: return "unknown (\(status.rawValue))"
        }
    }

    func bumpEpoch() {
        identityLock.lock(); probeEpoch &+= 1; identityLock.unlock()
    }

    /// Drop measurements and in-flight cycles, then wait for the network to answer again.
    func restartHealth(reason: String) {
        bumpEpoch()
        health.reset(); healthDisplay.reset()
        recentTrouble = RecentTrouble()
        localHealth.reset(); localHealthDisplay.reset(); localHealth.settle()
        health.settle()
        lastInternetChecks = nil; lastCaptive = nil
        reports = (nil, nil)
    }

    /// Publishes the smoothed score and logs every visible change.
    private func publishHealth() {
        // The score and access flags are what the user sees change; loss, jitter and latency
        // move with every report and go to the summary.
        if localHealthDisplay.publish(), let h = localHealthDisplay.shown {
            let title = localHealth.menuTitle(router: identity.localRouter?.address, report: h)
            ProbeLog.shared.record("local-health", key: "local-health",
                                   state: "\(Self.healthBand(h.score)) \(localHealth.method.rawValue)", detail: title, title)
        }
        if healthDisplay.publish(), let h = healthDisplay.shown {
            let flags = "outage=\(!h.internetReachable) websites_failing=\(h.websitesFailing) ipv4_unavailable=\(h.ipv4Unavailable) ipv6_reachable=\(h.ipv6Reachable) dns_failing=\(h.dnsFailing)"
            let measures = "loss=\(String(format: "%.3f", h.loss))"
                + " jitter=\(h.jitterMs.map { String(format: "%.1f", $0) } ?? "-")"
                + " latency=\(h.latencyMs.map { String(format: "%.1f", $0) } ?? "-")"
            ProbeLog.shared.record("health", key: "health", state: "\(Self.healthBand(h.score)) \(flags)",
                                   detail: "\(h.score)% \(measures)", "\(h.score)% \(measures) \(flags)")
        }
    }

    /// Scores wander by a point or two on a healthy link. The log treats a score as changed
    /// when it crosses 95, where the menu starts to show a warning colour, or moves to
    /// another ten below that.
    static func healthBand(_ score: Int) -> String {
        score >= 95 ? "95-100%" : "\(score / 10 * 10)-\(min(94, score / 10 * 10 + 9))%"
    }

    func setIdentity(_ new: Identity) {
        identity = new
        identityLock.lock(); identityForProbe = new; identityLock.unlock()
    }

    func snapshotIdentity() -> Identity {
        identityLock.lock(); defer { identityLock.unlock() }
        return identityForProbe
    }

    func snapshotProbeContext() -> (identity: Identity, epoch: Int) {
        identityLock.lock(); defer { identityLock.unlock() }
        return (identityForProbe, probeEpoch)
    }

    func appendStatsLine(_ line: String) {
        statsQ.async { [self] in
            do { try statsLog.append(line, to: statsURL) }
            catch {
                DiagLog.shared.error("stats", "unable to append stats log: \(error.localizedDescription)",
                                     throttleKey: "stats-append")
            }
        }
    }

    func refreshIdentity() {
        let epoch = snapshotProbeContext().epoch
        let new = resolveIdentity()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // Discovery may take seconds (SSID permission and helper fallbacks). A path
            // change during that work invalidates its result just like an old probe reply.
            guard epoch == self.snapshotProbeContext().epoch else {
                self.idQ.async { [weak self] in self?.refreshIdentity() }
                return
            }
            self.applyIdentity(new)
        }
    }

    /// Initial discovery establishes a baseline; only subsequent changes clear measurements.
    func applyIdentity(_ new: Identity, counters: @autoclosure () -> Counters? = readCounters(), at now: TimeInterval = BandwidthClock.now()) {
        if !hasResolvedIdentity {
            setIdentity(new)
            hasResolvedIdentity = true
            bandwidth = BandwidthTracker(counters: counters(), at: now)
            probeStats = ProbeStatsWindow(at: now)
            health.settle(at: now); localHealth.settle(at: now)
            startAppBandwidth()
            updateSpeedAction()
            DiagLog.shared.info("network", "initial identity iface=\(new.iface ?? "-") type=\(new.type) router=\(new.router ?? "-")")
            keep(watch.networkChanged(to: new, at: Date()))
            pollProbes()
            refresh()
            return
        }
        let changed = !new.sameNetwork(as: identity)
        // A roam is logged by the Wi-Fi monitor.
        if !changed, identity.isUnnamedWiFi, !new.isUnnamedWiFi {
            DiagLog.shared.info("network", "same link now identified as network=\(new.network ?? "-") bssid=\(new.bssid ?? "-")")
        }
        if changed {
            DiagLog.shared.info("network", "identity iface=\(new.iface ?? "-") type=\(new.type)"
                + " network=\(new.network ?? "-") bssid=\(new.bssid ?? "-") router=\(new.router ?? "-")"
                + " rssi=\(new.rssi.map(String.init) ?? "-") channel=\(new.channel.map(String.init) ?? "-")")
            let counters = counters()
            recordTraffic(counters, at: now)
            flushLog(at: now)
            bandwidth.resetConnection(counters: counters, at: now)
            resetAppBandwidth(at: now)
            recentLats = []
            lastLatMs = nil; lastLatSrc = nil; lastLatAt = nil
            restartHealth(reason: "network change")
        }
        setIdentity(new)
        guard changed else { return }
        keep(watch.networkChanged(to: new, at: Date()))
        pollProbes()
        refresh()
    }

    func startAppBandwidth() {
        appBandwidthMonitor.start { [weak self] snapshot in self?.showAppBandwidth(snapshot) }
    }

    func resetWindow(at: TimeInterval = BandwidthClock.now()) {
        probeStats = ProbeStatsWindow(at: at)
        bandwidth.resetWindow()
    }

    func noteLatency(_ ms: Double, src: String?) {
        guard let ms = finiteNonNeg(ms) else { return }
        lastLatMs = ms; lastLatAt = BandwidthClock.now()
        pushLatency(ms, src: src, into: &recentLats, source: &lastLatSrc, limit: Configuration.monitoring.displayLatencyReadings)
        probeStats.recordLatency(ms, source: src)
    }

    func tick(counters: Counters? = readCounters(), at: TimeInterval = BandwidthClock.now()) {
        guard hasResolvedIdentity else { return }
        recordTraffic(counters, at: at)
        showTopApps(at: at)
        refresh(at: at)
    }

    /// A gap means that the Mac has slept. The notice of the wake can come later or not at all, so
    /// this ends the stats line where the gap began.
    private func recordTraffic(_ counters: Counters?, at now: TimeInterval) {
        guard case .gap(let endedAt) = bandwidth.record(counters, at: now, interval: clock.intervals.tick) else { return }
        lastWakeAt = now
        resetAppBandwidth(at: now)
        flushLog(at: endedAt, resetAt: now)
    }

    /// Calculates the reports once and gives the same values to the history, the alerts, the menu
    /// bar and the menu. Probe results only wait for the next tick. That comes at once when they are
    /// a sign of trouble, because the level changes then.
    func refresh(at now: TimeInterval = BandwidthClock.now()) {
        guard hasResolvedIdentity else { return updateTitle() }
        reports = (health.report(now: now), localHealth.report(now: now))
        healthDisplay.add(reports.internet)
        localHealthDisplay.add(reports.router)
        publishHealth()
        keep(watch.update(identity: identity, internet: reports.internet, router: reports.router, loginPage: lastCaptive,
                          allowed: alertSettings.allowed, at: Date()))
        logDiagnosis()
        updateTitle()
    }

    /// Stores, logs or sends what the watch found.
    func keep(_ output: ConnectionWatch.Output) {
        for point in output.points { history?.record(point) }
        for event in output.events {
            history?.record(event)
            switch event {
            case .outageStarted(let at, let location):
                DiagLog.shared.warn("outage", "started at \(at.formatted(.iso8601)) location=\(location.rawValue)")
            case .outageEnded(let at):
                DiagLog.shared.info("outage", "ended at \(at.formatted(.iso8601))")
            case .roam(let roam):
                func end(_ bssid: String, _ rssi: Int?, _ channel: Int?) -> String {
                    "\(bssid) rssi=\(rssi.map(String.init) ?? "-") channel=\(channel.map(String.init) ?? "-")"
                }
                DiagLog.shared.info("wifi", "roam network=\(roam.ssid) from \(end(roam.fromBSSID, roam.rssiBefore, roam.fromChannel))"
                    + " to \(end(roam.toBSSID, roam.rssiAfter, roam.toChannel))")
            case .networkChanged: break   // `applyIdentity` has logged the whole identity.
            }
        }
        for alert in output.alerts { notifier?.send(alert) }
    }

    /// The numbers in the evidence change all the time, so they alone are no change.
    private func logDiagnosis() {
        guard let found = watch.diagnosis,
              found.location != loggedDiagnosis?.location || found.summary != loggedDiagnosis?.summary else { return }
        loggedDiagnosis = found
        DiagLog.shared.info("diagnosis", ([found.location.rawValue, found.summary] + found.evidence).joined(separator: " | "))
    }

    /// The switch of the radio is not a matter of the next tick.
    private func receiveWiFi(_ reading: WiFiReading) {
        let isNewState = reading.state != wifiState
        wifiState = reading.state
        keep(watch.add(reading))
        if isNewState { refresh() } else { showRows() }
    }

    func showAppBandwidth(_ snapshot: AppBandwidthSnapshot?, at: TimeInterval = BandwidthClock.now()) {
        appBandwidthDisplay.record(snapshot, at: at)
        connectionDisplay.record(snapshot?.connections, at: at)
        showTopApps(at: at)
    }

    func resetAppBandwidth(at: TimeInterval = BandwidthClock.now()) {
        appBandwidthMonitor.reset()
        appBandwidthDisplay.restart(at: at)
        connectionDisplay = ConnectionDisplay()
        showTopApps(at: at)
    }

    /// Draws the menu bar item, and the menu while it is open.
    func updateTitle() {
        guard hasResolvedIdentity else {
            if menuBarStyle == .icon {
                statusRenderer?.render(icon: .measuring, help: "Beacon is measuring…")
            } else {
                statusRenderer?.render(lat: "…", health: StatusBarRenderer.calibratingText,
                                       down: "0B", up: "0B", showThroughput: false, calibrating: true)
            }
            showRows()
            return
        }
        let lat: String
        let report = shownHealth
        var calibrating = false
        if let latency = shownLatency {
            let n = Int(latency.rounded())
            // ~ marks a non-ICMP approximation (HTTP trace)
            lat = lastLatSrc == LatencySource.icmp.rawValue ? "\(n)ms" : "~\(n)ms"
            calibrating = report == nil
        } else { lat = "✕" }
        let recent = recentTrouble.labels()
        let baseHealth = report.map { "\($0.score)%" } ?? (calibrating ? StatusBarRenderer.calibratingText : "")
        let hasWarning = !recent.isEmpty || report?.ipv4Unavailable == true
        let healthText = hasWarning ? "\(baseHealth) ⚠" : baseHealth
        if menuBarStyle == .icon {
            statusRenderer?.render(icon: statusIcon(hasWarning: hasWarning),
                                   help: "Beacon: latency \(lat)" + (report.map { ", health \($0.score)%" } ?? ""))
        } else {
            statusRenderer?.render(lat: lat, health: healthText,
                                   down: fmtRate(bandwidth.display.down), up: fmtRate(bandwidth.display.up),
                                   showThroughput: menuBarStyle == .throughput, calibrating: calibrating, hasWarning: hasWarning)
        }
        showRows()
    }

    /// What the user should know first comes first.
    func statusIcon(hasWarning: Bool) -> StatusIcon {
        if identity.type == NetType.offline || reports.internet?.internetReachable == false { return .offline }
        if hasWarning || watch.diagnosis.map({ $0.location != .none && $0.location != .unknown }) == true { return .trouble }
        return reports.internet == nil ? .measuring : .good
    }

    /// The smoothed score, but only while there are measurements for one.
    var shownHealth: HealthReport? { reports.internet == nil ? nil : healthDisplay.shown }

    /// The median of the last rounds, or nil when they are too old.
    var shownLatency: Double? {
        guard let at = lastLatAt, BandwidthClock.now() - at <= Configuration.monitoring.latencyStaleAfter else { return nil }
        return finiteNonNeg(median(recentLats) ?? lastLatMs ?? .nan)
    }

    private func selectWANFamily(_ family: IPVersion) {
        guard health.wanFamily != family else { return }
        health.selectWANFamily(family); healthDisplay.reset()
        recentLats.removeAll(); lastLatMs = nil; lastLatAt = nil; lastLatSrc = nil
        recentTrouble = RecentTrouble()
        DiagLog.shared.info("probe", "WAN measurements switched to \(family.rawValue)")
    }

    /// All callbacks arrive on the main thread; old-network and speed-test results are discarded.
    func receiveProbe(epoch: Int, event: LiveProbes.Event) {
        guard epoch == snapshotProbeContext().epoch, !speedTestRunning else {
            Diagnostics.shared.count(.discardedCycles); return
        }
        let now = HealthTracker.now(), date = Date(), interval = clock.intervals.probe
        lastCycleAt = now
        switch event {
        case .wanFamily(let family):
            selectWANFamily(family)
        case .wan(let family, let slot, let started, let outcome, let gatewayMs):
            selectWANFamily(family)
            let verdict = LiveProbes.verdict(outcome, gatewayMs: gatewayMs)
            let recorded = health.recordTarget(slot: slot, verdict: verdict, started: started, at: now)
            recentTrouble.record(verdict, target: "wan-\(slot)", label: "network", at: now, interval: interval)
            keep(watch.ping("\(family.rawValue)-\(slot)", verdict, started: date.addingTimeInterval(started - now), at: date))
            if case .wan(let ms) = verdict {
                lastLatMs = ms; lastLatAt = now; lastLatSrc = LatencySource.icmp.rawValue
                recentLats = health.latencyReadings(now: now)
            }
            probeStats.recordWAN(verdict)
            Diagnostics.shared.count(.probeCycles)
            let target = Latency.icmpTargets(for: health.wanFamily)[slot]
            var state = "lost", replyMs: Double?
            switch verdict {
            case .wan(let ms): state = "reply"; replyMs = ms
            case .onPath: state = "on-path"
            case .noReply: break
            case .unmeasured: state = "unmeasured"
            }
            ProbeLog.shared.record("probe", key: target, state: recorded ? state : state + " unrecorded", ms: replyMs,
                                   "target \(target) \(outcome) verdict=\(verdict) recorded=\(recorded)")
        case .router(let result):
            if localHealth.method != result.method { localHealthDisplay.reset() }
            localHealth.record(result.outcome, method: result.method)
            let verdict: Latency.EchoVerdict
            switch result.outcome {
            case .reply(let r):
                verdict = .wan(r.ms); probeStats.recordRouter(r.ms)
            case .lost: verdict = .noReply
            case .unmeasured: verdict = .unmeasured
            }
            recentTrouble.record(verdict, target: "router-\(result.method.rawValue)", label: "router", at: now, interval: interval)
            var state = "lost", replyMs: Double?
            switch verdict {
            case .wan(let ms): state = "reply"; replyMs = ms
            case .unmeasured: state = "unmeasured"
            default: break
            }
            ProbeLog.shared.record("probe", key: "router \(result.method.rawValue)", state: state, ms: replyMs,
                                   "router \(result.method.rawValue) \(verdict)")
        case .websites(let checks):
            health.recordIPWeb(checks)
            let started = liveProbes.websitesStarted ?? now
            keep(watch.websites(checks, started: date.addingTimeInterval(started - now), at: date))
            if !checks.combined.isEmpty {
                lastInternetChecks = checks.combined
                if !checks.combined.values.contains(true) { recentTrouble.websitesFailed(at: now) }
            }
            ProbeLog.shared.record("probe", key: "websites",
                                   state: "ipv4=\(checks.status(for: .ipv4).rawValue) ipv6=\(checks.status(for: .ipv6).rawValue)",
                                   "websites \(checks)")
        case .portal(let portal):
            health.recordPortal(portal == .portal)
            lastCaptive = portal == .portal
            ProbeLog.shared.record("probe", key: "portal", state: "\(portal)", "portal \(portal)")
        case .fallback(let family, let ms):
            selectWANFamily(family)
            health.recordFallback(ms)
            keep(watch.fallback(ms, at: date))
            // A fallback that overlapped an ICMP recovery must not replace newer ping latency.
            let freshPing = lastLatSrc == LatencySource.icmp.rawValue
                && lastLatAt.map { now - $0 < Configuration.monitoring.wanFreshFor } == true
            if !freshPing {
                if let ms { noteLatency(ms, src: LatencySource.http.rawValue) }
                recentTrouble.record(ms.map { .wan($0) } ?? .noReply, target: "http", label: "network", at: now, interval: interval)
            }
            ProbeLog.shared.notable("probe", "fallback \(ms.map(String.init(describing:)) ?? "failed")")
        }
    }

    func flushLog(at: TimeInterval = BandwidthClock.now(), resetAt: TimeInterval? = nil) {
        let secs = at - probeStats.startedAt
        defer { resetWindow(at: resetAt ?? at) }
        guard secs > 0, bandwidth.window.sampleCount > 0 || probeStats.hasMeasurements else { return }
        let rates = bandwidth.window.average
        let snapshotAt = HealthTracker.now()
        let report = health.report(now: snapshotAt)
        let transport = health.transportReport(now: snapshotAt)
        let local = localHealth.report(now: snapshotAt)
        let webFresh = health.hasFreshWebCheck(now: snapshotAt)
        let diagnostics = HealthStatsSnapshot(report: report, transport: transport, local: local,
            reconnects5m: reconnects.count(now: snapshotAt),
            recentTrouble: recentTrouble.labels(now: snapshotAt), webChecksFresh: webFresh)
        var obj = buildSampleJSON(id: identity, secs: secs, latMs: median(probeStats.latencies),
                                  latMin: probeStats.latencies.min(), latMax: probeStats.latencies.max(),
                                  latSrc: probeStats.latencySource, gwMs: median(probeStats.routerLatencies),
                                  loss: probeStats.loss, rejected: probeStats.rejected, down: rates.down, up: rates.up,
                                  downPeak: bandwidth.window.peak.down, upPeak: bandwidth.window.peak.up,
                                  health: report == nil ? nil : healthDisplay.shown?.score,
                                  internetChecks: lastInternetChecks, captive: lastCaptive,
                                  localHealth: local == nil ? nil : localHealthDisplay.shown,
                                  localMethod: local == nil ? nil : localHealth.method)
        obj.merge(diagnostics.json) { _, new in new }
        obj["connections"] = connectionDisplay.fresh(at: snapshotAt)?.json as Any? ?? NSNull()
        if let line = jsonLine(obj) { appendStatsLine(line) }
    }
}
