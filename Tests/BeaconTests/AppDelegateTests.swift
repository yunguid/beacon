import AppKit
import Testing
import UserNotifications
@testable import Beacon

/// The connections between the parts that only the app delegate makes. Nothing here is launched, so
/// no test reaches the network, macOS or the files of the person who runs it.
@Suite @MainActor struct AppDelegateTests {
    /// Keeps what the app would write.
    private final class App: AppDelegate {
        var statsLines: [[String: Any]] = []
        /// How long ago the Mac woke, as far as the app knew at each heartbeat.
        var heartbeats: [TimeInterval] = []

        override func appendStatsLine(_ line: String) {
            statsLines.append((try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] ?? [:])
        }
        override func heartbeat(at now: TimeInterval) { heartbeats.append(now - lastWakeAt) }

        var secondsOfStats: [Double?] { statsLines.map { $0["secs"] as? Double } }
    }

    /// A whole number, so that sums with it are exact.
    private let start = BandwidthClock.now().rounded(.down)
    private let wifi = Identity(iface: "en0", type: NetType.wifi, network: "Example Network", bssid: "02:00:00:00:00:01",
                                router: "192.0.2.1", rssi: -55, noise: -90, txRate: 400, channel: 44)

    /// Has measured for five seconds.
    private func runningApp() -> App {
        let app = App()
        app.identityJob = OccasionalJob(every: .infinity) // It would run helpers.
        app.hasResolvedIdentity = true
        app.setIdentity(wifi)
        app.bandwidth = BandwidthTracker(counters: Counters(), at: start)
        app.probeStats = ProbeStatsWindow(at: start)
        app.probeStats.recordWAN(.wan(20))
        app.tick(counters: Counters(), at: start + 5)
        return app
    }

    // MARK: Sleep

    @Test func aStatsLineLeavesOutTheTimeThatTheMacSlept() {
        let app = runningApp()
        app.wake([.tick], counters: Counters(), at: start + 3600)
        #expect(app.secondsOfStats == [5])
    }

    @Test func aNetworkThatChangedDuringSleepDoesNotAddTheSleepToAStatsLine() {
        let app = runningApp()
        var other = wifi
        other.router = "198.51.100.1"
        app.applyIdentity(other, counters: Counters(), at: start + 3600)
        #expect(app.secondsOfStats == [5])
    }

    /// macOS does not announce every wake, and the clock can run before the notice.
    @Test func aHeartbeatAfterSleepDoesNotTakeTheSleepForSilence() {
        let app = runningApp()
        app.wake([.tick], counters: Counters(), at: start + 3600)
        #expect(app.heartbeats == [0])
    }

    // MARK: Menu

    @Test func theSpeedTestCannotStartBeforeTheFirstNetworkIsKnown() {
        let app = AppDelegate(), menu = app.makeMenu()
        menu.update() // As AppKit does each time the menu opens.
        #expect(app.speedActionItem?.isEnabled == false)
    }

    @Test func theSpeedTestCannotBeChosenWhileItHasToWait() {
        let app = AppDelegate(), menu = app.makeMenu()
        app.hasResolvedIdentity = true
        func rowIs(_ title: String, enabled: Bool) -> Bool {
            app.updateRows()
            return menu.items.contains { $0 is KeepOpenMenuItem && $0.title.hasPrefix(title) && $0.isEnabled == enabled }
        }
        app.speedTestCooldownUntil = BandwidthClock.now() + 3600
        #expect(rowIs("Wait 3", enabled: false))
        // A running test can be cancelled at any time.
        app.speedTestRunning = true
        #expect(rowIs("Cancel speed test", enabled: true))
        app.speedTestRunning = false
        app.speedTestCooldownUntil = BandwidthClock.now()
        #expect(rowIs("Run speed test", enabled: true))
    }

    /// macOS shows its question once and blocks notifications until someone says yes, so a missed
    /// question must not stay unnoticed.
    @Test func blockedNotificationsHaveTheirRowInTheMenuItself() throws {
        let app = AppDelegate(), menu = app.makeMenu()
        let row = try #require(app.alertsBlockedItem)
        #expect(menu.items.contains(row))
        #expect(row.isHidden) // Nothing is blocked yet.
    }

