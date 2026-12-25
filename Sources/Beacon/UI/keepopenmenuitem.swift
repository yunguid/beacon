import AppKit

/// A button inside the menu handles clicks without invoking NSMenu's dismiss-on-action path.
/// The native item action remains available for keyboard menu selection.
final class KeepOpenMenuItem: NSMenuItem {
    private var row: KeepOpenMenuRow?

    override init(title: String, action: Selector?, keyEquivalent: String) {
        super.init(title: title, action: action, keyEquivalent: keyEquivalent)
        let row = KeepOpenMenuRow(title: title, target: self, action: #selector(activate))
        row.button.isEnabled = isEnabled
        row.updateAppearance()
        self.row = row
        view = row
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The title, the state and the tooltip are reassigned every second; only a change reaches AppKit.
    override var title: String {
        get { super.title }
        set {
            guard newValue != super.title else { return }
            super.title = newValue
            row?.button.title = newValue
            row?.updateAppearance()
        }
    }

    override var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            row?.button.isEnabled = isEnabled
            row?.updateAppearance()
        }
    }

    override var toolTip: String? {
        get { super.toolTip }
        set {
            guard newValue != super.toolTip else { return }
            super.toolTip = newValue
            row?.button.toolTip = newValue
        }
    }

    func setMenuHighlighted(_ highlighted: Bool) {
        row?.setMenuHighlighted(highlighted)
    }

    var isMenuHighlighted: Bool { row?.isHighlighted ?? false }
    var selectionRect: NSRect { row?.selectionRect ?? .zero }

    @objc private func activate() {
        guard isEnabled, let action else { return }
        NSApp.sendAction(action, to: target, from: self)
    }
}

/// AppKit does not draw the selection background for a menu item with a custom view.
private final class KeepOpenMenuRow: NSView {
    /// The places and the shape that the items around this row have.
    private static let look: (text: CGFloat, selection: NSSize, radius: CGFloat) = {
        if #available(macOS 26, *) { return (16, NSSize(width: 5, height: 0), 7) }
        return (14, NSSize(width: 5, height: 1), 4)
    }()

    let button: NSButton
    private var hoverArea: NSTrackingArea?
    private var hovered = false
    private var menuHighlighted = false

    var selectionRect: NSRect {
        bounds.insetBy(dx: Self.look.selection.width, dy: Self.look.selection.height)
    }

    var isHighlighted: Bool {
        button.isEnabled && (hovered || menuHighlighted)
    }

    init(title: String, target: AnyObject, action: Selector) {
        button = NSButton(title: title, target: target, action: action)
        super.init(frame: NSRect(x: 0, y: 0, width: MenuReadoutView.width, height: 24))
        autoresizingMask = [.width]
        button.frame = selectionRect
        button.autoresizingMask = [.width, .height]
        button.isBordered = false
        button.setButtonType(.momentaryChange)
        button.alignment = .left
        button.font = .menuFont(ofSize: 0)
        addSubview(button)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        button.frame = selectionRect
    }

    func setMenuHighlighted(_ highlighted: Bool) {
        guard menuHighlighted != highlighted else { return }
        menuHighlighted = highlighted
        updateAppearance()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect, .enabledDuringMouseDrag],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
        hovered = window.map { bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
        updateAppearance()
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        updateAppearance()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            hovered = false
            menuHighlighted = false
        }
        updateAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    func updateAppearance() {
        let color: NSColor = !button.isEnabled ? .disabledControlTextColor
            : isHighlighted ? .selectedMenuItemTextColor : .labelColor
        let inset = Self.look.text - Self.look.selection.width
        let style = NSMutableParagraphStyle()
        style.alignment = .left
        style.firstLineHeadIndent = inset
        style.headIndent = inset
        style.tailIndent = -inset
        style.lineBreakMode = .byTruncatingTail
        button.attributedTitle = NSAttributedString(string: button.title, attributes: [
            .font: button.font ?? NSFont.menuFont(ofSize: 0),
            .foregroundColor: color,
            .paragraphStyle: style,
        ])
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if isHighlighted {
            NSColor.selectedContentBackgroundColor.setFill()
            let radius = Self.look.radius
            NSBezierPath(roundedRect: selectionRect, xRadius: radius, yRadius: radius).fill()
        }
    }
}
