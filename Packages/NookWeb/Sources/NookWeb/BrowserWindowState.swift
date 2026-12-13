// Licensed under GPL-3.0. See LICENSE.
//
//  BrowserWindowState.swift
//  NookWeb
//
//  Created by Jonathan Caudill on 12/09/2024.
//

import Foundation
import NookTabsCore
import SwiftUI

/// The platform window behind a `BrowserWindowState`. AppKit's `NSWindow` conforms in the app.
@MainActor
public protocol WindowHandle: AnyObject {
    /// The frame as a string the same platform can parse back (`NSStringFromRect` on macOS).
    var frameString: String? { get }
    func applyFrame(_ rectString: String)
    func bringToFront()
}

/// Represents the state of a single browser window, allowing multiple windows
/// to have independent tab selections and UI states while sharing the same tab data.
@MainActor
@Observable
public class BrowserWindowState {
    /// Unique identifier for this window instance
    public let id: UUID
    /// Latest native selection intent; selected item/space changes only after
    /// actual native admission. Scoped here, never in a parallel item registry.
    /// A pending initial product may join actual preparation outcomes. This is
    /// a terminal notification, not presentation ownership or a retry scheduler.
    @ObservationIgnored public var nativePresentationDidSettle: (@MainActor (Bool) -> Void)?
    @ObservationIgnored var nativeSelectionGeneration: UUID? {
        didSet {
            guard let interrupted = nativeSpaceSwitchInterrupted,
                  oldValue == interrupted.generation, nativeSelectionGeneration != oldValue else { return }
            nativeSpaceSwitchInterrupted = nil
            // Let the new selection finish updating its ownership before the
            // interrupted request is allowed to close its unselected tab.
            Task { @MainActor in interrupted.finish() }
        }
    }
    @ObservationIgnored var nativeSpaceSwitchInterrupted: (generation: UUID, finish: @MainActor () -> Void)?
    @ObservationIgnored var nativeSpaceSwitch: (generation: UUID, destination: UUID)?
    /// Relative space commands follow the outstanding request until Chromium settles it.
    var pendingNativeSpaceID: UUID? {
        guard let nativeSpaceSwitch, nativeSpaceSwitch.generation == nativeSelectionGeneration else { return nil }
        return nativeSpaceSwitch.destination
    }
    public var nativeSpaceSwitchIsPending: Bool { pendingNativeSpaceID != nil }
    public internal(set) var nativeSpaceSwitchIsUnresolved = false
    @ObservationIgnored weak var nativeSelectionSession: PageSession?
    @ObservationIgnored var nativeSplitPreparation: NativeSplitPreparation?


    /// Sidebar width for this window
    public var sidebarWidth: CGFloat = SidebarWidth.standard
    public var isSidebarResizeHovered = false
    public var isAddressEditing = false

    /// Last non-zero sidebar width so we can restore when toggling visibility
    public var savedSidebarWidth: CGFloat = SidebarWidth.standard

    /// Width for the AI assistant sidebar when visible
    public var aiSidebarWidth: CGFloat = 350

    /// Usable width for sidebar content (excludes padding)
    public var sidebarContentWidth: CGFloat = 234

    /// Whether the sidebar is visible in this window
    public var isSidebarVisible: Bool = true

    /// Whether the sidebar menu is visible in this window
    public var isSidebarMenuVisible: Bool = false

    /// The theme of the space being made while the sidebar's Create a Space flow is open, nil
    /// otherwise. The window shows it as a preview before the space exists.
    public var spaceDraftTheme: SpaceTheme?

    /// How far the library has been pulled open by a swipe in progress, in points; nil while no
    /// swipe drives it and `isSidebarMenuVisible` alone says where it sits.
    public var libraryDrag: CGFloat?

    /// Whether the Portrait capture card (a framed screenshot of the page) is open.
    public var isPortraitCaptureVisible: Bool = false

    /// The Control-Tab switcher while it is open over this window.
    public var tabSwitcher: TabSwitcherState?

