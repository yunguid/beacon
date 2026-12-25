import AppKit

// The menu: its rows, what they show while it is open, and its commands.

extension AppDelegate: NSMenuDelegate {
    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        // Otherwise AppKit enables every item that has an action.
        menu.autoenablesItems = false
        func row(_ readout: MenuReadout) -> MenuReadoutItem {
            let row = MenuReadoutItem(readout: readout)
            menu.addItem(row)
            return row
        }
        func command(_ title: String, _ action: Selector, in menu: NSMenu) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
            return item
        }
        diagnosisItem = row(.diagnosis(nil))
        healthItem = row(.health(.health))
        reconnectsItem = row(.message("0 reconnects in past 5 mins"))
        reconnectsItem?.isHidden = true
        localHealthItem = row(.health(.local))
        wifiItem = row(.wifi(nil))
        menu.addItem(.separator())
        rateItem = row(.row(.traffic, value: "—"))
        topAppsItem = row(.row(.topApps, value: "measuring…"))
        peakItem = row(.row(.peak, value: "—"))
        menu.addItem(.separator())
        speedItem = row(Self.speedTestStarts)
        speedItem?.isHidden = true
        let speedTest = KeepOpenMenuItem(title: speedActionTitle(), action: #selector(runSpeedTest), keyEquivalent: "")
        speedTest.target = self; speedTest.isEnabled = false; menu.addItem(speedTest); speedActionItem = speedTest
        speedTest.toolTip = speedBudgetDescription()
        menu.addItem(.separator())
        // Not in Options, because nobody looks there for the reason why no news came.
        alertsBlockedItem = command("Notifications are blocked in System Settings…", #selector(openAlertSettings), in: menu)
        _ = command("History…", #selector(showHistory), in: menu)

        let diagnosticsMenu = NSMenu()
        _ = command("Open stats file", #selector(revealStats), in: diagnosticsMenu)
        _ = command("Open diagnostic log", #selector(revealDiagnosticLog), in: diagnosticsMenu)
        let diagnostics = NSMenuItem(title: "Diagnostics", action: nil, keyEquivalent: "")
        diagnostics.submenu = diagnosticsMenu; menu.addItem(diagnostics)

        let optionsMenu = NSMenu()
        optionsMenu.autoenablesItems = false
        optionsMenu.addItem(.sectionHeader(title: "Menu bar"))
        for style in MenuBarStyle.allCases {
            let choice = command(style.title, #selector(chooseMenuBarStyle), in: optionsMenu)
            choice.representedObject = style.rawValue
            choice.state = style == menuBarStyle ? .on : .off
        }
        optionsMenu.addItem(.separator())
        command("Show Beacon in the Dock", #selector(toggleDock), in: optionsMenu).state = showInDock ? .on : .off
        optionsMenu.addItem(.separator())
        command("Show notifications", #selector(toggleAlerts), in: optionsMenu).state = alertSettings.alerts ? .on : .off
        weakWiFiAlertsItem = command("Show weak Wi-Fi notifications", #selector(toggleWeakWiFiAlerts), in: optionsMenu)
        weakWiFiAlertsItem?.state = alertSettings.weakWiFi ? .on : .off
        updateAlertItems()
        optionsMenu.addItem(.separator())
        _ = command("About Beacon", #selector(showAbout), in: optionsMenu)
        let options = NSMenuItem(title: "Options", action: nil, keyEquivalent: "")
        options.submenu = optionsMenu; menu.addItem(options)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Beacon", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        return menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        let now = BandwidthClock.now()
        menuIsOpen = true
        appBandwidthDisplay.menuOpened(at: now)
        // The rows have not changed since the menu was closed, so all of them are filled first.
        showTopApps(at: now)
        refresh(at: now)
        notifier?.refreshPermission()
        updateLevel()
    }

    func menuDidClose(_ menu: NSMenu) {
        menuIsOpen = false
        updateLevel()
    }

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        for menuItem in menu.items {
            if let keepOpen = menuItem as? KeepOpenMenuItem {
                keepOpen.setMenuHighlighted(menuItem === item)
            }
        }
    }

    // MARK: - Rows

    /// Rows change only while they can be seen, in the menu or in the window.
    func showRows() {
        if menuIsOpen { updateRows() }
        if let historyWindow { MainActor.assumeIsolated { historyWindow.refresh() } }
    }

    func updateRows() {
        updateSpeedTestRow()
        updateSpeedAction()
        speedActionItem?.toolTip = speedBudgetDescription()
        let now = overview()
        wifiItem?.isHidden = now.wifi == nil
        wifiItem?.content = now.wifi ?? .wifi(nil)
        healthItem?.content = now.internet
        localHealthItem?.content = now.router
        rateItem?.content = now.traffic
        guard hasResolvedIdentity else {
            topAppsItem?.content = .row(.topApps, value: "waiting for network…")
            return
        }
        diagnosisItem?.content = now.diagnosis
        let reconnectCount = reconnects.count()
        reconnectsItem?.isHidden = reconnectCount < Configuration.monitoring.reconnectWarningCount
        let reconnectMinutes = String(format: "%g", Configuration.monitoring.reconnectWindow / 60)
        reconnectsItem?.content = .message("\(reconnectCount) reconnects in past \(reconnectMinutes) mins")
        localHealthItem?.toolTip = identity.localRouter.map { "Router: \($0.address) on \($0.interface). Same scoring thresholds as internet health." }
        let peak = bandwidth.peak
        peakItem?.content = .row(.peak, value: peak == BandwidthRates() ? "—" : "\(fmtRate(peak.down))↓ / \(fmtRate(peak.up))↑")
    }

    /// The rows that the menu and the window share.
    func overview() -> Overview {
        var now = Overview()
        let radio = wifiMonitor.latest
        now.wifi = radio?.state == .noAdapter ? nil : .wifi(radio?.ifRecent(at: Date()))
        if speedTestIsShown() { now.speedTest = speedItem?.content }
        now.speedCommand = speedActionTitle()
        now.canRunSpeedTest = canRunSpeedTest
        now.iconHasNoRoom = menuBarPlace()?.hasNoRoom == true
        guard hasResolvedIdentity else {
            now.internet = .health(.health, status: "identifying network…")
            now.router = .health(.local, status: "identifying network…")
            now.traffic = .row(.traffic, value: "waiting for network…")
            return now
        }
        // Share the live five-round median with the menu bar, without health-report smoothing.
        var report = shownHealth
        report?.latencyMs = shownLatency
        report?.latencySources = shownLatency == nil ? [] : (lastLatSrc == LatencySource.icmp.rawValue ? [.icmp] : [.http])
        let routerReport = reports.router == nil ? nil : localHealthDisplay.shown
        now.diagnosis = .diagnosis(watch.diagnosis(internet: report, router: routerReport))
        // Without a network every check fails, and a reason such as "IPv4" would name the wrong fault.
        now.internet = identity.type == NetType.offline
            ? .health(.health, score: report?.score, parts: ["no network connection"], status: "no network connection")
            : healthMenuReadout(report)
        now.router = localHealth.menuReadout(router: identity.localRouter?.address, report: routerReport)
        now.traffic = .row(.traffic, value: "\(fmtRate(bandwidth.display.down))↓ / \(fmtRate(bandwidth.display.up))↑")
        return now
    }

    /// This row has a rhythm of its own, so it follows the time of the caller.
    func showTopApps(at now: TimeInterval) {
        if menuIsOpen { topAppsItem?.content = appBandwidthDisplay.readout(at: now) }
    }

    func healthMenuReadout(_ report: HealthReport?) -> MenuReadout {
        guard let h = report else { return .health(.health) }
        if h.dnsFailing, h.ipv4Unavailable || !h.internetReachable {
            return .health(.health, score: h.score, parts: ["⚠ DNS not resolving names; pings still answer"])
        }
        if h.ipv4Unavailable {
            return .health(.health, score: h.score, parts: [h.ipv6Reachable
                ? "⚠ IPv4 unavailable; IPv6 is working"
                : "⚠ IPv4 internet unavailable"])
        }
        if !h.internetReachable {
            return .health(.health, score: 0, parts: ["internet sites unreachable"])
        }
        var parts: [String] = []
        let sources = [LatencySource.icmp, .http].filter { h.latencySources.contains($0) }
            .map { $0 == .icmp ? "ICMP" : "HTTPS" }
        if !sources.isEmpty { parts.append(sources.joined(separator: "/")) }
        parts.append(String(format: "loss %.0f%%", h.loss * 100))
        if let j = h.jitterMs { parts.append(String(format: "jitter %.0fms", j)) }
        if let l = h.latencyMs { parts.append(String(format: "latency %.0fms", l)) }
        if h.websitesFailing { parts.append(h.dnsFailing ? "DNS lookups failed, rechecking" : "websites failed, rechecking") }
        return .health(.health, score: h.score, parts: parts)
    }

    // MARK: - Options

    @objc func chooseMenuBarStyle(_ sender: NSMenuItem) {
        guard let style = (sender.representedObject as? String).flatMap(MenuBarStyle.init) else { return }
        menuBarStyle = style
        UserDefaults.standard.set(style.rawValue, forKey: Self.menuBarStyleKey)
        for item in sender.menu?.items ?? [] where item.action == sender.action { item.state = item === sender ? .on : .off }
        updateTitle()
    }

    @objc func toggleAlerts(_ sender: NSMenuItem) {
        alertSettings.alerts.toggle()
        sender.state = alertSettings.alerts ? .on : .off
        askForAlertPermission()
        updateAlertItems()
    }

    @objc func toggleWeakWiFiAlerts(_ sender: NSMenuItem) {
        alertSettings.weakWiFi.toggle()
        sender.state = alertSettings.weakWiFi ? .on : .off
    }

    @objc func openAlertSettings(_ sender: Any?) { notifier?.openSystemSettings() }

    func updateAlertItems() {
        weakWiFiAlertsItem?.isEnabled = alertSettings.alerts
        alertsBlockedItem?.isHidden = !alertSettings.alerts || notifier?.permission != .blocked
    }

    /// macOS asks only once, and not before the question about Location is answered: two questions
    /// at the same time are easily dismissed together.
    func askForAlertPermission() {
        guard alertSettings.alerts, notifier?.permission == .notAsked,
              let locationManager, locationManager.authorizationStatus != .notDetermined else { return }
        notifier?.requestPermission()
    }

    // MARK: - Commands

    @objc func revealDiagnosticLog() {
        let log = DiagLog.shared
        log.info("app", "diagnostic log revealed")
        log.flush()
        let url = log.fileURL
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
    }

    @objc func revealStats() {
        let url = statsURL
        if !FileManager.default.fileExists(atPath: url.path) {
            try? Data().write(to: url)
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @MainActor @objc func showAbout(_ sender: Any?) {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = .center
        // The panel shows the credit to NetMenu as well. It comes from Info.plist.
        let credits = NSAttributedString(string: "Beacon on GitHub", attributes: [
            .link: URL(string: "https://github.com/yunguid/beacon")!,
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize),
            .paragraphStyle: paragraphStyle
        ])
        updateDock(windowIsOpen: true)
        NSApp.unhideWithoutActivation()
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "Beacon",
            .applicationVersion: short,
            .version: build,
            .credits: credits
        ])
    }
}
