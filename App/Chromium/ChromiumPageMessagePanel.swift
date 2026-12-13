// Licensed under GPL-3.0. See LICENSE.

import AppKit
import NookDesign
import SwiftUI

@MainActor
protocol ChromiumPageMessageHost: NSView {
    var browserMessageLayout: ChromiumPageMessageLayout { get }
    func browserMessageContainer(for pane: ChromiumWindowRoot.Pane?) -> NSView?
}

extension Notification.Name {
    static let chromiumPageFullscreenChanged = Self("ChromiumPageFullscreenChanged")
}

/// Only the currently mounted message anchors in this native root need layout updates.
@MainActor
final class ChromiumPageMessageLayout {
    private var anchors: [UUID: () -> Void] = [:]

    func register(_ id: UUID, update: @escaping () -> Void) { anchors[id] = update }
    func remove(_ id: UUID) { anchors[id] = nil }
    func update() { for update in anchors.values { update() } }
}

/// Mounts just the card above the renderer. The native page keeps the rest of the pane's input.
struct ChromiumPageMessagePanel<Content: View>: NSViewRepresentable {
    let id: UUID
    let pane: ChromiumWindowRoot.Pane?
    let content: Content

    final class Anchor: NSView {
        private let layoutID = UUID()
        private var contentID: UUID?
        private var pane: ChromiumWindowRoot.Pane?
        private var controller: NSHostingController<Content>?
        private weak var panelHost: (any ChromiumPageMessageHost)?
        private var closeObserver: NSObjectProtocol?
        private var scrollView: NSScrollView?
        private var measurement: (width: CGFloat, size: CGSize)?
        private var updating = false
        private var closed = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            closed = false
            guard let window else { return }
            closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                object: window, queue: nil) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.closed = true
                        self?.stop()
                    }
                }
            findPanelHost()
            placeCard()
        }

        private func findPanelHost() {
            guard panelHost == nil, !closed, window != nil else { return }
            var ancestor = superview
            while let view = ancestor, !(view is any ChromiumPageMessageHost) { ancestor = view.superview }
            panelHost = ancestor as? any ChromiumPageMessageHost
            panelHost?.browserMessageLayout.register(layoutID) { [weak self] in self?.placeCard() }
        }

        private func placeCard() {
            guard !updating, let controller else { return }
            updating = true
            defer { updating = false }

            guard let window, !closed,
                  let container = panelHost?.browserMessageContainer(for: pane),
                  container.window === window, !container.isHiddenOrHasHiddenAncestor else {
                unmount()
                return
            }
            let area = container.bounds.insetBy(dx: NookDesign.Spacing.lg, dy: NookDesign.Spacing.lg)
            guard area.width > 0, area.height > 0 else { unmount(); return }

            let limit = min(area.width, NookDesign.Size.browserMessageMaxWidth)
            let size: CGSize
            if let measurement, measurement.width == limit {
                size = measurement.size
            } else {
                let ideal = controller.sizeThatFits(in: CGSize(width: limit, height: .greatestFiniteMagnitude))
                size = CGSize(width: min(ceil(ideal.width), limit), height: ceil(ideal.height))
                measurement = (limit, size)
            }

            let height = min(size.height, area.height)
            let frame = CGRect(x: area.maxX - size.width, y: container.isFlipped ? area.maxY - height : area.minY,
                               width: size.width, height: height)
            let card = controller.view
            if height == size.height {
                if let scrollView {
                    scrollView.documentView = nil
                    scrollView.removeFromSuperview()
                    self.scrollView = nil
                }
                if card.frame != frame { card.frame = frame }
                if card.superview !== container { container.addSubview(card, positioned: .above, relativeTo: nil) }
            } else {
                mountScrollable(card, size: size, frame: frame, in: container)
            }
        }

        private func mountScrollable(_ card: NSView, size: CGSize, frame: CGRect, in container: NSView) {
            let scroll = scrollView ?? NSScrollView(frame: .zero)
            let startingScroll = scrollView == nil
            if startingScroll {
                scroll.drawsBackground = false
                scroll.scrollerStyle = .overlay
                scroll.hasVerticalScroller = true
                scroll.autohidesScrollers = true
                scroll.wantsLayer = true
                scroll.layer?.cornerRadius = NookDesign.Radius.md
                scroll.layer?.masksToBounds = true
                scrollView = scroll
            }
            if scroll.frame != frame { scroll.frame = frame }
            let cardFrame = CGRect(origin: .zero, size: size)
            if card.frame != cardFrame { card.frame = cardFrame }
            if scroll.documentView !== card { scroll.documentView = card }
            if scroll.superview !== container { container.addSubview(scroll, positioned: .above, relativeTo: nil) }
            // Keep the action row visible first. The title and detail stay reachable by scrolling.
            if startingScroll {
                let y = card.isFlipped ? max(0, size.height - scroll.contentSize.height) : 0
                scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }

        private func unmount() {
            scrollView?.documentView = nil
            scrollView?.removeFromSuperview()
            scrollView = nil
            controller?.view.removeFromSuperview()
        }

        func stop() {
            unmount()
            panelHost?.browserMessageLayout.remove(layoutID)
            panelHost = nil
            if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
            closeObserver = nil
        }

        func setContent(_ content: Content, id: UUID, pane: ChromiumWindowRoot.Pane?) {
            if contentID != id {
                measurement = nil
                unmount()
                contentID = id
            }
            self.pane = pane
            if let controller {
                controller.rootView = content
            } else {
                let controller = NSHostingController(rootView: content)
                controller.safeAreaRegions = []
                self.controller = controller
            }
            findPanelHost()
            placeCard()
        }

        isolated deinit { stop() }
    }

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ anchor: Anchor, context: Context) { anchor.setContent(content, id: id, pane: pane) }
    static func dismantleNSView(_ anchor: Anchor, coordinator: ()) { anchor.stop() }
}
