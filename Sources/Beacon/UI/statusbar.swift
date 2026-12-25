import AppKit

/// Status item width that grows at once but shrinks only after the content has stayed narrower
/// for `shrinkAfter`, so neighbouring menu bar icons don't shift every time a digit drops.
struct StableWidth {
    static let shrinkAfter: TimeInterval = 30
    private(set) var width: Double = 0
    private var narrowerSince: TimeInterval?
    /// Widest content seen since `narrowerSince`; the width shrinks to this, not the latest value.
    private var narrowMax: Double = 0

    mutating func fit(_ content: Double, now: TimeInterval) -> Double {
        if content >= width {
            width = content; narrowerSince = nil
        } else if let since = narrowerSince {
            narrowMax = max(narrowMax, content)
            if now - since >= Self.shrinkAfter { width = narrowMax; narrowerSince = nil }
        } else {
            narrowerSince = now; narrowMax = content
        }
        return width
    }
}

/// What the item in the menu bar shows. Beside a camera notch only a few items have a place, and macOS
/// hides the others, so the narrow one comes first.
enum MenuBarStyle: String, CaseIterable {
    case icon, health, throughput

    var title: String {
        switch self {
        case .icon: return "Icon only"
        case .health: return "Latency and health"
        case .throughput: return "Latency, health and throughput"
        }
    }
}

/// The item without numbers.
enum StatusIcon: CaseIterable {
    case good, trouble, offline
    /// Nothing is known yet. This one is pale.
    case measuring

    var symbol: String {
        switch self {
        case .good, .measuring: return "dot.radiowaves.left.and.right"
        case .trouble: return "exclamationmark.triangle"
        case .offline: return "network.slash"
        }
    }

    var accessibilityState: String {
        switch self {
        case .good: return "connected"
        case .trouble: return "warning"
        case .offline: return "offline"
        case .measuring: return "measuring"
        }
    }
}

/// Where macOS has put the item. It hides one that has no room, and tells nobody.
struct MenuBarPlace: Equatable {
    /// macOS needs a moment to place a new item. Until then it looks hidden.
    static let settlesAfter: TimeInterval = 10

    var minX: CGFloat
    var width: CGFloat
    var isVisible: Bool
    /// Where the row of items begins at the latest: beside a camera notch, or else in the middle of the screen.
    var rowStart: CGFloat

    /// A menu bar that hides itself takes the item along, but leaves it at its place in the row.
    var hasNoRoom: Bool { !isVisible && minX < rowStart }

    var text: String { String(format: "x=%.0f width=%.0f %@", minX, width, isVisible ? "visible" : "hidden") }
}

/// Draws formatted measurements and owns the status item's layout and animation state.
final class StatusBarRenderer {
    private static let statusFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    private static let statusAttrs: [NSAttributedString.Key: Any] = [.font: statusFont, .foregroundColor: NSColor.black]
    private static let digitWidth: CGFloat = ("0" as NSString).size(withAttributes: statusAttrs).width
    /// Gap between fields, with a separator line in the middle; an arrow hugs its number.
    private static let statusGap: CGFloat = 9
    private static let separatorAlpha: CGFloat = 0.3
    /// Health field while it calibrates. Right-aligned like "100%", so the % stays put and the
    /// spinner, drawn over the digit positions, is all that changes when the score arrives.
    static let calibratingText = "%"
    private static let spinnerFPS: TimeInterval = 12

    private let statusItem: NSStatusItem
    private var statusWidth = StableWidth()
    private var showThroughput = false
    private var calibrating = false
    private var hasWarning = false
    private var spinnerTimer: Timer?
    private var spinnerPhase = 0
    private var lastStatus = (lat: "✕", health: "", down: "0B", up: "0B")
    /// What the status item currently shows, so an identical repaint can be skipped.
    private struct Painted {
        struct Appearance: Equatable {
            var texts: [String]
            var widest: [String]
            var calibrating: Bool
            var phase: Int
        }
        var appearance: Appearance
        var textWidths: [CGFloat]
        var slots: [CGFloat]
        var width: CGFloat
    }
    private var painted: Painted?
    /// nil while the item shows numbers.
    private var paintedIcon: StatusIcon?

