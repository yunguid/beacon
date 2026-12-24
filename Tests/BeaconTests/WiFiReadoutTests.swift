import Foundation
import Testing
@testable import Beacon

@Suite struct WiFiReadoutTests {
    private func readout(_ state: WiFiLinkState = .joined, _ change: ((inout WiFiSample) -> Void)? = nil) -> WiFiReadout {
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        var sample = WiFiSample(at: at, interface: "en0")
        change?(&sample)
        return WiFiReadout(WiFiReading(at: at, state: state, sample: change == nil ? nil : sample))
    }

    @Test func aFullReadingShowsEveryValue() {
        let text = readout {
            $0.ssid = "Example Network"; $0.bssid = "02:00:00:00:00:01"
            $0.rssi = -61; $0.noise = -92; $0.txRateMbps = 780
            $0.channel = 149; $0.channelWidthMHz = 80; $0.band = .ghz5; $0.standard = .wifi6
        }
        #expect(text.value == "Good")
        #expect(text.details == ["-61 dBm, noise -92 dBm, SNR 31 dB, 780 Mbps link rate", "Channel 149, 80 MHz, 5 GHz, Wi-Fi 6"])
    }

    @Test func missingValuesAreLeftOut() {
        #expect(readout { $0.rssi = -61 }.details == ["-61 dBm"])
        #expect(readout { $0.rssi = -61; $0.txRateMbps = 780 }.details == ["-61 dBm, 780 Mbps link rate"])
        #expect(readout { $0.rssi = -61; $0.channel = 6; $0.standard = .wifi4 }.details == ["-61 dBm", "Channel 6, Wi-Fi 4"])
        #expect(readout { $0.band = .ghz6 }.details == ["6 GHz"])
    }

    @Test func aLinkWithoutASignalValueIsConnectedAndNotRated() {
        #expect(readout { $0.noise = -92 }.value == "Connected")
        #expect(readout { _ in }.value == "Connected")
        #expect(readout { _ in }.details.isEmpty)
        #expect(readout().value == "Connected")
    }

    @Test func theRatingIsTheSharedOne() {
        // A strong signal in noise is weak for every part of the app.
        #expect(readout { $0.rssi = -50 }.value == "Excellent")
        #expect(readout { $0.rssi = -50; $0.noise = -62 }.value == "Weak")
    }

    @Test(arguments: [(WiFiLinkState.off, "Off"), (.notJoined, "Not connected"), (.noAdapter, "No adapter")])
    func aStateWithoutALinkHasNoDetails(_ state: WiFiLinkState, _ text: String) {
        #expect(readout(state).value == text)
        #expect(readout(state).details.isEmpty)
    }

    @Test(arguments: [(6.5, "6.5"), (6, "6"), (9.96, "10"), (72.2, "72"), (144.4, "144"), (2401.9, "2402")])
    func ratesHaveNoMoreDigitsThanTheyNeed(_ rate: Double, _ text: String) {
        #expect(readout { $0.txRateMbps = rate }.details == ["\(text) Mbps link rate"])
    }
}
