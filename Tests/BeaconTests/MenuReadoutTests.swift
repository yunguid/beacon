import AppKit
import Testing
@testable import Beacon

@Suite @MainActor struct MenuReadoutTests {
    @Test func statusImageDoesNotRetainItsRenderer() {
        _ = NSApplication.shared
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        defer { NSStatusBar.system.removeStatusItem(item) }
        var renderer: StatusBarRenderer? = StatusBarRenderer(statusItem: item)
        weak var released: StatusBarRenderer?
        released = renderer
        renderer?.render(lat: "20ms", health: "100%", down: "0B", up: "0B",
                         showThroughput: false, calibrating: false)
        renderer = nil
        #expect(released == nil)
    }

    /// Beside a camera notch every point counts. A symbol that macOS does not know would leave nothing at all.
    @Test(arguments: StatusIcon.allCases) func iconIsNarrowAndLeavesWithTheNumbers(_ icon: StatusIcon) throws {
        _ = NSApplication.shared
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        defer { NSStatusBar.system.removeStatusItem(item) }
        let renderer = StatusBarRenderer(statusItem: item), button = try #require(item.button)
        renderer.render(icon: icon, help: "Beacon: latency 20ms")
        #expect(button.image != nil)
        #expect(item.length <= 24)
        #expect(button.toolTip == "Beacon: latency 20ms")
        #expect(button.appearsDisabled == (icon == .measuring))
        renderer.render(lat: "20ms", health: "100%", down: "0B", up: "0B", showThroughput: false, calibrating: false)
        #expect(item.length > 40)
        #expect(!button.appearsDisabled)
        #expect(button.toolTip == nil)
    }

    /// On a screen with a camera notch that ends at 1000 points.
    @Test func onlyAHiddenItemLeftOfTheRowHasNoRoom() {
        func place(_ x: CGFloat, visible: Bool) -> MenuBarPlace { MenuBarPlace(minX: x, width: 24, isVisible: visible, rowStart: 1000) }
        #expect(place(900, visible: false).hasNoRoom)
        #expect(place(-5000, visible: false).hasNoRoom)
        #expect(!place(1100, visible: true).hasNoRoom)
        #expect(!place(1100, visible: false).hasNoRoom, "The menu bar hides itself, for example behind an app in full screen.")
        #expect(place(900, visible: false).text == "x=900 width=24 hidden")
        #expect(place(1100, visible: true).text == "x=1100 width=24 visible")
    }

    @Test func updatesVisibleTextAndAccessibilityWhileKeepingDiagnosticTooltip() throws {
        let item = MenuReadoutItem(readout: .health(.health))
        let view = try #require(item.view)
        item.toolTip = "Detailed explanation"
        item.content = .health(.health, score: 49, parts: ["loss 0%", "jitter 67ms", "latency 727ms"])
        view.layoutSubtreeIfNeeded()
        let labels = view.subviews.compactMap { $0 as? NSTextField }.map(\.stringValue)
        #expect(labels.contains("49%"))
        #expect(labels.contains("Internet health"))
        #expect(labels.contains { $0.contains("RTT 727ms") })
        #expect(view.accessibilityLabel() == "Connection health: 49% (loss 0%, jitter 67ms, latency 727ms)")
        #expect(view.toolTip == "Detailed explanation")
        #expect(!item.isEnabled)
        #expect(item.title.isEmpty)
    }

    @Test func nativeMenuWidthFollowsTheReadoutInsteadOfItsUnwrappedDescription() {
        _ = NSApplication.shared
        let menu = NSMenu()
        let item = MenuReadoutItem(readout: .health(.health, score: 50, parts: ["ICMP", "loss 0%", "jitter 19ms", "latency 700ms"]))
        menu.addItem(item)
        menu.addItem(NSMenuItem(title: "Quit Beacon", action: nil, keyEquivalent: "q"))
        #expect(menu.size.width == MenuReadoutView.width)
        item.content = .health(.health, score: 49, parts: ["HTTPS", "loss 10%", "jitter 190ms", "latency 1700ms"])
        #expect(menu.size.width == MenuReadoutView.width)
    }

