// Looks at and clicks what is on the screen, through the accessibility interface of macOS.
import AppKit
import ApplicationServices

setbuf(stdout, nil)
let args = Array(CommandLine.arguments.dropFirst())

func post(_ event: CGEvent?) { event?.post(tap: .cghidEventTap); usleep(40_000) }
func click(_ point: CGPoint) {
    for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
        let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
        event?.flags = []
        post(event)
        if type == .mouseMoved { usleep(200_000) }
    }
}
func key(_ code: CGKeyCode, _ flags: CGEventFlags) {
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
        event?.flags = down ? flags : []
        post(event)
    }
    guard !flags.isEmpty else { return }
    // Without this the key counts as held, and the next click would be a Command-click.
    let release = CGEvent(keyboardEventSource: nil, virtualKey: 55, keyDown: false)
    release?.type = .flagsChanged; release?.flags = []
    post(release)
}
func type(_ text: String) {
    for character in text {
        var units = Array(String(character).utf16)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
            event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            post(event)
        }
    }
}

func read(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    let result = AXUIElementCopyAttributeValue(element, name as CFString, &value)
    return result == .success ? value : nil
}
func children(_ element: AXUIElement) -> [AXUIElement] { (read(element, "AXChildren") as? [AXUIElement]) ?? [] }
func string(_ element: AXUIElement, _ name: String) -> String {
    guard let value = read(element, name) else { return "" }
    return "\(value)".replacingOccurrences(of: "\n", with: " / ")
}
func frame(_ element: AXUIElement) -> CGRect {
    var point = CGPoint.zero, size = CGSize.zero
    if let value = read(element, "AXPosition") { AXValueGetValue(value as! AXValue, .cgPoint, &point) }
    if let value = read(element, "AXSize") { AXValueGetValue(value as! AXValue, .cgSize, &size) }
    return CGRect(origin: point, size: size)
}
func line(_ element: AXUIElement) -> String {
    let parts = ["AXRole", "AXSubrole", "AXTitle", "AXDescription", "AXValue", "AXHelp"].map { string(element, $0) }.filter { !$0.isEmpty }
    let f = frame(element)
    return parts.joined(separator: " | ").prefix(400) + "  @\(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height))"
}
func dump(_ element: AXUIElement, _ depth: Int, _ limit: Int) {
    print(String(repeating: "  ", count: depth) + line(element))
    guard depth < limit else { return }
    for child in children(element) { dump(child, depth + 1, limit) }
}
func applications(_ name: String) -> [NSRunningApplication] {
    NSWorkspace.shared.runningApplications.filter { $0.localizedName == name || $0.bundleIdentifier == name }
}
func accessible(_ app: NSRunningApplication) -> AXUIElement {
    let element = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(element, 3)
    return element
}
func roots(_ app: AXUIElement) -> [AXUIElement] {
    var found: [AXUIElement] = []
    if let bar = read(app, "AXExtrasMenuBar") { found.append(bar as! AXUIElement) }
    if let windows = read(app, "AXWindows") as? [AXUIElement] { found += windows }
    return found
}
func find(_ element: AXUIElement, _ depth: Int = 0, where matches: (AXUIElement) -> Bool) -> AXUIElement? {
    if matches(element) { return element }
    guard depth < 14 else { return nil }
    for child in children(element) { if let found = find(child, depth + 1, where: matches) { return found } }
    return nil
}
func center(_ rect: CGRect) -> String { "\(Int(rect.midX)) \(Int(rect.midY))" }

switch args.first ?? "" {
case "trusted": print("accessibility allowed:", AXIsProcessTrusted(), "screen recording allowed:", CGPreflightScreenCaptureAccess())
case "click": click(CGPoint(x: Double(args[1])!, y: Double(args[2])!))
case "move": post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: Double(args[1])!, y: Double(args[2])!), mouseButton: .left))
case "key": key(CGKeyCode(Int(args[1])!), args.contains("cmd") ? .maskCommand : [])
case "type": type(args[1])
case "front": print(NSWorkspace.shared.frontmostApplication?.localizedName ?? "nobody")
case "apps":
    for app in NSWorkspace.shared.runningApplications { print(app.processIdentifier, app.localizedName ?? "-", app.bundleIdentifier ?? "-", app.isActive ? "active" : "", app.isHidden ? "hidden" : "") }
