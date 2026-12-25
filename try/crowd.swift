// Fills the menu bar with items, as on a Mac with many menu bar apps: crowd NUMBER. For the trial only.
import AppKit
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
var items: [NSStatusItem] = []
for n in 1...Int(CommandLine.arguments[1])! {
    let item = NSStatusBar.system.statusItem(withLength: 34)
    item.button?.title = "\(n)"
    items.append(item)
}
print("items", items.count); fflush(stdout)
app.run()