    @Test func compactLabelsFitWithinTheReadout() throws {
        let rows: [MenuReadout] = [.row(.traffic, value: "680K↓ / 66K↑"), .row(.peak, value: "8.6M↓ / 2.0M↑"),
                                  .row(.topApps, value: "ChatGPT, git-remote-http", qualifier: " (~82%)")]
        for row in rows {
            let item = MenuReadoutItem(readout: row)
            let view = try #require(item.view)
            view.layoutSubtreeIfNeeded()
            let labels = view.subviews.compactMap { $0 as? NSTextField }.filter { !$0.stringValue.isEmpty }
            for label in labels {
                #expect(label.frame.minX >= 0 && label.frame.maxX <= view.bounds.width)
                let width = (label.stringValue as NSString).size(withAttributes: [.font: label.font!]).width
                #expect(width <= label.frame.width)
            }
        }
    }

    @Test func aValueStandsOnTheSameLineAsItsHeading() throws {
        let rows: [MenuReadout] = [.health(.health, score: 100, parts: ["loss 0%"]), .health(.local),
                                  .wifi(WiFiReading(at: Date(), state: .off)), .row(.traffic, value: "3K↓ / 409B↑"),
                                  .row(.topApps, value: "Example")]
        for row in rows {
            let item = MenuReadoutItem(readout: row)
            let view = try #require(item.view)
            view.layoutSubtreeIfNeeded()
            let baselines = view.subviews.prefix(2).map { $0.frame.minY + $0.firstBaselineOffsetFromTop }
            #expect(baselines.count == 2 && abs(baselines[0] - baselines[1]) <= 1, "\(row.heading): \(baselines)")
        }
    }

    @Test func layoutAndFontsDependOnKindEvenWhenLabelsAreRenamed() throws {
        for kind in [MenuReadoutKind.topApps, .connectionApps, .connections, .traffic] {
            var row = MenuReadout.row(kind, value: "A long app or connection description")
            row.heading = "Renamed: 99%"
            row.title = "Unrelated accessibility wording"
            let item = MenuReadoutItem(readout: row)
            let view = try #require(item.view)
            view.layoutSubtreeIfNeeded()
            let labels = view.subviews.compactMap { $0 as? NSTextField }
            let value = labels[1]
            let stacked = kind == .connections || kind == .connectionApps
            #expect(value.maximumNumberOfLines == (stacked ? 2 : 1))
            #expect(value.alignment == (stacked ? .left : .right))
            let expectedFont = kind == .topApps || kind == .connectionApps
                ? NSFont.systemFont(ofSize: 12) : NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            #expect(value.font == expectedFont)
            #expect(view.accessibilityLabel() == "Unrelated accessibility wording")
        }
    }

    @Test func onlyADiagnosisThatNamesAPlaceUsesTheWarningColor() throws {
        let item = MenuReadoutItem(readout: .diagnosis(nil))
        let value = try #require(item.view?.subviews.compactMap { $0 as? NSTextField }.dropFirst().first)
        for place in [FaultLocation.none, .unknown, .offline, .loginPage, .dns, .wifi, .router, .internet] {
            item.content = .diagnosis(Diagnosis(location: place, summary: "The router answers slowly.", evidence: ["Signal -55 dBm"]))
            #expect((value.textColor == .labelColor) == (place == .none || place == .unknown), "\(place)")
        }
    }