    /// Otherwise the row would lie over its neighbors, with an empty space at the end of the menu.
    @Test func theSpeedTestRowHasItsHeightBeforeItAppears() throws {
        let app = AppDelegate()
        _ = app.makeMenu()
        let row = try #require(app.speedItem), height = try #require(row.view).frame.height
        #expect(row.isHidden)
        row.content = .detail(.result, "Testing download… 100 Mbps")
        #expect(row.view?.frame.height == height)
    }

    /// The rows below it are averages that move every ten seconds, so the latest reports differ from them.
    @Test func theFirstRowHasTheNumbersOfTheRowsBelow() {
        let app = AppDelegate()
        app.diagnosisItem = MenuReadoutItem(readout: .diagnosis(nil))
        app.hasResolvedIdentity = true
        app.setIdentity(wifi)
        app.reports = (HealthReport(score: 0, loss: 0.6, internetReachable: false), HealthReport(score: 100, loss: 0.02))
        _ = app.watch.update(identity: wifi, internet: app.reports.internet, router: app.reports.router, loginPage: false, allowed: [], at: Date())
        app.healthDisplay.add(HealthReport(score: 0, loss: 0.125, internetReachable: false))
        app.localHealthDisplay.add(HealthReport(score: 100, loss: 0.01))
        #expect(app.healthDisplay.publish() && app.localHealthDisplay.publish())
        app.updateRows()
        #expect(app.diagnosisItem?.content.value == "The internet connection is down. Restart the modem or ask your provider.")
        #expect(app.diagnosisItem?.content.detail == "No website loads · Internet loss 12% · Router loss 1%")
    }

    // MARK: Window and menu bar

    /// The window is the only place for them while the menu bar has no room for Beacon.
    @Test func theWindowSaysTheSameAsTheMenu() {
        let app = AppDelegate(), menu = app.makeMenu()
        defer { withExtendedLifetime(menu) {} } // its rows do not keep it
        app.updateRows()
        #expect(app.overview().tiles.map(\.detail) == ["identifying network…", "identifying network…", "measuring…", ""])
        #expect(!app.overview().canRunSpeedTest)

        app.hasResolvedIdentity = true
        app.setIdentity(wifi)
        app.reports.internet = HealthReport(score: 97, loss: 0.01)
        app.healthDisplay.add(app.reports.internet)
        _ = app.healthDisplay.publish()
        app.updateRows()
        let now = app.overview()
        #expect(now.internet.value == "97%")
        #expect(now.tiles == [app.healthItem, app.localHealthItem, app.wifiItem, app.rateItem].compactMap { $0?.content })
        #expect(now.diagnosis == app.diagnosisItem?.content)
        #expect(now.canRunSpeedTest)
        #expect(now.speedTest == nil)
        app.speedResultExpiresAt = BandwidthClock.now() + 60
        #expect(app.overview().speedTest == app.speedItem?.content)
    }

    @Test func theIconShowsWhetherSomethingIsWrong() {
        let app = AppDelegate()
        app.setIdentity(wifi)
        #expect(app.statusIcon(hasWarning: false) == .measuring)
        app.reports.internet = HealthReport(score: 100, loss: 0)
        #expect(app.statusIcon(hasWarning: false) == .good)
        #expect(app.statusIcon(hasWarning: true) == .trouble)
        app.reports.internet = HealthReport(score: 0, loss: 1, internetReachable: false)
        #expect(app.statusIcon(hasWarning: true) == .offline)
        app.reports.internet = nil
        app.identity.type = NetType.offline
        #expect(app.statusIcon(hasWarning: false) == .offline)
    }

