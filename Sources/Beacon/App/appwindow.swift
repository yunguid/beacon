import AppKit

// The window and the icon in the Dock. macOS hides an item that has no room in the menu bar, and tells
// nobody. So opening Beacon always opens its window, and the Dock shows that Beacon runs.

extension AppDelegate {
    static let showInDockKey = "showInDock"
    /// On by default. Without it, a Mac with a full menu bar would show no trace of Beacon.
    var showInDock: Bool {
        get { UserDefaults.standard.object(forKey: Self.showInDockKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: Self.showInDockKey) }
    }

    @MainActor func makeWindow(history: HistoryStore) {
        let window = HistoryWindowController(history: history)
        window.currentOverview = { [weak self] in self?.overview() ?? Overview() }
        window.runSpeedTest = { [weak self] in self?.runSpeedTest() }
        // At the pointer, because the item in the menu bar may have no place on the screen.
        window.openMenu = { [weak self] in self?.menu?.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil) }
        historyWindow = window
        NSApplication.shared.mainMenu = makeMainMenu()
        updateDock(windowIsOpen: false)
        if !observesWindowClose {
            NotificationCenter.default.addObserver(self, selector: #selector(aWindowCloses), name: NSWindow.willCloseNotification, object: nil)
            observesWindowClose = true
        }
    }

    /// Without the attribute only the methods of the delegate protocols belong to the main actor.
    @MainActor @objc func showHistory(_ sender: Any?) {
        updateDock(windowIsOpen: true)
        historyWindow?.show()
    }

    /// nil while macOS may still be placing the item.
    func menuBarPlace(at now: TimeInterval = BandwidthClock.now()) -> MenuBarPlace? {
        now - launchedAt < MenuBarPlace.settlesAfter ? nil : statusRenderer?.place
    }

    /// Someone opened Beacon while it was running already, or clicked its icon in the Dock.
    @MainActor func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showHistory(nil)
        return false
    }

    /// Whoever opens an app wants to see it. A login item and the watchdog open it by themselves.
    static func opensWindow(event: NSAppleEventDescriptor?, arguments: [String]) -> Bool {
        // macOS marks the event that opens a login item.
        let atLogin = event?.eventID == AEEventID(kAEOpenApplication)
            && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
        return !atLogin && !arguments.contains(LaunchOption.noWindow)
    }

    @MainActor static func hasVisibleTitledWindow(in windows: [NSWindow]) -> Bool {
        windows.contains { $0.isVisible && $0.styleMask.contains(.titled) }
    }

    @MainActor @objc func toggleDock(_ sender: NSMenuItem) {
        showInDock.toggle()
        sender.state = showInDock ? .on : .off
        updateDock(windowIsOpen: Self.hasVisibleTitledWindow(in: NSApplication.shared.windows))
    }

    /// An app with an open window is always in the Dock, so that the window can be found again.
    @MainActor func updateDock(windowIsOpen: Bool) {
        let policy: NSApplication.ActivationPolicy = showInDock || windowIsOpen ? .regular : .accessory
        let app = NSApplication.shared
        if app.activationPolicy() != policy { app.setActivationPolicy(policy) }
    }

    /// For the window and for the About panel, which belongs to AppKit.
    @MainActor @objc private func aWindowCloses(_ notification: Notification) {
        let closed = notification.object as? NSWindow
        // The window counts as visible until the close is done.
        DispatchQueue.main.async { [weak self] in
            let app = NSApplication.shared
            guard HistoryWindowController.isLeftWithoutAWindow(after: closed, windows: app.windows) else { return }
            if app.isActive { app.hide(nil) }
            self?.updateDock(windowIsOpen: false)
        }
    }

    /// The menus at the left of the menu bar while Beacon is the active app.
    @MainActor func makeMainMenu() -> NSMenu {
        let bar = NSMenu()
        func add(_ title: String) -> NSMenu {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: ""), menu = NSMenu(title: title)
            item.submenu = menu
            bar.addItem(item)
            return menu
        }
        let beacon = add("Beacon")
        beacon.addItem(withTitle: "About Beacon", action: #selector(showAbout), keyEquivalent: "").target = self
        beacon.addItem(.separator())
        beacon.addItem(withTitle: "Hide Beacon", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = beacon.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        beacon.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        beacon.addItem(.separator())
        beacon.addItem(withTitle: "Quit Beacon", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = add("Edit")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Select All", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a")
        let window = add("Window")
        window.addItem(withTitle: "Show Beacon", action: #selector(showHistory), keyEquivalent: "0").target = self
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        NSApplication.shared.windowsMenu = window
        return bar
    }
}
