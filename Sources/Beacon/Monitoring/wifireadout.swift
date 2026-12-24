import Foundation

/// Menu text for one reading of the radio. A value that macOS did not supply is left out.
struct WiFiReadout: Equatable {
    /// The signal rating, or the state when there is nothing to rate.
    var value: String
    /// Signal, then channel. A line without any value is left out.
    var details: [String] = []

    init(_ reading: WiFiReading) {
        switch reading.state {
        case .noAdapter: value = "No adapter"
        case .off: value = "Off"
        case .notJoined: value = "Not connected"
        case .joined:
            // Without a signal value there is no rating, but the link itself is known.
            value = reading.sample?.quality?.label ?? "Connected"
            guard let sample = reading.sample else { return }
            details = [Self.signal(sample), Self.channel(sample)].filter { !$0.isEmpty }
        }
    }

    /// "link rate" stays with the number: it is the speed of the radio link and not a measured speed.
    private static func signal(_ sample: WiFiSample) -> String {
        [sample.rssi.map { "\($0) dBm" }, sample.noise.map { "noise \($0) dBm" }, sample.snr.map { "SNR \($0) dB" },
         sample.txRateMbps.map { "\(rate($0)) Mbps link rate" }].compactMap { $0 }.joined(separator: ", ")
    }

    private static func channel(_ sample: WiFiSample) -> String {
        [sample.channel.map { "Channel \($0)" }, sample.channelWidthMHz.map { "\($0) MHz" }, sample.band?.rawValue,
         sample.standard?.rawValue].compactMap { $0 }.joined(separator: ", ")
    }

    /// Decimals matter only for the slowest rates, such as 6.5.
    private static func rate(_ mbps: Double) -> String {
        String(format: "%g", mbps < 10 ? (mbps * 10).rounded() / 10 : mbps.rounded())
    }
}
