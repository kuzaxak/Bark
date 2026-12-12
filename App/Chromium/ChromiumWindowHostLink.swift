import AppKit
import BarcChromium

/// What a Bark window's engine tells the root view the app gave it.
enum ChromiumWindowHostChange {
    /// `tab`'s page view `view` leaves the window: the tab closed, moved or replaced its contents.
    case pageRetired(tab: Int32, view: UnsafeMutableRawPointer?)
    /// The window entered or left full screen, `page` when a page asked for it. The engine sends
    /// this on every client selection too, naming the selected client.
    case fullscreen(page: Bool, client: Int32)
    /// `tab`'s renderer is gone and its page view `view` shows nothing.
    case pageCrashed(tab: Int32, view: UnsafeMutableRawPointer?)
    case pageRestored(tab: Int32)
    case extensionActionsChanged
}

/// A root view's tie to its Bark window: the root given to the window, and the window's changes
/// while the link lives.
@MainActor
final class ChromiumWindowHostLink {
    private let bridge: BarcBridge
    private let receive: (ChromiumWindowHostChange) -> Void
    private var observation: UInt64 = 0

    init(bridge: BarcBridge, receive: @escaping (ChromiumWindowHostChange) -> Void) {
        self.bridge = bridge
        self.receive = receive
    }

    isolated deinit {
        if observation != 0 { bridge.window_host_unobserve(observation) }
    }

    var isAttached: Bool { observation != 0 }

    /// Observes the window `client` belongs to and gives it `root`. False, observing nothing, when
    /// the window is not a Bark window or already has another root.
    func attach(_ root: NSView, client: Int32) -> Bool {
        guard observation == 0 else { return false }
        let observation = bridge.window_host_observe(client, { event, context in
            guard let event, let context, event.pointee.size >= MemoryLayout<BarcWindowHostEvent>.size else { return }
            let copy = event.pointee
            MainActor.assumeIsolated {
                Unmanaged<ChromiumWindowHostLink>.fromOpaque(context).takeUnretainedValue().deliver(copy)
            }
        }, Unmanaged.passUnretained(self).toOpaque())
        guard observation != 0 else { return false }
        // The root can install its window chrome synchronously during attachment.
        self.observation = observation
        guard bridge.window_set_root_view(client, Unmanaged.passUnretained(root).toOpaque()) == 1 else {
            self.observation = 0
            bridge.window_host_unobserve(observation)
            return false
        }
        return true
    }

    private func deliver(_ event: BarcWindowHostEvent) {
        switch UInt32(bitPattern: event.kind) {
        case BARC_WINDOW_HOST_PAGE_VIEW_RETIRED.rawValue: receive(.pageRetired(tab: event.tab, view: event.view))
        case BARC_WINDOW_HOST_FULLSCREEN_CHANGED.rawValue:
            receive(.fullscreen(page: event.fullscreen == Int32(BARC_FULLSCREEN_PAGE.rawValue), client: event.window))
        case BARC_WINDOW_HOST_PAGE_CRASHED.rawValue: receive(.pageCrashed(tab: event.tab, view: event.view))
        case BARC_WINDOW_HOST_PAGE_RESTORED.rawValue: receive(.pageRestored(tab: event.tab))
        case BARC_WINDOW_HOST_EXTENSION_ACTIONS_CHANGED.rawValue: receive(.extensionActionsChanged)
        default: break
        }
    }
}

/// One page in its own clipped container, with the crashed-page card over it; with no pane, Add
/// Split View's empty pane.
@MainActor
final class ChromiumPageSlot {
    let pane: ChromiumWindowRoot.Pane?
    let container = FlippedView()
    weak var view: NSView?
    private var crashCard: ChromiumCrashedPage?
    private var wakeSnapshotView: NSImageView?
    private var wakeSnapshotDismissal: Task<Void, Never>?
    private let reload: () -> Void
    private var empty: NSView?

    init(pane: ChromiumWindowRoot.Pane?, bridge: BarcBridge) {
        self.pane = pane
        container.wantsLayer = true
        container.layer?.masksToBounds = true
        reload = { [reloadTab = bridge.tab_reload] in
            guard let pane else { return }
            _ = reloadTab(pane.client, pane.tab)
        }
    }

    var showsCrash: Bool { crashCard != nil }

    func setCrashed(_ show: Bool) {
        guard showsCrash != show else { return }
        if show {
            let card = ChromiumCrashedPage(frame: container.bounds)
            card.autoresizingMask = [.width, .height]
            card.reload = reload
            crashCard = card
            container.addSubview(card)
        } else {
            let card = crashCard
            crashCard = nil
            card?.removeFromSuperview()
        }
    }

