// Lists the modes of the main display, switches to one with two pixels per point if there is any, and
// sets a plain desktop picture.
import AppKit
let display = CGMainDisplayID()
let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
let modes = (CGDisplayCopyAllDisplayModes(display, options) as? [CGDisplayMode]) ?? []
for mode in modes { print("mode \(mode.width)x\(mode.height) pixels \(mode.pixelWidth)x\(mode.pixelHeight)") }
let sharp = modes.filter { $0.pixelWidth == 2 * $0.width && $0.width >= 1000 && $0.height >= 760 }.min { $0.width < $1.width }
if let sharp {
    var change: CGDisplayConfigRef?
    CGBeginDisplayConfiguration(&change)
    CGConfigureDisplayWithDisplayMode(change, display, sharp, nil)
    print("switched to \(sharp.width)x\(sharp.height)@2x: \(CGCompleteDisplayConfiguration(change, .forSession).rawValue)")
} else { print("no mode with two pixels per point") }
usleep(1_500_000)
let size = NSSize(width: 64, height: 64)
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                           isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
NSColor(srgbRed: 0.80, green: 0.85, blue: 0.91, alpha: 1).setFill()
NSRect(origin: .zero, size: size).fill()
NSGraphicsContext.restoreGraphicsState()
let url = URL(fileURLWithPath: "/tmp/plain.png")
try! rep.representation(using: .png, properties: [:])!.write(to: url)
for screen in NSScreen.screens {
    do { try NSWorkspace.shared.setDesktopImageURL(url, for: screen, options: [.imageScaling: NSImageScaling.scaleAxesIndependently.rawValue]) }
    catch { print("desktop picture: \(error)") }
    print("screen \(screen.frame) scale \(screen.backingScaleFactor)")
}