    /// At launch every item looks hidden, and the window must not say that the menu bar is full.
    @Test func thePlaceOfTheIconIsUnknownAtFirst() {
        _ = NSApplication.shared
        let app = AppDelegate(), item = NSStatusBar.system.statusItem(withLength: 24)
        defer { NSStatusBar.system.removeStatusItem(item) }
        app.statusRenderer = StatusBarRenderer(statusItem: item)
        #expect(app.menuBarPlace(at: app.launchedAt + 1) == nil)
        #expect(!app.overview().iconHasNoRoom)
        #expect(app.menuBarPlace(at: app.launchedAt + MenuBarPlace.settlesAfter) == app.statusRenderer?.place)
    }

    /// Whoever opens Beacon gets its window. After every login and after a restart by the watchdog it would be in the way.
    @Test func aLoginItemAndTheWatchdogOpenNoWindow() {
        func opening(_ reason: OSType?) -> NSAppleEventDescriptor {
            let event = NSAppleEventDescriptor(eventClass: 0x61657674, eventID: AEEventID(kAEOpenApplication), // 'aevt'
                                               targetDescriptor: nil, returnID: -1, transactionID: 0)
            if let reason { event.setParam(NSAppleEventDescriptor(enumCode: reason), forKeyword: AEKeyword(keyAEPropData)) }
            return event
        }
        #expect(AppDelegate.opensWindow(event: opening(nil), arguments: ["Beacon"]))
        #expect(AppDelegate.opensWindow(event: opening(1), arguments: ["Beacon"]))
        #expect(AppDelegate.opensWindow(event: nil, arguments: ["Beacon"]))
        #expect(!AppDelegate.opensWindow(event: opening(OSType(keyAELaunchedAsLogInItem)), arguments: ["Beacon"]))
        #expect(!AppDelegate.opensWindow(event: opening(nil), arguments: ["Beacon", LaunchOption.noWindow]))
    }

    /// The checks go on and fail, but the fault is neither IPv4 nor the internet.
    @Test func withoutANetworkTheInternetHealthRowNamesNoOtherFault() {
        let app = AppDelegate()
        app.healthItem = MenuReadoutItem(readout: .health(.health))
        app.hasResolvedIdentity = true
        app.identity.type = NetType.offline
        app.updateRows()
        #expect(app.healthItem?.content.value == "—")
        #expect(app.healthItem?.content.detail == "no network connection")

        app.reports.internet = HealthReport(score: 0, loss: 1, internetReachable: false, ipv4Unavailable: true)
        app.healthDisplay.add(app.reports.internet)
        _ = app.healthDisplay.publish()
        app.updateRows()
        #expect(app.healthItem?.content.value == "0%")
        #expect(app.healthItem?.content.detail == "no network connection")
    }

    @Test func cancellingSpeedTestDisablesReclickUntilCompletion() {
        let app = AppDelegate(), menu = app.makeMenu()
        defer { withExtendedLifetime(menu) {} }
        app.hasResolvedIdentity = true
        let control = SpeedTestControl()
        app.speedControl = control
        app.speedTestRunning = true
        app.updateRows()
        #expect(app.canRunSpeedTest)
        #expect(app.overview().speedCommand == "Cancel speed test")
        #expect(app.overview().canRunSpeedTest)

        app.runSpeedTest()
        #expect(control.isCancelled)
        #expect(app.speedTestCancelling)
        #expect(!app.canRunSpeedTest)
        #expect(app.speedActionTitle() == "Cancelling…")
        #expect(app.overview().speedCommand == "Cancelling…")
        #expect(!app.overview().canRunSpeedTest)
        #expect(app.speedActionItem?.title == "Cancelling…")
        #expect(app.speedActionItem?.isEnabled == false)
        #expect(app.speedItem?.content.detail == "Cancelling…")

        // Repeated clicks while cancelling stay disabled and do not restart a test.
        app.runSpeedTest()
        #expect(app.speedTestCancelling)
        #expect(!app.canRunSpeedTest)
    }

