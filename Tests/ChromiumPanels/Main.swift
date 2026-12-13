import AppKit
import SwiftUI

/// Only the pane identity is needed to compile the native panel host in isolation.
enum ChromiumWindowRoot {
    struct Pane: Equatable { let client: Int32; let tab: Int32 }
}

private struct PanelFixture: View {
    var body: some View { Text("Panel").frame(width: 264, height: 200) }
}
private final class FlippedRoot: NSView {
    override var isFlipped: Bool { true }
}
/// Stands in for the host-mode window root: it lays out the page frame itself.
private final class HostRoot: NSView, ChromiumPanelHost, ChromiumPageMessageHost {
    let pageFrame = FlippedRoot(frame: NSRect(x: 247, y: 10, width: 743, height: 680))
    let browserMessageLayout = ChromiumPageMessageLayout()
    var acceptsMessages = true
    override var isFlipped: Bool { true }
    override init(frame: NSRect) { super.init(frame: frame); addSubview(pageFrame) }
    required init?(coder: NSCoder) { nil }
    func panelContainer(for fill: ChromiumPanelFill) -> NSView { fill == .window ? self : pageFrame }
    func browserMessageContainer(for pane: ChromiumWindowRoot.Pane?) -> NSView? { acceptsMessages ? pageFrame : nil }
}