    /// The page while it is still in this slot; nil once another root took it.
    var heldView: NSView? { view?.superview === container ? view : nil }

    func holds(_ pointer: UnsafeMutableRawPointer?) -> Bool {
        guard let held = heldView, let pointer else { return false }
        return Unmanaged.passUnretained(held).toOpaque() == pointer
    }

    /// Puts `view` in the container, taking out the page this slot held before.
    @discardableResult
    func place(_ view: NSView, hidden: Bool, crashed isCrashed: Bool, while isCurrent: () -> Bool = { true }) -> Bool {
        if view !== self.view, let old = heldView {
            old.removeFromSuperview()
            guard isCurrent() else { return false }
        }
        if view.superview !== container {
            // Let AppKit move an already-mounted view directly. Detaching
            // first would tell a same-window renderer that its window closed.
            view.frame = container.bounds
            guard isCurrent() else { return false }
            view.autoresizingMask = [.width, .height]
            guard isCurrent() else { return false }
            self.view = view
            container.addSubview(view, positioned: .below, relativeTo: crashCard)
            guard isCurrent() else { return false }
        } else {
            self.view = view
        }
        view.isHidden = hidden
        guard isCurrent() else { return false }
        setCrashed(isCrashed)
        return isCurrent()
    }

    func showWakeSnapshot(_ image: NSImage, maxDuration: Duration = .milliseconds(1200)) {
        wakeSnapshotDismissal?.cancel()
        let snapshotView: NSImageView
        if let existing = wakeSnapshotView {
            snapshotView = existing
        } else {
            let view = NSImageView(frame: container.bounds)
            view.imageScaling = .scaleProportionallyUpOrDown
            view.imageAlignment = .alignTop
            view.autoresizingMask = [.width, .height]
            view.wantsLayer = true
            view.layer?.masksToBounds = true
            if let crashCard {
                container.addSubview(view, positioned: .below, relativeTo: crashCard)
            } else {
                container.addSubview(view)
            }
            wakeSnapshotView = view
            snapshotView = view
        }
        snapshotView.alphaValue = 1
        snapshotView.image = image
        snapshotView.frame = container.bounds
        wakeSnapshotDismissal = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: maxDuration) } catch { return }
            self?.dismissWakeSnapshot(animated: true)
        }
    }

    func dismissWakeSnapshot(animated: Bool = true) {
        wakeSnapshotDismissal?.cancel()
        wakeSnapshotDismissal = nil
        guard let snapshotView = wakeSnapshotView else { return }
        wakeSnapshotView = nil
        if animated {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.12
                snapshotView.animator().alphaValue = 0
            }, completionHandler: {
                MainActor.assumeIsolated { snapshotView.removeFromSuperview() }
            })
        } else {
            snapshotView.removeFromSuperview()
        }
    }

    /// Autoresizing rounds a fractional container size; the page takes it exactly.
    func fillContainer() {
        heldView?.frame = container.bounds
        wakeSnapshotView?.frame = container.bounds
        crashCard?.frame = container.bounds
        empty?.frame = container.bounds
    }

    func showEmpty(_ make: () -> NSView, while isCurrent: () -> Bool) -> Bool {
        guard empty == nil else { return true }
        let view = make()
        guard isCurrent() else { return false }
        view.frame = container.bounds
        view.autoresizingMask = [.width, .height]
        guard isCurrent() else { return false }
        empty = view
        container.addSubview(view)
        return isCurrent()
    }

    final class FlippedView: NSView {
        override var isFlipped: Bool { true }
    }
}

/// What a page's place shows while its renderer is gone.
final class ChromiumCrashedPage: NSView {
    var reload: (() -> Void)?
    var reportProblem: () -> Void = ChromiumProblemReport.open

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        let title = NSTextField(labelWithString: "This page crashed")
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        let reloadButton = NSButton(title: "Reload", target: self, action: #selector(reloadPage))
        let reportButton = NSButton(title: "Report a Problem…", target: self, action: #selector(reportPageProblem))
        let stack = NSStackView(views: [title, reloadButton, reportButton])
        stack.orientation = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([stack.centerXAnchor.constraint(equalTo: centerXAnchor),
                                     stack.centerYAnchor.constraint(equalTo: centerYAnchor)])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    @objc private func reloadPage() { reload?() }
    @objc private func reportPageProblem() { reportProblem() }
}