    /// The selected tab in the sidebar menu (history or downloads)
    public var sidebarMenuSelectedTab: SidebarMenuTab = .history

    /// Whether the AI chat panel is visible in this window
    public var isSidebarAIChatVisible: Bool = false

    /// The right column's tab while Developer Mode is on. The column is the AI chat otherwise.
    public var devPanelTab: DevPanelTab = .agent
    /// Text a pick or Send to Agent put in the Agent tab's compose box; the chat takes it and clears it.
    public var agentDraft: String?

    /// Whether the command palette is visible in this window
    public var isCommandPaletteVisible: Bool = false
    @ObservationIgnored var sidebarRevealRequest: UUID?
    /// An item the sidebar scrolls to once, then clears.
    public var sidebarRevealItemID: UUID?

    /// Whether the extension library panel is visible in this window
    public var isExtensionLibraryVisible: Bool = false

    /// Whether the Boost panel for the selected page is open in this window
    public var isBoostPanelVisible: Bool = false
    /// The Boost panel next opens on its list of every Boost.
    public var boostPanelOpensLibrary: Bool = false

    /// Which of this window's pages the sidebar's mini player shows.
    public var miniPlayer = MiniPlayer()

    // MARK: - App-side objects
    //
    // Typed accessors live in the app (`BrowserWindowState+macOS.swift`); the storage is here so
    // one window state carries them. Observed storage keeps views that read the typed accessor
    // updating; `@ObservationIgnored` storage is for references nothing renders from.

    /// Read inside the sidebar's PiP view body, so it stays observed.
    public var sidebarPiPStorage: Any?
    @ObservationIgnored public weak var commandPaletteStorage: AnyObject?

    /// Frame of the URL bar within this window
    public var urlBarFrame: CGRect = .zero

    public struct BrowserStatus: Identifiable {
        public let id = UUID()
        public let title: String
        public let icon: String
        public let page: PageSession.BrowserMessageOrigin?
    }

    public private(set) var browserStatus: BrowserStatus?
    public var defaultBrowserOfferID: UUID?
    @ObservationIgnored private var browserStatusExpiry: Task<Void, Never>?

    public func showBrowserStatus(_ title: String, icon: String = "checkmark.circle", page: PageSession? = nil,
                                  lifetime: Duration = .seconds(2)) {
        let status = BrowserStatus(title: title, icon: icon, page: page?.browserMessageOrigin)
        browserStatusExpiry?.cancel()
        browserStatus = status
        browserStatusExpiry = Task { [weak self] in
            do { try await Task.sleep(for: lifetime) } catch { return }
            guard self?.browserStatus?.id == status.id else { return }
            self?.browserStatus = nil
        }
    }

    /// Compositor version counter for this window (incremented when tab ownership changes)
    public var compositorVersion: Int = 0

    /// The sidebar tab row the pointer is over, for middle-click to close.
    /// Observation-ignored on purpose: this changes on every hover and nothing
    /// renders from it, so tracking it would invalidate views for nothing.
    @ObservationIgnored public var hoveredItemID: UUID?

    /// Favorite tile under the pointer for this window's middle-click behavior.
    @ObservationIgnored public var hoveredFavoriteID: UUID?

    /// Sidebar views under the pointer, for the mouse back and forward buttons to switch spaces.
    /// A count, since the hover overlay and the docked sidebar briefly overlap when one replaces
    /// the other. Observation-ignored for the same reason as `hoveredItemID`.
    @ObservationIgnored public var sidebarHoverCount = 0
    public var isSidebarHovered: Bool { sidebarHoverCount > 0 }

    /// The platform window, set by the app once it exists.
    @ObservationIgnored public weak var windowHandle: WindowHandle? {
        didSet {
            applyPendingFrame()
            if pendingBringToFront, let windowHandle {
                pendingBringToFront = false
                windowHandle.bringToFront()
            }
        }
    }