    /// The summary may take two lines. The evidence comes below it, and only when it explains a problem.
    @Test func aDiagnosisShowsItsWholeTextAndItsEvidence() throws {
        let summary = "The internet connection behind the router loses packets. The provider can help."
        let item = MenuReadoutItem(readout: .diagnosis(Diagnosis(location: .internet, summary: summary, evidence: ["Loss 12%", "Router fine"])))
        let view = try #require(item.view)
        view.layoutSubtreeIfNeeded()
        let labels = view.subviews.compactMap { $0 as? NSTextField }.filter { !$0.stringValue.isEmpty }
        // A line can end only after the dot.
        #expect(labels.map(\.stringValue) == [summary, "Loss\u{A0}12%\u{A0}· Router\u{A0}fine"])
        for label in labels {
            let needed = try #require(label.cell).cellSize(forBounds: NSRect(x: 0, y: 0, width: label.frame.width, height: 200)).height
            #expect(label.frame.height >= needed && label.frame.maxY <= view.bounds.height)
        }
        #expect(labels[1].frame.minY >= labels[0].frame.maxY)
        item.content = .diagnosis(Diagnosis(location: .none, summary: "All fine.", evidence: ["Signal -55 dBm"]))
        #expect(!view.subviews.contains { ($0 as? NSTextField)?.stringValue.contains("Signal") == true })
    }

    @Test func theWiFiRowHasRoomForEveryState() throws {
        let sample = WiFiSample(at: Date(), interface: "en0", ssid: "Example Network", bssid: "02:00:00:00:00:01", rssi: -61, noise: -92, txRateMbps: 780)
        let readings = [WiFiReading(at: Date(), state: .notJoined), WiFiReading(at: Date(), state: .off),
                        WiFiReading(at: Date(), state: .joined, sample: sample)]
        for reading in readings {
            let row = MenuReadout.wifi(reading)
            #expect(row.value == WiFiReadout(reading).value)
            let item = MenuReadoutItem(readout: row)
            let view = try #require(item.view)
            view.layoutSubtreeIfNeeded()
            let value = try #require(view.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == row.value })
            #expect((row.value as NSString).size(withAttributes: [.font: value.font!]).width <= value.frame.width, "\(row.value)")
        }
    }

    @Test func healthColorUsesNumericScoreInsteadOfFormattedText() throws {
        var row = MenuReadout.health(.health, score: 49, parts: ["detail"])
        row.value = "Excellent"
        row.title = "100%"
        let item = MenuReadoutItem(readout: row)
        let view = try #require(item.view)
        let value = try #require(view.subviews.compactMap { $0 as? NSTextField }.dropFirst().first)
        #expect(value.stringValue == "Excellent")
        #expect(value.textColor != .labelColor)
        // Same text, changed semantics: the update must not be skipped.
        row.score = 100
        item.content = row
        #expect(value.stringValue == "Excellent")
        #expect(value.textColor == .labelColor)
    }