    init(statusItem: NSStatusItem) {
        self.statusItem = statusItem
        // Draw into a template image — status-item titles reflow/trim text.
        statusItem.button?.imagePosition = .imageOnly
    }

    deinit {
        spinnerTimer?.invalidate()
    }

    var place: MenuBarPlace? {
        // Without room the item can be far off every screen. The first one has the menu bar.
        guard let window = statusItem.button?.window, let screen = window.screen ?? NSScreen.screens.first else { return nil }
        return MenuBarPlace(minX: window.frame.minX, width: window.frame.width, isVisible: window.occlusionState.contains(.visible),
                            rowStart: screen.auxiliaryTopRightArea?.minX ?? screen.frame.midX)
    }

    static func accessibilityDescription(icon: StatusIcon, help: String) -> String {
        guard !help.isEmpty else { return "Beacon: \(icon.accessibilityState)" }
        switch icon {
        case .good:
            return help
        case .trouble:
            return help.localizedCaseInsensitiveContains("warning") ? help : "\(help), warning"
        case .offline:
            return help.localizedCaseInsensitiveContains("offline") ? help : "\(help), offline"
        case .measuring:
            return help.localizedCaseInsensitiveContains("measuring") ? help : "\(help), measuring"
        }
    }

    static func accessibilityDescription(lat: String, health: String, down: String, up: String,
                                         showThroughput: Bool, calibrating: Bool, hasWarning: Bool) -> String {
        if lat == "…" && calibrating {
            return "Beacon: measuring"
        }
        var parts: [String] = []
        if lat == "✕" {
            parts.append("offline")
        } else if lat == "…" {
            parts.append("measuring")
        } else if !lat.isEmpty {
            parts.append("latency \(lat)")
        }
        let cleanHealth = health.replacingOccurrences(of: "⚠", with: "").trimmingCharacters(in: .whitespaces)
        if calibrating {
            parts.append("health measuring")
        } else if !cleanHealth.isEmpty && cleanHealth != Self.calibratingText {
            parts.append("health \(cleanHealth)")
        }
        if hasWarning || health.contains("⚠") {
            parts.append("warning")
        }
        if showThroughput {
            parts.append("download \(down), upload \(up)")
        }
        return parts.isEmpty ? "Beacon" : "Beacon: " + parts.joined(separator: ", ")
    }

