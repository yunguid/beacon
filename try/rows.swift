// Where does AppKit put a menu row whose height changed while it was hidden? Temporary.
import AppKit

func row(_ height: CGFloat, hidden: Bool = false) -> NSMenuItem {
    let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    item.view = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: height)); item.isHidden = hidden
    return item
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)

final class Trial: NSObject {
    let name: String, a = row(24), b: NSMenuItem, c = row(24), d = row(24), menu = NSMenu()
    init(_ name: String, height: CGFloat, hidden: Bool) {
        self.name = name; b = row(height, hidden: hidden)
        super.init(); menu.autoenablesItems = false
        for item in [a, b, c, d] { menu.addItem(item) }
    }
    func show(_ when: String) {
        guard let window = a.view?.window, let height = window.contentView?.frame.height else { return print("ROWS \(name) | \(when): not open") }
        var text = "", end: CGFloat?, wrong = false
        for (label, item) in zip(["a", "b", "c", "d"], [a, b, c, d]) where !item.isHidden {
            guard let view = item.view, view.window != nil else { text += " \(label)=nowhere"; wrong = true; continue }
            let f = view.convert(view.bounds, to: nil), top = height - f.maxY, bottom = height - f.minY
            text += " \(label)=\(Int(top))-\(Int(bottom))"
            if let end, abs(end - top) > 0.6 { wrong = true }
            end = bottom
        }
        print("ROWS \(name) | \(when):\(text) window=\(Int(height)) below=\(Int(height - (end ?? 0)))\(wrong ? " WRONG" : "")")
    }
    func run(_ steps: [(String, () -> Void)]) {
        var delay = 0.5
        func later(_ work: @escaping () -> Void) {
            let timer = Timer(timeInterval: delay, repeats: false) { _ in work() }
            RunLoop.main.add(timer, forMode: .common); delay += 0.35
        }
        later { self.show("open") }
        for (name, action) in steps { later(action); later { self.show(name) } }
        later { self.menu.cancelTrackingWithoutAnimation() }
        menu.popUp(positioning: nil, at: NSPoint(x: 300, y: 700), in: nil)
    }
}
func size(_ item: NSMenuItem, _ height: CGFloat) { item.view?.setFrameSize(NSSize(width: 200, height: height)) }

DispatchQueue.main.async {
    print("ROWS", ProcessInfo.processInfo.operatingSystemVersionString)
    var t = Trial("as it was: show, then grow", height: 36, hidden: true)
    t.run([("shown 51", { t.b.isHidden = false; size(t.b, 51) })]); t.run([])
    t = Trial("grow, then show", height: 36, hidden: true)
    t.run([("shown 51", { size(t.b, 51); t.b.isHidden = false })]); t.run([])
    t = Trial("same height all the time", height: 39, hidden: true)
    t.run([("shown 39", { t.b.isHidden = false })]); t.run([])
    t = Trial("was high, hidden, lower, shown", height: 39, hidden: true)
    t.run([("shown", { t.b.isHidden = false }), ("now 54", { size(t.b, 54) }), ("hidden", { t.b.isHidden = true }), ("39 again and shown", { size(t.b, 39); t.b.isHidden = false })]); t.run([])
    t = Trial("changed while the menu was closed", height: 39, hidden: false)
    t.run([]); size(t.b, 54); t.run([]); t.b.isHidden = true; size(t.b, 39); t.run([]); t.b.isHidden = false; t.run([])
    t = Trial("visible, changes while open", height: 24, hidden: false)
    t.run([("54", { size(t.b, 54) }), ("24", { size(t.b, 24) })]); t.run([])
    t = Trial("show, then grow, then itemChanged", height: 36, hidden: true)
    t.run([("shown 51", { t.b.isHidden = false; size(t.b, 51); t.menu.itemChanged(t.b) })]); t.run([])
    exit(0)
}
app.run()
