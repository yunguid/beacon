import AppKit

// The speed test in the menu: its command, its result row and the run itself.

extension AppDelegate {
    func updateSpeedTestRow(at now: TimeInterval = BandwidthClock.now()) {
        speedItem?.isHidden = !speedTestRunning && !(speedResultExpiresAt.map { now < $0 } ?? false)
    }

    func speedActionTitle() -> String {
        if speedTestRunning { return "Cancel speed test" }
        let wait = speedTestCooldownUntil - BandwidthClock.now()
        if wait > 0 { return "Wait \(Int(ceil(wait)))s before retesting" }
        return pathIsLowData ? "Run speed test (Low Data Mode)" : "Run speed test"
    }

    func speedBudgetDescription() -> String {
        if pathIsLowData { return "Uses up to \(SpeedTestConfig.lowDataBudget / 1_000_000) MB in Low Data Mode." }
        return "Uses \(SpeedTestConfig.standardBudget / 1_000_000) MB, up to \(SpeedTestConfig.fastLinkBudget / 1_000_000) MB on fast links."
    }

    @objc func runSpeedTest() {
        guard hasResolvedIdentity else { return }
        if speedTestRunning {
            speedControl?.cancel()
            speedItem?.content = .detail(.result, "Cancelling…")
            return
        }
        if BandwidthClock.now() < speedTestCooldownUntil {
            speedActionItem?.title = speedActionTitle()
            return
        }
        let lowData = pathIsLowData
        let config = lowData ? SpeedTestConfig.lowData : SpeedTestConfig.standard
        let control = SpeedTestControl()
        speedControl = control
        speedTestRunning = true
        speedResultExpiresAt = nil
        updateSpeedTestRow()
        watch.speedTest(isRunning: true, at: Date())
        bumpEpoch()
        pollProbes()
        speedActionItem?.title = speedActionTitle()
        speedItem?.content = .detail(.result, "Measuring latency…")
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
                    case .latency: self.speedItem?.content = .detail(.result, "Measuring latency…")
                    case .transfer(let direction, let mbps):
                        let rate = mbps.map { $0 < 10 ? String(format: " %.1f Mbps", $0) : String(format: " %.0f Mbps", $0) } ?? ""
                        self.speedItem?.content = .detail(.result, "Testing \(direction.rawValue)…\(rate)")
                    }
                }
            })
            var result = measured
            if !isCurrentNetwork() { result.networkChanged = true }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if !self.identity.sameNetwork(as: testIdentity) { result.networkChanged = true }
                self.speedTestRunning = false
                self.speedControl = nil
                // Cycles that overlapped the test measured our own traffic.
                self.watch.speedTest(isRunning: false, at: Date())
                self.bumpEpoch()
                self.pollProbes()
                self.speedActionItem?.title = self.speedActionTitle()
                let status = result.status
                self.speedTestCooldownUntil = BandwidthClock.now()
                    + (status == .ok ? config.cooldown : status == .cancelled ? 0 : config.failureCooldown)
                self.speedItem?.content = result.menuReadout
                self.speedResultExpiresAt = BandwidthClock.now() + config.resultLifetime
                self.updateSpeedTestRow()
                self.speedActionItem?.title = self.speedActionTitle()
                DiagLog.shared.info("speedtest", "\(status.rawValue) \(result.title) | \(result.detail)")
                let obj = SpeedTestStatsSnapshot(result: result, identity: testIdentity).json
                if let line = jsonLine(obj) { self.appendStatsLine(line) }
            }
        }
    }
}
