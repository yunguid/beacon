// Covers the whole screen with a plain window: cover SECONDS. For the trial only.
import AppKit
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let window = NSWindow(contentRect: NSScreen.main!.frame, styleMask: [.borderless], backing: .buffered, defer: false)
window.backgroundColor = .gray
window.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)
window.orderFrontRegardless()
DispatchQueue.main.asyncAfter(deadline: .now() + Double(CommandLine.arguments[1])!) { exit(0) }
app.run()
