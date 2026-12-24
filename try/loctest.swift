// A tiny app that asks for Location in one of several ways, to see when macOS shows its question.
import AppKit
import CoreLocation

let mode = Bundle.main.object(forInfoDictionaryKey: "Mode") as? String ?? ""
func log(_ text: String) {
    let line = "LOC \(mode): \(text) active=\(NSApplication.shared.isActive)\n"
    let file = FileHandle(forWritingAtPath: "/tmp/loctest.log")
    file?.seekToEndOfFile(); file?.write(line.data(using: .utf8)!); try? file?.close()
}
final class Delegate: NSObject, NSApplicationDelegate, CLLocationManagerDelegate {
    let manager = CLLocationManager()
    var item: NSStatusItem?
    func applicationDidFinishLaunching(_ notification: Notification) {
        manager.delegate = self
        if mode.contains("agent") {
            item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            item?.button?.title = "LOC"
        }
        if mode.contains("activate") { NSApp.activate(ignoringOtherApps: true) }
        log("start, status \(manager.authorizationStatus.rawValue)")
        let ask = { [self] in
            if mode.contains("request") { manager.requestWhenInUseAuthorization() }
            if mode.contains("always") { manager.requestAlwaysAuthorization() }
            if mode.contains("update") { manager.startUpdatingLocation() }
            log("asked")
        }
        if mode.contains("later") { DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: ask) } else { ask() }
    }
    func applicationDidBecomeActive(_ notification: Notification) { log("became active") }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) { log("status \(manager.authorizationStatus.rawValue)") }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) { log("error \((error as NSError).code)") }
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) { log("a location") }
}
let app = NSApplication.shared
let delegate = Delegate()
app.delegate = delegate
app.run()