    /// Saved frame to apply once the platform window exists.
    @ObservationIgnored var pendingFrame: String?

    @ObservationIgnored var pendingBringToFront = false

    /// Brings the platform window to front and makes it key, now or once it exists.
    public func bringToFront() {
        guard let windowHandle else {
            pendingBringToFront = true
            return
        }
        windowHandle.bringToFront()
    }

    /// Applies `pendingFrame` after the window's own setup, which restores the autosaved frame
    /// asynchronously and would otherwise overwrite the saved one.
    func applyPendingFrame() {
        guard let frame = pendingFrame, let handle = windowHandle else { return }
        pendingFrame = nil
        handle.applyFrame(frame)
    }

    // MARK: - Incognito/Ephemeral State

    /// Whether this window is an incognito/private browsing window
    public var isIncognito: Bool = false

    /// The ephemeral, non-persistent data store this incognito window's pages use.
    /// Only set when isIncognito is true.
    public var ephemeralProfile: Profile?

    /// Whether the download warning has been shown in this incognito session
    var hasShownDownloadWarning: Bool = false

    // MARK: - Tab Model (TabsController)

    /// The space this window shows.
    public var spaceID: UUID? {
        didSet {
            if oldValue != spaceID, sidebarRevealItemID != nil { sidebarRevealItemID = nil }
        }
    }

    /// While a swipe moves the space pages: the spaces either side of it and how far it is between them.
    public var spaceSwipe: SpaceSwipe?

    /// The selected item per space in this window.
    var selectedItemBySpace: [UUID: UUID] = [:]

    /// Items this window selected in each space, most recent last. Closing the selected item
    /// returns to the one before it. In memory only.
    var recentItemsBySpace: [UUID: [UUID]] = [:]

    /// Spaces whose last open tab was closed in this window. Returning to one shows the empty
    /// space instead of selecting its first tab. In memory only.
    var emptiedSpaces: Set<UUID> = []

    /// The space a Chromium window last entered or left empty. Chromium keeps showing some other
    /// client's page there, which the shell covers while this holds.
    var nativeEmptySpaceID: UUID?
    /// The page Nook shows next once this window's shown page actually closes.
    var nativeCloseSuccessor: UUID?
    public var showsNativeEmptySpace: Bool {
        spaceID != nil && nativeEmptySpaceID == spaceID && selectedItemID == nil
    }

    /// The selected item in the current space. There is no global current tab.
    public var selectedItemID: UUID? {
        spaceID.flatMap { selectedItemBySpace[$0] }
    }

    /// The split pair shown in this window, if any.
    public var split: SplitRecord?

    /// A private window's in-memory tree: one temporary space. Never saved. nil for regular windows.
    public var privateTree: TabTree?

    /// Runtime ownership only. Private-tree/selection publication exposes map
    /// changes; each PageSession publishes its own live state. Keeping the map
    /// unobserved lets a native handoff bind both owners before tree callbacks.
    @ObservationIgnored var privateSessions: [UUID: PageSession] = [:]

    /// A private window's reopen-closed history, newest last. Memory only.
    var privateClosed: [ClosedEntry] = []
    /// Opener records of the private tree, kept off disk like everything else in it.
    var privateOpeners: [UUID: UUID] = [:]

    public init(id: UUID = UUID()) {
        self.id = id
    }

    /// Increment the compositor version to trigger UI updates
    public func refreshCompositor() {
        compositorVersion += 1
    }
}

/// The sidebar menu's two tabs. The app aliases its own `Tabs` to this.
public enum SidebarMenuTab: Hashable, Sendable {
    case history
    case downloads
    case spaces
}

/// `progress` of the way from space `from` to space `to`, while a swipe is under way.
public struct SpaceSwipe: Equatable, Sendable {
    public let from: UUID
    public let to: UUID
    public let progress: Double

    public init(from: UUID, to: UUID, progress: Double) {
        self.from = from
        self.to = to
        self.progress = progress
    }
}
