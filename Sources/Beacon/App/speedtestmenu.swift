import AppKit

// The speed test in the menu: its command, its result row and the run itself.

extension AppDelegate {
    /// The row has this text while it is hidden too, so that it does not grow when it appears. AppKit
    /// then left it in the space for the lower row, and the menu had an empty end.
    static let speedTestStarts = MenuReadout.detail(.result, "Measuring latency…")

    func updateSpeedTestRow(at now: TimeInterval = BandwidthClock.now()) {
        speedItem?.isHidden = !speedTestIsShown(at: now)
    }

    /// A result stays for a few minutes.
    func speedTestIsShown(at now: TimeInterval = BandwidthClock.now()) -> Bool {
        speedTestRunning || speedResultExpiresAt.map { now < $0 } ?? false
    }

    /// Seconds until the next test may start. A running one can always be cancelled.
    private var speedTestWait: TimeInterval { speedTestRunning ? 0 : max(0, speedTestCooldownUntil - BandwidthClock.now()) }

    func speedActionTitle() -> String {
        if speedTestCancelling { return "Cancelling…" }
        if speedTestRunning { return "Cancel speed test" }
        if speedTestWait > 0 { return "Wait \(Int(ceil(speedTestWait)))s before retesting" }
        return pathIsLowData ? "Run speed test (Low Data Mode)" : "Run speed test"
    }

    var canRunSpeedTest: Bool { hasResolvedIdentity && !speedTestCancelling && speedTestWait == 0 }

    func updateSpeedAction() {
        speedActionItem?.title = speedActionTitle()
        speedActionItem?.isEnabled = canRunSpeedTest
    }

    func speedBudgetDescription() -> String {
        if pathIsLowData { return "Uses up to \(SpeedTestConfig.lowDataBudget / 1_000_000) MB in Low Data Mode." }
        return "Uses \(SpeedTestConfig.standardBudget / 1_000_000) MB, up to \(SpeedTestConfig.fastLinkBudget / 1_000_000) MB on fast links."
    }

    @objc func runSpeedTest() {
        guard hasResolvedIdentity else { return }
        if speedTestRunning {
            guard !speedTestCancelling else { return }
            speedTestCancelling = true
            speedControl?.cancel()
            speedItem?.content = .detail(.result, "Cancelling…")
            updateSpeedAction()
            return showRows()
        }
        guard speedTestWait == 0 else { return updateSpeedAction() }
        let lowData = pathIsLowData
        let config = lowData ? SpeedTestConfig.lowData : SpeedTestConfig.standard
        let control = SpeedTestControl()
        speedControl = control
        speedTestRunning = true
        speedTestCancelling = false
        speedResultExpiresAt = nil
        speedItem?.content = Self.speedTestStarts
        updateSpeedTestRow()
        watch.speedTest(isRunning: true, at: Date())
        bumpEpoch()
        pollProbes()
        updateSpeedAction()
        showRows()
        let testIdentity = identity
        identityLock.lock(); let testPath = pathGeneration; identityLock.unlock()
        // Path changes are seen at once; identity changes (a new SSID or router) a poll later.
        let isCurrentNetwork: () -> Bool = { [weak self] in
            guard let self else { return false }
            self.identityLock.lock(); let path = self.pathGeneration; self.identityLock.unlock()
            return path == testPath && self.snapshotIdentity().sameNetwork(as: testIdentity)
        }
        DiagLog.shared.info("speedtest", "start budget=\(config.budgetBytes)B lowData=\(lowData) network=\(testIdentity.network ?? "-")")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let measured = SpeedTest.run(config: config, lowData: lowData,
                                       makeTransport: { URLSessionSpeedTransport() }, control: control,
                                       isCurrentNetwork: isCurrentNetwork,
                                       progress: { p in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.speedControl === control, !control.isCancelled else { return }
                    switch p {
                    case .latency: self.speedItem?.content = Self.speedTestStarts
                    case .transfer(let direction, let mbps):
                        let rate = mbps.map { $0 < 10 ? String(format: " %.1f Mbps", $0) : String(format: " %.0f Mbps", $0) } ?? ""
                        self.speedItem?.content = .detail(.result, "Testing \(direction.rawValue)…\(rate)")
                    }
                    self.showRows()
                }
            })
            var result = measured
            if !isCurrentNetwork() { result.networkChanged = true }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if !self.identity.sameNetwork(as: testIdentity) { result.networkChanged = true }
                self.speedTestRunning = false
                self.speedTestCancelling = false
                self.speedControl = nil
                // Cycles that overlapped the test measured our own traffic.
                self.watch.speedTest(isRunning: false, at: Date())
                self.bumpEpoch()
                self.pollProbes()
                let status = result.status
                self.speedTestCooldownUntil = BandwidthClock.now()
                    + (status == .ok ? config.cooldown : status == .cancelled ? 0 : config.failureCooldown)
                self.speedItem?.content = result.menuReadout
                self.speedResultExpiresAt = BandwidthClock.now() + config.resultLifetime
                self.updateSpeedTestRow()
                self.updateSpeedAction()
                self.showRows()
                DiagLog.shared.info("speedtest", "\(status.rawValue) \(result.title) | \(result.detail)")
                let obj = SpeedTestStatsSnapshot(result: result, identity: testIdentity).json
                if let line = jsonLine(obj) { self.appendStatsLine(line) }
            }
        }
    }
}