@main @MainActor
private enum Checks {
    static func main() {
        _ = NSApplication.shared
        let first = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                             styleMask: [.borderless], backing: .buffered, defer: false)
        let second = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        first.isReleasedWhenClosed = false; second.isReleasedWhenClosed = false
        second.contentView = FlippedRoot(frame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        first.contentView = root
        let page = NSView(frame: root.bounds)
        root.addSubview(page)
        let shell = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 600))
        root.addSubview(shell)
        let anchor = ChromiumPagePanel<PanelFixture>.Anchor(frame: shell.bounds)
        anchor.content = PanelFixture()
        shell.addSubview(anchor)
        anchor.updatePanel()
        guard let panel = root.subviews.last, panel !== shell else { preconditionFailure("Panel not mounted") }
        precondition(panel.superview === root && panel.frame.width == 264 && panel.frame.height == 200)
        precondition(panel.frame.maxX == root.bounds.maxX - 12 && panel.frame.maxY == 588)
        // Real AppKit hit testing: transparent anchor never catches page input.
        precondition(root.hitTest(NSPoint(x: 400, y: 100)) === page)
        let hit = root.hitTest(NSPoint(x: panel.frame.midX, y: panel.frame.midY))
        precondition(hit === panel || hit?.isDescendant(of: panel) == true)
        precondition(anchor.hitTest(.zero) == nil)
        first.setContentSize(NSSize(width: 900, height: 500))
        precondition(panel.frame.maxX == root.bounds.maxX - 12 && panel.frame.maxY == root.bounds.maxY - 12)
        shell.isHidden = true
        precondition(panel.superview == nil && root.subviews.count == 2)
        shell.isHidden = false
        anchor.updatePanel()
        precondition(root.subviews.count == 3)
        let returned = root.subviews.last!
        // Reparenting the owning shell retires the old window's sibling view.
        second.contentView!.addSubview(shell)
        anchor.updatePanel()
        precondition(returned.superview == nil && root.subviews.count == 1)
        precondition(second.contentView!.subviews.count == 2)
        let moved = second.contentView!.subviews.last!
        precondition(moved.frame.maxX == second.contentView!.bounds.maxX - 12)
        precondition(moved.frame.minY == 12, "Flipped native content must use its top edge")
        second.close()
        precondition(moved.superview == nil)
        anchor.updatePanel()
        precondition(second.contentView!.subviews.count == 1, "Closed owner must not remount")
        anchor.stop(); anchor.stop()
        first.close()
        hostRootPlacesPanels()
        messagePanelKeepsAnOversizedCardReachable()
        print("Native panel: bounded frame/input, ancestor hide, reparent and close cleanup PASS; windows never shown")
        print("Native panel in a host root: page, fitted and window panels placed by the root whatever the sidebar does PASS")
    }

    static func messagePanelKeepsAnOversizedCardReachable() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = HostRoot(frame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        window.contentView = root
        let anchor = ChromiumPageMessagePanel<PanelFixture>.Anchor(frame: .zero)
        root.addSubview(anchor)
        let id = UUID()
        anchor.setContent(PanelFixture(), id: id, pane: nil)
        precondition(root.pageFrame.subviews.last?.frame.height == 200)

        root.pageFrame.frame.size.height = 100
        root.browserMessageLayout.update()
        guard let scroll = root.pageFrame.subviews.last as? NSScrollView, let card = scroll.documentView else {
            preconditionFailure("An oversized message must scroll inside its pane")
        }
        precondition(scroll.frame.maxY == 88 && scroll.frame.height == 76 && card.frame.height == 200)
        let distanceFromBottom = card.isFlipped ? card.bounds.maxY - scroll.documentVisibleRect.maxY :
            scroll.documentVisibleRect.minY - card.bounds.minY
        precondition(abs(distanceFromBottom) <= 1, "The action side of an oversized card is visible first")

        root.acceptsMessages = false
        root.browserMessageLayout.update()
        precondition(root.pageFrame.subviews.isEmpty, "A retired or crashed pane removes its panel")
        root.acceptsMessages = true
        root.browserMessageLayout.update()
        precondition(root.pageFrame.subviews.last is NSScrollView)

        window.close()
        root.browserMessageLayout.update()
        anchor.setContent(PanelFixture(), id: id, pane: nil)
        precondition(root.pageFrame.subviews.isEmpty, "A closed owner cannot remount a message")
        print("Native message panel: bounded overflow, action row visible, pane restore and window close PASS")
    }

    /// In host mode the sidebar holding the anchors may sit outside the window; panels still go
    /// where the root says.
    static func hostRootPlacesPanels() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = HostRoot(frame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        window.contentView = root
        let sidebar = FlippedRoot(frame: NSRect(x: -252, y: 0, width: 247, height: 700))
        root.addSubview(sidebar)
        func anchor(_ fill: ChromiumPanelFill) -> ChromiumPagePanel<PanelFixture>.Anchor {
            let anchor = ChromiumPagePanel<PanelFixture>.Anchor(frame: sidebar.bounds)
            anchor.content = PanelFixture(); anchor.fill = fill
            sidebar.addSubview(anchor)
            anchor.updatePanel()
            return anchor
        }
        let page = anchor(.page), fitted = anchor(.fitted), whole = anchor(.window)
        let inPage = root.pageFrame.subviews
        precondition(inPage.count == 2, "page and fitted panels go into the page frame with the sidebar out: \(inPage)")
        precondition(inPage[0].frame == root.pageFrame.bounds, "a page panel fills the page frame: \(inPage[0].frame)")
        precondition(inPage[1].frame == NSRect(x: 743 - 12 - 264, y: 12, width: 264, height: 200),
                     "a fitted panel sits at the page frame's top right: \(inPage[1].frame)")
        let top = root.subviews.last!
        precondition(top !== sidebar && top.frame == root.bounds, "a window panel covers the whole root above the sidebar")
        sidebar.frame.origin.x = 0
        var outsideClicks = 0
        whole.windowInput = ChromiumWindowPanelInput(
            containsCardPoint: { point, _ in point.x > 50 },
            containsControlPoint: { point, _ in point.x > 200 },
            onOutsideClick: { outsideClicks += 1 })
        whole.updatePanel()
        let point = NSPoint(x: 10, y: 10)
        func mouse(_ type: NSEvent.EventType, at point: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                               timestamp: 0, windowNumber: window.windowNumber,
                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        let target = root.hitTest(point)
        precondition(target === top, "outside mouse down belongs to the panel, not the page or sidebar")
        target?.mouseDown(with: mouse(.leftMouseDown, at: point))
        precondition(outsideClicks == 0, "the shield waits to consume the matching release")
        target?.mouseUp(with: mouse(.leftMouseUp, at: point))
        precondition(outsideClicks == 1)
        let passiveCardPoint = NSPoint(x: 70, y: 10)
        let passiveTarget = root.hitTest(passiveCardPoint)
        precondition(passiveTarget === top, "passive card clicks stay in the panel above the visible sidebar")
        passiveTarget?.mouseDown(with: mouse(.leftMouseDown, at: passiveCardPoint))
        passiveTarget?.mouseUp(with: mouse(.leftMouseUp, at: passiveCardPoint))
        precondition(outsideClicks == 1, "passive card clicks leave the panel open")
        page.updatePanel(); fitted.updatePanel(); whole.updatePanel()
        precondition(root.pageFrame.subviews.count == 2 && root.subviews.last === top, "showing the sidebar moves no panel")
        root.pageFrame.frame = NSRect(x: 10, y: 10, width: 980, height: 680)
        precondition(inPage[0].frame == root.pageFrame.bounds, "a page panel follows the page frame")
        precondition(inPage[1].frame.maxX == 980 - 12 && inPage[1].frame.minY == 12, "a fitted panel keeps its corner")
        page.stop(); fitted.stop(); whole.stop()
        precondition(root.pageFrame.subviews.isEmpty && root.subviews.last === sidebar, "stopping removes every panel")
        window.close()
    }
}