case "windows":
    // Number, layer, frame, owner and name of each window on the screen, or only those of one app.
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    for window in list {
        let owner = window["kCGWindowOwnerName"] as? String ?? "-"
        guard args.count < 2 || args[1] == owner else { continue }
        let bounds = window["kCGWindowBounds"] as? [String: Double] ?? [:]
        let numbers = ["X", "Y", "Width", "Height"].map { String(Int(bounds[$0] ?? 0)) }.joined(separator: ",")
        print(window["kCGWindowNumber"] ?? 0, window["kCGWindowLayer"] ?? 0, numbers, owner, "|", window["kCGWindowName"] ?? "")
    }
case "item":
    // The middle of the menu bar item.
    for app in applications(args[1]) {
        if let bar = roots(accessible(app)).first, let item = children(bar).first { print(center(frame(item))) }
    }
case "tree":
    for app in applications(args[1]) { for root in roots(accessible(app)) { dump(root, 0, args.count > 2 ? Int(args[2])! : 9) } }
case "bar":
    // The titles of the menus at the left of the menu bar, with their rows.
    for app in applications(args[1]) {
        guard let bar = read(accessible(app), "AXMenuBar") else { print("no menu bar"); continue }
        for menu in children(bar as! AXUIElement) {
            let rows = children(menu).flatMap(children)
            print("MENU", string(menu, "AXTitle"), "at", center(frame(menu)), ":", rows.map {
                let title = string($0, "AXTitle"), key = string($0, "AXMenuItemCmdChar"), enabled = string($0, "AXEnabled")
                return title.isEmpty ? "-" : title + (key.isEmpty ? "" : " [\(key)\(string($0, "AXMenuItemCmdModifiers"))]") + (enabled == "1" ? "" : " (off)")
            }.joined(separator: ", "))
        }
    }
case "center":
    // The middle of the first element whose title, value or description has the text.
    outer: for app in applications(args[1]) {
        for root in roots(accessible(app)) {
            if let hit = find(root, where: { e in
                frame(e).width > 0 && ["AXTitle", "AXValue", "AXDescription"].contains { string(e, $0).contains(args[2]) }
            }) { print(center(frame(hit))); break outer }
        }
    }
case "minimize":
    for app in applications(args[1]) {
        for window in (read(accessible(app), "AXWindows") as? [AXUIElement]) ?? [] where string(window, "AXSubrole") == "AXStandardWindow" {
            print("minimize:", AXUIElementSetAttributeValue(window, "AXMinimized" as CFString, kCFBooleanTrue).rawValue)
        }
    }
case "resize":
    // Place and size of the window: resize Beacon X Y WIDTH HEIGHT
    for app in applications(args[1]) {
        for window in (read(accessible(app), "AXWindows") as? [AXUIElement]) ?? [] where string(window, "AXSubrole") == "AXStandardWindow" {
            var point = CGPoint(x: Double(args[2])!, y: Double(args[3])!), size = CGSize(width: Double(args[4])!, height: Double(args[5])!)
            AXUIElementSetAttributeValue(window, "AXPosition" as CFString, AXValueCreate(.cgPoint, &point)!)
            AXUIElementSetAttributeValue(window, "AXSize" as CFString, AXValueCreate(.cgSize, &size)!)
        }
    }
case "close":
    for app in applications(args[1]) {
        for root in roots(accessible(app)) {
            if let button = find(root, where: { string($0, "AXSubrole") == "AXCloseButton" }) {
                print("close button:", AXUIElementPerformAction(button, "AXPress" as CFString).rawValue)
            }
        }
    }
case "press":
    // Presses the first button with one of these titles, in any app. For the questions of macOS.
    let titles = Set(args.dropFirst())
    outer: for app in NSWorkspace.shared.runningApplications where app.localizedName != "Beacon" {
        for root in (read(accessible(app), "AXWindows") as? [AXUIElement]) ?? [] {
            if let button = find(root, where: { string($0, "AXRole") == "AXButton" && titles.contains(string($0, "AXTitle")) }) {
                print("question of", app.localizedName ?? "-"); dump(root, 1, 6)
                print("pressed", string(button, "AXTitle"), AXUIElementPerformAction(button, "AXPress" as CFString).rawValue)
                break outer
            }
        }
    }
default: print("unknown command")
}
