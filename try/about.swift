// How long does macOS need to show the standard About panel? Temporary.
import AppKit
let mode = Bundle.main.object(forInfoDictionaryKey: "Mode") as? String ?? "bare"
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
func log(_ text: String) { FileHandle.standardError.write("ABOUT \(mode): \(text)\n".data(using: .utf8)!) }
DispatchQueue.main.async {
    let start = Date()
    func since() -> String { String(format: "%.1f s", Date().timeIntervalSince(start)) }
    _ = app.applicationIconImage
    log("icon after \(since())")
    var options: [NSApplication.AboutPanelOptionKey: Any] = [.applicationName: "Test", .version: "1"]
    if mode.contains("credits") {
        options[.credits] = NSAttributedString(string: "A link", attributes: [.link: URL(string: "https://example.com")!, .font: NSFont.systemFont(ofSize: 13)])
    }
    app.activate(ignoringOtherApps: true)
    log("active after \(since())")
    app.orderFrontStandardAboutPanel(options: options)
    log("panel after \(since())")
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { log("next turn after \(since())"); exit(0) }
}
app.run()
