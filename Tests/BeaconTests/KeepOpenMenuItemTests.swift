import AppKit
import Testing
@testable import Beacon

@Suite @MainActor struct KeepOpenMenuItemTests {
    private final class Target: NSObject {
        var clicks = 0
        @objc func clicked(_ sender: Any?) { clicks += 1 }
    }

    @Test func embeddedButtonInvokesActionAndReflectsRunningState() throws {
        _ = NSApplication.shared
        let target = Target()
        let menu = NSMenu()
        let item = KeepOpenMenuItem(title: "Run speed test", action: #selector(Target.clicked(_:)), keyEquivalent: "")
        item.target = target
        menu.addItem(item)
        let button = try #require(item.view?.subviews.first as? NSButton)
        button.performClick(nil)
        #expect(target.clicks == 1)
        #expect(item.menu === menu)
        item.title = "Cancel speed test"
        item.toolTip = "Test budget"
        #expect(button.title == "Cancel speed test")
        #expect(button.toolTip == "Test budget")
        button.performClick(nil)
        #expect(target.clicks == 2)
        item.isEnabled = false
        #expect(!button.isEnabled)
        button.performClick(nil)
        #expect(target.clicks == 2)
        #expect(menu.size.width == MenuReadoutView.width)
    }

    @Test func keyboardHighlightUpdatesAppearanceAndDisabledItemStaysUnhighlighted() throws {
        _ = NSApplication.shared
        let target = Target()
        let item = KeepOpenMenuItem(title: "Run speed test", action: #selector(Target.clicked(_:)), keyEquivalent: "")
        item.target = target
        let button = try #require(item.view?.subviews.first as? NSButton)

        func titleColor() -> NSColor? {
            button.attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        }

        #expect(!item.isMenuHighlighted)
        #expect(titleColor() == .labelColor)

        item.setMenuHighlighted(true)
        #expect(item.isMenuHighlighted)
        #expect(titleColor() == .selectedMenuItemTextColor)

        item.setMenuHighlighted(false)
        #expect(!item.isMenuHighlighted)
        #expect(titleColor() == .labelColor)

        item.isEnabled = false
        item.setMenuHighlighted(true)
        #expect(!item.isMenuHighlighted)
        #expect(titleColor() == .disabledControlTextColor)
    }

    @Test func buttonCoversTheFullHighlightPillAcrossResizes() throws {
        _ = NSApplication.shared
        let target = Target()
        let item = KeepOpenMenuItem(title: "Run speed test", action: #selector(Target.clicked(_:)), keyEquivalent: "")
        item.target = target
        let view = try #require(item.view)
        let button = try #require(view.subviews.first as? NSButton)

        #expect(button.frame == item.selectionRect)
        #expect(button.frame.minX == 5)
        #expect(button.frame.maxX == view.bounds.width - 5)
        #expect(button.frame.height >= 22)

        let style = button.attributedTitle.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        #expect((style?.firstLineHeadIndent ?? 0) >= 9)

        view.setFrameSize(NSSize(width: 420, height: 24))
        view.layoutSubtreeIfNeeded()
        #expect(button.frame == item.selectionRect)
        #expect(button.frame.maxX == 415)
    }
}