    func render(icon: StatusIcon, help: String) {
        guard let button = statusItem.button else { return }
        if button.toolTip != help { button.toolTip = help }
        let description = Self.accessibilityDescription(icon: icon, help: help)
        if button.accessibilityLabel() != description { button.setAccessibilityLabel(description) }
        if paintedIcon == icon {
            if button.image?.accessibilityDescription != description {
                button.image?.accessibilityDescription = description
            }
            return
        }
        paintedIcon = icon
        painted = nil
        statusWidth = StableWidth()
        setSpinning(false)
        let image = NSImage(systemSymbolName: icon.symbol, accessibilityDescription: description)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14, weight: .medium))
        image?.accessibilityDescription = description
        image?.isTemplate = true
        button.appearsDisabled = icon == .measuring
        statusItem.length = ceil(max(18, image?.size.width ?? 0))
        button.image = image
    }

    func render(lat: String, health: String, down: String, up: String,
                showThroughput: Bool, calibrating: Bool, hasWarning: Bool = false) {
        if paintedIcon != nil {
            paintedIcon = nil
            statusItem.button?.appearsDisabled = false
            statusItem.button?.toolTip = nil
        }
        if self.showThroughput != showThroughput {
            // Hiding should narrow the item now, not after the usual shrink delay.
            statusWidth = StableWidth()
        }
        self.showThroughput = showThroughput
        self.calibrating = calibrating
        self.hasWarning = hasWarning
        setSpinning(calibrating)
        paintStatus(lat: lat, health: health, down: down, up: up)
    }

    /// Each field gets a slot wide enough for three digits and is right-aligned in it, so positions
    /// hold as digit counts change. Longer values (1363ms) widen their slot; `StableWidth` keeps
    /// the item from shrinking straight back.
    private func paintStatus(lat: String, health: String, down: String, up: String) {
        let item = statusItem
        guard let button = item.button else { return }
        lastStatus = (lat, health, down, up)
        let description = Self.accessibilityDescription(
            lat: lat, health: health, down: down, up: up,
            showThroughput: showThroughput, calibrating: calibrating, hasWarning: hasWarning
        )
        if button.accessibilityLabel() != description { button.setAccessibilityLabel(description) }
        var fields = [(lat, "999ms"), (health, hasWarning ? "100% ⚠" : "100%")]
        if showThroughput { fields += [(down + "↓", "999K↓"), (up + "↑", "999K↑")] }
        func width(_ s: String) -> CGFloat { (s as NSString).size(withAttributes: Self.statusAttrs).width }
        let calibrating = self.calibrating
        let appearance = Painted.Appearance(texts: fields.map(\.0), widest: fields.map(\.1),
                                            calibrating: calibrating, phase: calibrating ? spinnerPhase % 12 : 0)
        // This runs several times a second with the same values; measure text only when it changes.
        let unchanged = painted?.appearance == appearance
        let textWidths: [CGFloat]
        let slots: [CGFloat]
        if unchanged, let existing = painted {
            textWidths = existing.textWidths
            slots = existing.slots
        } else {
            textWidths = fields.map { width($0.0) }
            slots = zip(textWidths, fields).map { max($0, width($1.1)) }
        }
        let content = ceil(slots.reduce(0, +) + Self.statusGap * CGFloat(fields.count - 1))
        // Still called when nothing changed: a pending shrink completes with the passage of time.
        let w = CGFloat(statusWidth.fit(Double(content), now: BandwidthClock.now()))
        if unchanged, painted?.width == w, button.image != nil {
            if button.image?.accessibilityDescription != description {
                button.image?.accessibilityDescription = description
            }
            return
        }
        painted = Painted(appearance: appearance, textWidths: textWidths, slots: slots, width: w)
        let angle = CGFloat(appearance.phase) * 30
        let digitWidth = Self.digitWidth
        let drawnFields = zip(zip(fields.map(\.0), textWidths), slots).map { ($0.0, $0.1, $1) }
        let img = NSImage(size: NSSize(width: w, height: 18), flipped: false) { _ in
            var edge = w - content
            for (i, (s, textWidth, slot)) in drawnFields.enumerated() {
                if i > 0 {
                    NSColor.black.withAlphaComponent(Self.separatorAlpha).setFill()
                    NSRect(x: (edge - Self.statusGap / 2).rounded() - 0.5, y: 4, width: 1, height: 10).fill()
                }
                edge += slot
                let x = edge - textWidth
                (s as NSString).draw(at: NSPoint(x: x, y: 2), withAttributes: Self.statusAttrs)
                if i == 1 && calibrating {
                    Self.drawSpinner(center: NSPoint(x: x - digitWidth, y: 9), angle: angle)
                }
                edge += Self.statusGap
            }
            return true
        }
        img.accessibilityDescription = description
        img.isTemplate = true
        item.length = w
        button.image = img
    }

    /// A 270° arc; rotating `angle` animates it.
    private static func drawSpinner(center: NSPoint, angle: CGFloat) {
        let arc = NSBezierPath()
        arc.appendArc(withCenter: center, radius: 3.5, startAngle: -angle, endAngle: -angle + 270)
        arc.lineWidth = 1.4
        arc.lineCapStyle = .round
        NSColor.black.setStroke()
        arc.stroke()
    }

    private func setSpinning(_ on: Bool) {
        if on, spinnerTimer == nil {
            let interval = 1 / Self.spinnerFPS
            let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
                guard let self else { return }
                if self.statusItem.button?.window?.occlusionState.contains(.visible) == false { return }
                self.spinnerPhase += 1
                let s = self.lastStatus
                self.paintStatus(lat: s.lat, health: s.health, down: s.down, up: s.up)
            }
            t.tolerance = interval * 0.25
            RunLoop.main.add(t, forMode: .common)
            spinnerTimer = t
        } else if !on {
            spinnerTimer?.invalidate(); spinnerTimer = nil
        }
    }
}
