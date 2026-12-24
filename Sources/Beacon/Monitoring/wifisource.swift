import CoreWLAN
import Foundation

struct WiFiSamplerConfig: Sendable {
    /// Longest time between the last reading on one access point and the first on the next for the
    /// move to count as a roam. Three readings at the usual 5 seconds.
    var roamWindow: TimeInterval = 15
    /// How long a network name, a Wi-Fi standard and an interface may be reused without asking.
    var refreshInterval: TimeInterval = 60
    /// Minimum spacing between new connections to the Wi-Fi service of macOS.
    var reconnectDelay: TimeInterval = 30
    /// A reading that takes longer than this is written to the diagnostic log.
    var slowReading: TimeInterval = 10
}

extension Configuration {
    /// Radio readings, roams and the connection to the Wi-Fi service of macOS.
    static let wifiSampler = WiFiSamplerConfig()
}

/// Reads the radio and reports changes. Calls return at once. Callbacks can arrive on any thread.
protocol WiFiSource: AnyObject {
    /// Calls `done` once. nil means that the radio could not be asked, which says nothing about it.
    func read(_ done: @escaping (WiFiReading?) -> Void)
    /// Calls `changed` when the power, the link, the network or the access point changes.
    func start(changed: @escaping () -> Void)
    func stop()
}

// MARK: - CoreWLAN values

/// CoreWLAN's values in Beacon's terms. The enums are mapped by raw value, because macOS can return
/// a case that is newer than the SDK Beacon was built with.
enum WiFiMapping {
    static func band(_ raw: Int) -> WiFiBand? {
        switch raw {
        case CWChannelBand.band2GHz.rawValue: return .ghz2
        case CWChannelBand.band5GHz.rawValue: return .ghz5
        case CWChannelBand.band6GHz.rawValue: return .ghz6
        default: return nil
        }
    }

    /// The macOS 26.5 SDK has no case for 320 MHz, and Apple lists no Mac that uses it. The next raw
    /// value could mean anything, so it gives nil and not a guess.
    static func widthMHz(_ raw: Int) -> Int? {
        switch raw {
        case CWChannelWidth.width20MHz.rawValue: return 20
        case CWChannelWidth.width40MHz.rawValue: return 40
        case CWChannelWidth.width80MHz.rawValue: return 80
        case CWChannelWidth.width160MHz.rawValue: return 160
        default: return nil
        }
    }

    static func standard(_ raw: Int) -> WiFiStandard? {
        switch raw {
        case CWPHYMode.mode11a.rawValue: return .a
        case CWPHYMode.mode11b.rawValue: return .b
        case CWPHYMode.mode11g.rawValue: return .g
        case CWPHYMode.mode11n.rawValue: return .wifi4
        case CWPHYMode.mode11ac.rawValue: return .wifi5
        case CWPHYMode.mode11ax.rawValue: return .wifi6
        case 7: return .wifi7 // `mode11be`, which the macOS 15 SDK does not name.
        default: return nil
        }
    }

    /// Without Location access macOS hides names, or returns a placeholder instead of the name.
    static func name(_ text: String?) -> String? {
        text.flatMap { isRedactedSSID($0) ? nil : $0 }
    }

    /// CoreWLAN returns 0 when it has no value.
    static func measured(_ value: Int) -> Int? { value == 0 ? nil : value }
    static func measured(_ value: Double) -> Double? { value.isFinite && value > 0 ? value : nil }
}

/// The parts of `CWInterface` that Beacon uses. Each call is one request to the Wi-Fi service.
protocol WiFiRadio: AnyObject {
    func powerOn() -> Bool
    func ssid() -> String?
    func bssid() -> String?
    func rssiValue() -> Int
    func noiseMeasurement() -> Int
    func transmitRate() -> Double
    /// Raw CoreWLAN values.
    func currentChannel() -> (number: Int, width: Int, band: Int)?
    func currentPHYMode() -> Int
}

extension CWInterface: WiFiRadio {
    func currentChannel() -> (number: Int, width: Int, band: Int)? {
        wlanChannel().map { ($0.channelNumber, $0.channelWidth.rawValue, $0.channelBand.rawValue) }
    }
    func currentPHYMode() -> Int { activePHYMode().rawValue }
}

/// The parts of `CWWiFiClient` that Beacon uses, so that tests can break the connection.
protocol WiFiClient: AnyObject {
    /// The default interface when `name` is nil.
    func radio(named name: String?) -> (interface: String, radio: WiFiRadio)?
    func report(to delegate: CWEventDelegate?)
    func startMonitoringEvent(with type: CWEventType) throws
    func stopMonitoringAllEvents() throws
}

