// Where does macOS put a menu bar item when the bar is full, what does the app itself learn about it, and does
// a saved position give the item a place? For the trial only.
import AppKit

final class Trial: NSObject, NSApplicationDelegate {
    var item: NSStatusItem?
    let started = Date()

    func say(_ text: String) { print(String(format: "%5.1f ", Date().timeIntervalSince(started)) + text); fflush(stdout) }

    func place(_ name: String) {
        guard let item, let window = item.button?.window else { return say("\(name): no window") }
        let f = window.frame
        let saved = UserDefaults.standard.dictionaryRepresentation().filter { $0.key.contains("NSStatusItem") }.map { "\($0.key)=\($0.value)" }.sorted()
        say("\(name): x=\(f.minX) y=\(f.minY) width=\(f.width) occlusion=\(window.occlusionState.contains(.visible) ? "visible" : "hidden")"
            + " window.isVisible=\(window.isVisible) screen=\(window.screen == nil ? "none" : "yes") saved=\(saved)")
    }

    func make(preferred: Double?, name: String?) {
        if let item { NSStatusBar.system.removeStatusItem(item) }
        item = nil
        if let preferred, let name { UserDefaults.standard.set(preferred, forKey: "NSStatusItem Preferred Position \(name)") }
        let new = NSStatusBar.system.statusItem(withLength: 24)
        if let name { new.autosaveName = name }
        let image = NSImage(systemSymbolName: "dot.radiowaves.left.and.right", accessibilityDescription: "Trial")
        image?.isTemplate = true
        new.button?.image = image
        item = new
    }

    func picture(_ name: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "/tmp/out/\(name).png"]
        try? p.run(); p.waitUntilExit()
        say("picture \(name)")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak self] note in
            guard let self, let w = note.object as? NSWindow, w === self.item?.button?.window else { return }
            self.place("occlusion changed")
        }
        if let screen = NSScreen.main {
            say("screen \(screen.frame) right of the notch \(screen.auxiliaryTopRightArea.map { "\($0)" } ?? "-")")
        }
        let steps: [(Double, () -> Void)] = [
            (0.0, { self.make(preferred: nil, name: nil); self.place("new, no position, at once") }),
            (0.1, { self.place("after 0.1 s") }),
            (1.0, { self.place("after 1 s") }),
            (3.0, { self.place("after 3 s"); self.picture(CommandLine.arguments[1] + "-plain") }),
            (4.5, { self.make(preferred: 0, name: "Trial"); self.place("position 0, at once") }),
            (5.5, { self.place("after 1 s") }),
            (7.5, { self.place("after 3 s"); self.picture(CommandLine.arguments[1] + "-first") }),
            (9.0, { self.make(preferred: nil, name: "Trial"); self.place("the same name again, without setting it") }),
            (12.0, { self.place("after 3 s"); self.picture(CommandLine.arguments[1] + "-again") }),
            (13.0, { if let item = self.item { NSStatusBar.system.removeStatusItem(item) }; self.item = nil; self.make(preferred: nil, name: nil); self.place("no name, at once") }),
            (16.0, { self.place("after 3 s"); self.picture(CommandLine.arguments[1] + "-noname") }),
            (17.0, { NSApp.terminate(nil) }),
        ]
        for (at, work) in steps { Timer.scheduledTimer(withTimeInterval: at + 0.2, repeats: false) { _ in work() } }
    }
}

let trial = Trial()
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
app.delegate = trial
app.run()