    @Test func menuWillHighlightUpdatesKeepOpenItemHighlightState() throws {
        _ = NSApplication.shared
        let app = AppDelegate(), menu = app.makeMenu()
        let speedItem = try #require(app.speedActionItem as? KeepOpenMenuItem)
        app.hasResolvedIdentity = true
        app.updateRows()
        #expect(!speedItem.isMenuHighlighted)

        app.menu(menu, willHighlight: speedItem)
        #expect(speedItem.isMenuHighlighted)

        let other = try #require(menu.items.first { $0 !== speedItem })
        app.menu(menu, willHighlight: other)
        #expect(!speedItem.isMenuHighlighted)

        app.menu(menu, willHighlight: speedItem)
        #expect(speedItem.isMenuHighlighted)
        app.menu(menu, willHighlight: nil)
        #expect(!speedItem.isMenuHighlighted)
    }

    @Test func mainMenuProvidesEditCommandsAppHideCommandsAndWindowsMenu() throws {
        _ = NSApplication.shared
        let previousWindowsMenu = NSApplication.shared.windowsMenu
        defer { NSApplication.shared.windowsMenu = previousWindowsMenu }
        let app = AppDelegate()
        let bar = app.makeMainMenu()

        let beaconMenu = try #require(bar.items.first { $0.title == "Beacon" }?.submenu)
        let hideOthers = try #require(beaconMenu.items.first { $0.title == "Hide Others" })
        #expect(hideOthers.action == #selector(NSApplication.hideOtherApplications(_:)))
        #expect(hideOthers.keyEquivalent == "h")
        #expect(hideOthers.keyEquivalentModifierMask == [.command, .option])
        let showAll = try #require(beaconMenu.items.first { $0.title == "Show All" })
        #expect(showAll.action == #selector(NSApplication.unhideAllApplications(_:)))

        let editMenu = try #require(bar.items.first { $0.title == "Edit" }?.submenu)
        let copy = try #require(editMenu.items.first { $0.title == "Copy" })
        #expect(copy.action == #selector(NSText.copy(_:)))
        #expect(copy.keyEquivalent == "c")
        let selectAll = try #require(editMenu.items.first { $0.title == "Select All" })
        #expect(selectAll.action == #selector(NSResponder.selectAll(_:)))
        #expect(selectAll.keyEquivalent == "a")

        let windowMenu = try #require(bar.items.first { $0.title == "Window" }?.submenu)
        #expect(NSApplication.shared.windowsMenu === windowMenu)
    }

    @Test func visibleTitledWindowCheckRecognizesAboutStylePanelsAndIgnoresBorderlessWindows() {
        _ = NSApplication.shared
        func open(_ style: NSWindow.StyleMask) -> NSWindow {
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100),
                                  styleMask: style, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.orderFrontRegardless()
            return window
        }
        let borderless = open(.borderless)
        let aboutPanel = open([.titled, .closable])
        defer { borderless.close(); aboutPanel.close() }
        #expect(!AppDelegate.hasVisibleTitledWindow(in: [borderless]))
        #expect(AppDelegate.hasVisibleTitledWindow(in: [borderless, aboutPanel]))
        aboutPanel.close()
        #expect(!AppDelegate.hasVisibleTitledWindow(in: [borderless, aboutPanel]))
    }

    @Test func terminationCancelsActiveSpeedTestAndClearsObservers() {
        let app = AppDelegate()
        let control = SpeedTestControl()
        app.speedControl = control
        app.speedTestRunning = true
        app.observeSleepAndWake()
        app.observeAppActivation()
        #expect(!app.workspaceObservers.isEmpty)
        #expect(!app.notificationObservers.isEmpty)

        app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        #expect(control.isCancelled)
        #expect(!app.speedTestRunning)
        #expect(!app.speedTestCancelling)
        #expect(app.speedControl == nil)
        #expect(app.workspaceObservers.isEmpty)
        #expect(app.notificationObservers.isEmpty)
        #expect(!app.isRunning)
    }

    @Test func notifierOmitsSoundUnlessAlertRequestsIt() {
        #expect(Notifier.presentationOptions(hasSound: false) == [.banner, .list])
        #expect(Notifier.presentationOptions(hasSound: true) == [.banner, .list, .sound])
    }
}