extension CWWiFiClient: WiFiClient {
    func radio(named name: String?) -> (interface: String, radio: WiFiRadio)? {
        guard let found = interface(withName: name), let bsdName = found.interfaceName ?? name else { return nil }
        return (bsdName, found)
    }
    func report(to delegate: CWEventDelegate?) { self.delegate = delegate }
}

// MARK: - Reading

/// Reads one interface with as few requests as possible. A steady link needs five.
struct RadioReader {
    let interface: String
    private var state: WiFiLinkState?
    /// The name and the standard belong to the access point, so they are asked when it changes.
    private var accessPoint: (bssid: String, ssid: String, standard: WiFiStandard)?

    init(interface: String) { self.interface = interface }

    mutating func read(_ radio: WiFiRadio) -> WiFiReading {
        // A radio with a link is on, so its power is asked only when no link is found.
        var sample = state == .joined ? link(radio) : nil
        if sample == nil {
            // `powerOn` also returns false when the request fails. A radio that was not off is
            // therefore asked twice, so that one failure does not show Wi-Fi as switched off.
            guard radio.powerOn() || (state != .off && radio.powerOn()) else {
                state = .off
                return WiFiReading(at: Date(), state: .off)
            }
            sample = link(radio)
        }
        guard let sample else {
            state = .notJoined
            return WiFiReading(at: Date(), state: .notJoined)
        }
        state = .joined
        return WiFiReading(at: sample.at, state: .joined, sample: sample)
    }

    /// nil when nothing shows that the interface has joined a network.
    private mutating func link(_ radio: WiFiRadio) -> WiFiSample? {
        // First, because a signal read before a roam must not be credited to the new access point.
        var bssid = WiFiMapping.name(radio.bssid())
        let known = accessPoint.flatMap { $0.bssid == bssid ? $0 : nil }
        accessPoint = nil
        var ssid = known?.ssid ?? WiFiMapping.name(radio.ssid())
        // The Mac can change networks between two requests. An access point paired with the name of
        // the next network would look like a roam later, so such a reading has no names.
        if known == nil, bssid != nil, WiFiMapping.name(radio.bssid()) != bssid { bssid = nil; ssid = nil }
        let rssi = WiFiMapping.measured(radio.rssiValue())
        let rate = WiFiMapping.measured(radio.transmitRate())
        // Names can be hidden and a value can be missing, so any one of the four is enough. A
        // channel is not: the CoreWLAN header does not promise nil without a network.
        guard bssid != nil || ssid != nil || rssi != nil || rate != nil else { return nil }
        let standard = known?.standard ?? WiFiMapping.standard(radio.currentPHYMode())
        if let bssid, let ssid, let standard { accessPoint = (bssid, ssid, standard) }
        let noise = WiFiMapping.measured(radio.noiseMeasurement())
        let channel = radio.currentChannel()
        return WiFiSample(at: Date(), interface: interface, ssid: ssid, bssid: bssid, rssi: rssi, noise: noise,
                          txRateMbps: rate, channel: channel.flatMap { WiFiMapping.measured($0.number) },
                          channelWidthMHz: channel.flatMap { WiFiMapping.widthMHz($0.width) },
                          band: channel.flatMap { WiFiMapping.band($0.band) }, standard: standard)
    }
}

/// The one way to read the radio. It never starts a scan.
///
/// Every CoreWLAN call runs on one private serial queue and never on the main thread:
/// - A getter is a synchronous request to a system service, and the caller waits for the answer.
///   On the main thread a slow answer would freeze the menu, and the watchdog could restart the app.
/// - CoreWLAN does not need the main thread. It calls its delegate on a background queue, and its
///   header tells the delegate to call these getters.
/// - Apple does not say that several threads may use an interface at the same time, so there is
///   one queue for all callers.
final class CoreWLANSource: NSObject, WiFiSource, CWEventDelegate, @unchecked Sendable {
    static let shared = CoreWLANSource()

    /// Without link quality events. They follow every change of signal or rate and would wake the app
    /// between readings.
    static let events: [CWEventType] = [.powerDidChange, .ssidDidChange, .bssidDidChange, .linkDidChange]