    @Test func statusBarSetsAccessibilityDescriptionsInAllModes() throws {
        _ = NSApplication.shared
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        defer { NSStatusBar.system.removeStatusItem(item) }
        let renderer = StatusBarRenderer(statusItem: item), button = try #require(item.button)

        renderer.render(icon: .measuring, help: "Beacon is measuring…")
        #expect(button.accessibilityLabel() == "Beacon is measuring…")
        #expect(button.image?.accessibilityDescription == "Beacon is measuring…")

        renderer.render(icon: .good, help: "Beacon: latency 18ms, health 100%")
        #expect(button.accessibilityLabel() == "Beacon: latency 18ms, health 100%")
        #expect(button.image?.accessibilityDescription == "Beacon: latency 18ms, health 100%")

        renderer.render(icon: .good, help: "Beacon: latency 42ms, health 96%")
        #expect(button.accessibilityLabel() == "Beacon: latency 42ms, health 96%")
        #expect(button.image?.accessibilityDescription == "Beacon: latency 42ms, health 96%")

        renderer.render(icon: .trouble, help: "Beacon: latency 140ms, health 65%")
        #expect(button.accessibilityLabel() == "Beacon: latency 140ms, health 65%, warning")
        #expect(button.image?.accessibilityDescription == "Beacon: latency 140ms, health 65%, warning")

        renderer.render(icon: .offline, help: "Beacon: latency ✕")
        #expect(button.accessibilityLabel() == "Beacon: latency ✕, offline")
        #expect(button.image?.accessibilityDescription == "Beacon: latency ✕, offline")

        renderer.render(lat: "20ms", health: "100%", down: "0B", up: "0B",
                        showThroughput: false, calibrating: false)
        #expect(button.accessibilityLabel() == "Beacon: latency 20ms, health 100%")
        #expect(button.image?.accessibilityDescription == "Beacon: latency 20ms, health 100%")

        renderer.render(lat: "145ms", health: "62% ⚠", down: "0B", up: "0B",
                        showThroughput: false, calibrating: false, hasWarning: true)
        #expect(button.accessibilityLabel() == "Beacon: latency 145ms, health 62%, warning")
        #expect(button.image?.accessibilityDescription == "Beacon: latency 145ms, health 62%, warning")

        renderer.render(lat: "…", health: StatusBarRenderer.calibratingText, down: "0B", up: "0B",
                        showThroughput: false, calibrating: true)
        #expect(button.accessibilityLabel() == "Beacon: measuring")
        #expect(button.image?.accessibilityDescription == "Beacon: measuring")

        renderer.render(lat: "✕", health: "", down: "0B", up: "0B",
                        showThroughput: false, calibrating: false)
        #expect(button.accessibilityLabel() == "Beacon: offline")
        #expect(button.image?.accessibilityDescription == "Beacon: offline")

        renderer.render(lat: "18ms", health: "98%", down: "1.2M", up: "340K",
                        showThroughput: true, calibrating: false)
        #expect(button.accessibilityLabel() == "Beacon: latency 18ms, health 98%, download 1.2M, upload 340K")
        #expect(button.image?.accessibilityDescription == "Beacon: latency 18ms, health 98%, download 1.2M, upload 340K")
    }

    @Test func healthReadoutPreservesInternalCommasWhileJoiningPartsWithMiddleDot() {
        let readout = MenuReadout.health(.health, score: 85, parts: [
            "ICMP", "loss 0%", "jitter 5ms", "latency 24ms", "websites failed, rechecking"
        ])
        #expect(readout.detail == "ICMP · loss 0% · jitter 5ms · RTT 24ms · websites failed, rechecking")
        #expect(readout.title == "Connection health: 85% (ICMP, loss 0%, jitter 5ms, latency 24ms, websites failed, rechecking)")

        let dns = MenuReadout.health(.health, score: 90, parts: ["ICMP", "DNS lookups failed, rechecking"])
        #expect(dns.detail == "ICMP · DNS lookups failed, rechecking")
    }

    @Test func overviewTileDetailUsesNonBreakingUnitsAndWiFiHyphen() {
        let sample = WiFiSample(at: Date(), interface: "en0", ssid: "Example Network",
                                bssid: "02:00:00:00:00:01", rssi: -52, noise: -92, txRateMbps: 780,
                                channel: 149, channelWidthMHz: 80, band: .ghz5, standard: .wifi6)
        let raw = MenuReadout.wifi(WiFiReading(at: Date(), state: .joined, sample: sample)).detail
        #expect(raw.contains("-52 dBm"))
        #expect(raw.contains("Wi-Fi 6"))

        let formatted = OverviewPane.formatTileDetail(raw)
        #expect(formatted == "-52\u{A0}dBm, noise -92\u{A0}dBm, SNR 40\u{A0}dB, 780\u{A0}Mbps link rate\nChannel 149, 80\u{A0}MHz, 5\u{A0}GHz, Wi\u{2011}Fi 6")
        #expect(!formatted.contains(" dBm"))
        #expect(!formatted.contains(" dB"))
        #expect(!formatted.contains(" MHz"))
        #expect(!formatted.contains(" GHz"))
        #expect(!formatted.contains(" Mbps"))
        #expect(!formatted.contains("Wi-Fi"))
    }
}
