// The state of the connection at the top of the window, in the words of the menu. A full menu bar
// can hide the item of Beacon, and then this is the only place where they can be read.

import AppKit
import SwiftUI

/// What the menu and the window say about the connection now.
struct Overview: Equatable {
    var diagnosis = MenuReadout.diagnosis(nil)
    var internet = MenuReadout.health(.health)
    var router = MenuReadout.health(.local)
    /// nil on a Mac without Wi-Fi.
    var wifi: MenuReadout? = .wifi(nil)
    var traffic = MenuReadout.row(.traffic, value: "—")
    /// The running speed test, or the last one for a while. The menu shows it too.
    var speedTest: MenuReadout?
    var speedCommand = "Run speed test"
    var canRunSpeedTest = false
    /// The menu bar is full, so macOS hides the item of Beacon.
    var iconHasNoRoom = false

    /// From the way to the internet back to this Mac, as in the menu.
    var tiles: [MenuReadout] { [internet, router, wifi, traffic].compactMap { $0 } }
}

struct OverviewPane: View {
    let overview: Overview
    let runSpeedTest: () -> Void
    let openMenu: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(overview.diagnosis.value)
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(overview.diagnosis.isProblem ? Self.warning : Color.primary)
                    if !overview.diagnosis.detail.isEmpty {
                        Text(overview.diagnosis.detail).font(.callout).foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 12)
                Button(overview.speedCommand, action: runSpeedTest).disabled(!overview.canRunSpeedTest)
                Button("Menu", action: openMenu)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 16, alignment: .topLeading)],
                      alignment: .leading, spacing: 12) {
                ForEach(overview.tiles, id: \.heading) { tile($0) }
            }
            if let test = overview.speedTest {
                Text(test.heading.isEmpty ? test.detail : "\(test.heading): \(test.detail)").font(.callout.weight(.medium))
            }
            if overview.iconHasNoRoom {
                Text("The menu bar has no room for the icon of Beacon now. The button Menu opens the same menu.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tile(_ readout: MenuReadout) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(readout.heading).font(.caption).foregroundStyle(.secondary)
            Text(readout.value)
                .font(.title3.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(readout.score.map { $0 < 95 } == true ? Self.warning : Color.primary)
            if !readout.detail.isEmpty {
                Text(Self.formatTileDetail(readout.detail)).font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// Keeps units attached to their numbers and keeps "Wi-Fi" from splitting across lines.
    static func formatTileDetail(_ text: String) -> String {
        var formatted = text.replacingOccurrences(of: "Wi-Fi", with: "Wi\u{2011}Fi")
        for unit in ["dBm", "dB", "MHz", "GHz", "Mbps"] {
            formatted = formatted.replacingOccurrences(of: " \(unit)", with: "\u{A0}\(unit)")
        }
        return formatted
    }

    private static let warning = Color(nsColor: MenuReadoutView.warningColor)
}