    private let config: WiFiSamplerConfig
    private let now: () -> TimeInterval
    private let makeClient: (_ replacement: Bool) -> WiFiClient
    private let queue = DispatchQueue(label: "beacon.wifi", qos: .utility, autoreleaseFrequency: .workItem)
    // Owned by `queue`.
    private var client: WiFiClient?
    private var connectedAt: TimeInterval?
    /// By requested name. nil is the default interface.
    private var radios: [String?: (radio: WiFiRadio, reader: RadioReader)] = [:]
    private var refreshedAt: TimeInterval = -.infinity
    private var changed: (() -> Void)?
    private var missingEvents: [CWEventType] = []
    private var reportedMissingEvents = false

    /// CoreWLAN asks for one long-lived client per process, so the shared one is used until macOS
    /// closes it for good.
    init(config: WiFiSamplerConfig = Configuration.wifiSampler, now: @escaping () -> TimeInterval = BandwidthClock.now,
         makeClient: @escaping (_ replacement: Bool) -> WiFiClient = { $0 ? CWWiFiClient() : CWWiFiClient.shared() }) {
        self.config = config; self.now = now; self.makeClient = makeClient
        super.init()
    }

    /// The default Wi-Fi interface.
    func read(_ done: @escaping (WiFiReading?) -> Void) {
        queue.async { [self] in done(take(nil)) }
    }

    /// Waits for the answer, so call it on a background queue.
    func read(interface: String) -> WiFiReading? {
        assert(!Thread.isMainThread, "CoreWLAN can stall")
        return queue.sync { take(interface) }
    }

    func start(changed: @escaping () -> Void) {
        queue.async { [self] in
            self.changed = changed
            missingEvents = Self.events
            if let client = connection() { requestEvents(from: client) }
        }
    }

    func stop() {
        queue.async { [self] in
            changed = nil
            missingEvents = []
            try? client?.stopMonitoringAllEvents()
        }
    }

    // MARK: On `queue`

    private func take(_ name: String?) -> WiFiReading? {
        // Without a connection every getter would answer as if Wi-Fi were off.
        guard let client = connection() else { return nil }
        let time = now()
        if time - refreshedAt >= config.refreshInterval {
            refreshedAt = time
            radios = [:]
            requestEvents(from: client)
        }
        if radios[name] == nil, let found = client.radio(named: name) {
            radios[name] = (found.radio, RadioReader(interface: found.interface))
        }
        guard let radio = radios[name]?.radio, let reading = radios[name]?.reader.read(radio) else {
            return WiFiReading(at: Date(), state: .noAdapter)
        }
        return reading
    }

    /// nil while a lost connection has to wait for the next attempt.
    private func connection() -> WiFiClient? {
        if let client { return client }
        let time = now()
        if let connectedAt, time - connectedAt < config.reconnectDelay { return nil }
        let new = makeClient(connectedAt != nil)
        new.report(to: self)
        client = new
        connectedAt = time
        refreshedAt = -.infinity
        missingEvents = changed == nil ? [] : Self.events
        return new
    }

    /// Readings on a schedule still work without events, so a failure only delays the news of a
    /// roam. The next refresh tries again.
    private func requestEvents(from client: WiFiClient) {
        guard !missingEvents.isEmpty else { return }
        var failure: Error?
        missingEvents.removeAll { type in
            do { try client.startMonitoringEvent(with: type); return true }
            catch { failure = error; return false }
        }
        if let failure, !reportedMissingEvents {
            DiagLog.shared.warn("wifi", "no Wi-Fi events from macOS, reading on a schedule only: \(failure.localizedDescription)")
        }
        reportedMissingEvents = failure != nil
    }

    // MARK: CWEventDelegate, on a queue that belongs to CoreWLAN

    func powerStateDidChangeForWiFiInterface(withName interfaceName: String) { startOver() }
    func ssidDidChangeForWiFiInterface(withName interfaceName: String) { startOver() }
    func bssidDidChangeForWiFiInterface(withName interfaceName: String) { startOver() }
    func linkDidChangeForWiFiInterface(withName interfaceName: String) { startOver() }

    /// CoreWLAN connects and registers the events again by itself. A change in between is lost.
    func clientConnectionInterrupted() {
        DiagLog.shared.warn("wifi", "the connection to the Wi-Fi service of macOS was interrupted", throttleKey: "wifi-interrupted")
        startOver()
    }

    /// This client will never answer again. The next reading makes a new one.
    func clientConnectionInvalidated() {
        DiagLog.shared.warn("wifi", "macOS closed the connection to its Wi-Fi service", throttleKey: "wifi-invalidated")
        queue.async { [self] in
            client?.report(to: nil)
            client = nil
        }
        startOver()
    }

    /// Nothing known from before the change may be reused.
    private func startOver() {
        queue.async { [self] in
            refreshedAt = -.infinity
            changed?()
        }
    }
}
