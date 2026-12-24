// A radio that takes its values from /tmp/wifi.txt, for a Mac without Wi-Fi. Temporary, never in the app.
// on|off name access-point signal noise rate channel width(1-4) band(1-3) standard(4-7)
import CoreWLAN
import Foundation

final class PretendRadio: WiFiRadio {
    static var values: [String] {
        ((try? String(contentsOfFile: "/tmp/wifi.txt", encoding: .utf8)) ?? "off").split(whereSeparator: \.isWhitespace).map(String.init)
    }
    private func number(_ index: Int) -> Double { let v = Self.values; return v.count > index ? Double(v[index]) ?? 0 : 0 }
    private func text(_ index: Int) -> String? { let v = Self.values; return v.count > index && v[index] != "-" ? v[index].replacingOccurrences(of: "_", with: " ") : nil }
    func powerOn() -> Bool { Self.values.first == "on" }
    func ssid() -> String? { text(1) }
    func bssid() -> String? { text(2) }
    func rssiValue() -> Int { let n = Int(number(3)); return n == 0 ? 0 : n + Int.random(in: -2...2) }
    func noiseMeasurement() -> Int { Int(number(4)) }
    func transmitRate() -> Double { number(5) }
    func currentChannel() -> (number: Int, width: Int, band: Int)? { number(6) == 0 ? nil : (Int(number(6)), Int(number(7)), Int(number(8))) }
    func currentPHYMode() -> Int { Int(number(9)) }
}

final class PretendClient: WiFiClient {
    private weak var delegate: CWEventDelegate?
    private var timer: DispatchSourceTimer?
    private var last = ""
    func radio(named name: String?) -> (interface: String, radio: WiFiRadio)? { (name ?? "en0", PretendRadio()) }
    func report(to delegate: CWEventDelegate?) {
        self.delegate = delegate
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = PretendRadio.values.prefix(3).joined(separator: " ")
            if self.last != now, !self.last.isEmpty { (self.delegate as? CoreWLANSource)?.bssidDidChangeForWiFiInterface(withName: "en0") }
            self.last = now
        }
        timer.resume()
        self.timer = timer
    }
    func startMonitoringEvent(with type: CWEventType) throws {}
    func stopMonitoringAllEvents() throws {}
}
