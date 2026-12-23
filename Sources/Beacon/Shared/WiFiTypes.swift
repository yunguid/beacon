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
