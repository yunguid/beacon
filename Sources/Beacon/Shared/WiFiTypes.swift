import Foundation

// Values shared by the sampler, history, fault finder, alerts and UI. They have no CoreWLAN or
// AppKit dependency, so rules and storage can be tested without a radio.

enum WiFiBand: String, Codable, Sendable, CaseIterable {
    case ghz2 = "2.4 GHz", ghz5 = "5 GHz", ghz6 = "6 GHz"
}

/// The Wi-Fi generation in use on the current link.
enum WiFiStandard: String, Codable, Sendable, CaseIterable {
    case a = "802.11a", b = "802.11b", g = "802.11g"
    case wifi4 = "Wi-Fi 4", wifi5 = "Wi-Fi 5", wifi6 = "Wi-Fi 6", wifi7 = "Wi-Fi 7"
}

/// What the radio is doing. Only `joined` has signal values.
enum WiFiLinkState: String, Codable, Sendable, CaseIterable {
    case noAdapter, off, notJoined, joined
}

/// One radio reading. A value macOS did not supply is nil, never zero.
struct WiFiSample: Codable, Equatable, Sendable {
    var at: Date
    var interface: String
    /// nil without Location access.
    var ssid: String? = nil
    /// Access point identifier; nil without Location access.
    var bssid: String? = nil
    /// Signal and noise in dBm.
    var rssi: Int? = nil
    var noise: Int? = nil
    /// Current link rate, which is not measured throughput.
    var txRateMbps: Double? = nil
    var channel: Int? = nil
    var channelWidthMHz: Int? = nil
    var band: WiFiBand? = nil
    var standard: WiFiStandard? = nil

    /// Signal-to-noise ratio in dB.
    var snr: Int? {
        guard let rssi, let noise else { return nil }
        return rssi - noise
    }
}

/// A move between access points of one named network. Joining another network is not a roam.
struct RoamEvent: Codable, Equatable, Sendable {
    var at: Date
    var ssid: String
    var fromBSSID: String
    var toBSSID: String
    var rssiBefore: Int? = nil
    var rssiAfter: Int? = nil
    var fromChannel: Int? = nil
    var toChannel: Int? = nil
}

/// The state of the radio at one moment, with the reading when it has joined a network.
struct WiFiReading: Equatable, Sendable {
    var at: Date
    var state: WiFiLinkState
    var sample: WiFiSample? = nil
}

/// One rating for the panel, charts, fault finder and alerts, so that they never disagree.
enum SignalQuality: Int, Codable, Sendable, CaseIterable, Comparable {
    case weak, fair, good, excellent

    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    var label: String {
        switch self {
        case .weak: return "Weak"
        case .fair: return "Fair"
        case .good: return "Good"
        case .excellent: return "Excellent"
        }
    }

    /// Signal strength sets the rating. Noise can only lower it: a strong signal in a noisy
    /// place still performs badly. nil when there is no signal value.
    static func rate(rssi: Int?, noise: Int?, config: SignalQualityConfig = Configuration.signal) -> Self? {
        guard let rssi else { return nil }
        let strength: Self = rssi >= config.excellentRSSI ? .excellent
            : rssi >= config.goodRSSI ? .good
            : rssi >= config.fairRSSI ? .fair : .weak
        guard let noise else { return strength }
        let snr = rssi - noise
        let clarity: Self = snr >= config.excellentSNR ? .excellent
            : snr >= config.goodSNR ? .good
            : snr >= config.fairSNR ? .fair : .weak
        return min(strength, clarity)
    }
}

/// Lowest value for each rating. Signal is in dBm and signal-to-noise ratio in dB.
struct SignalQualityConfig: Equatable, Sendable {
    var excellentRSSI = -55
    var goodRSSI = -67
    var fairRSSI = -75
    var excellentSNR = 35
    var goodSNR = 25
    var fairSNR = 15
}

extension WiFiSample {
    var quality: SignalQuality? { SignalQuality.rate(rssi: rssi, noise: noise) }
    /// Whether noise lowers the rating. Otherwise it comes from the signal alone.
    var isNoisy: Bool { quality != SignalQuality.rate(rssi: rssi, noise: nil) }
}
