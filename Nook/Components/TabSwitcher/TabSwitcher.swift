// Licensed under GPL-3.0. See LICENSE.
//
//  TabSwitcher.swift
//  Nook
//
//  Arc's Control-Tab: hold Control, press Tab to step through this window's recent tabs on a
//  card of page pictures, let go to switch; Shift goes back, the arrow keys move along and
//  between rows, Return switches at once, Escape stays put.
//

import AppKit
import SwiftUI
import NookDesign
import NookTabsCore
import NookWeb
import NookUI

@MainActor
enum TabSwitcher {
    /// Watches for Control being let go (and Escape) while the card is open, and only then:
    /// a modifier release reaches no view, so nothing else can see it.
    private static var monitor: Any?
    private static var resignObserver: NSObjectProtocol?
    private static var windowResignObserver: NSObjectProtocol?
    private static var closeObserver: NSObjectProtocol?
    private static var presentWork: DispatchWorkItem?

    /// Control-Tab (`step` 1) or Control-Shift-Tab (-1): opens the card, or moves along it.
    static func step(_ step: Int, in window: BrowserWindowState, tabs: TabsController) {
        if var state = window.tabSwitcher {
            state.advance(by: step)
            window.tabSwitcher = state
            return
        }
        let width = Double(NSApp.keyWindow?.frame.width ?? 1200)
        guard let state = TabSwitcherState.start(items: Array(tabs.recentItems(in: window).prefix(TabSwitcherState.maxItems)),
                                                 step: step, columns: TabSwitcherState.columns(forWidth: width)) else { return }
        // A quick tap can let Control go before this runs: then it is a plain flip to the last tab.
        guard NSEvent.modifierFlags.contains(.control) else {
            tabs.select(state.highlighted, in: window)
            return
        }
        window.tabSwitcher = state
        install(window: window, tabs: tabs)
        schedulePresent(window)
        // The current tab may never have been left before, or it may have navigated
        // since its last capture. Request its picture while Chromium still shows it.
        tabs.controllableSession(in: window)?.captureSwitcherSnapshot()
    }

    /// Shows the card once Control has been held `presentDelay`; a tap let go sooner never draws it.
    private static func schedulePresent(_ window: BrowserWindowState) {
        let started = ProcessInfo.processInfo.systemUptime
        let work = DispatchWorkItem { [weak window] in
            guard let window, var state = window.tabSwitcher,
                  TabSwitcherState.shouldPresent(elapsed: ProcessInfo.processInfo.systemUptime - started) else { return }
            state.isPresented = true
            withAnimation(NookDesign.Motion.quick) { window.tabSwitcher = state }
        }
        presentWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + TabSwitcherState.presentDelay, execute: work)
    }

    /// Switches to the highlighted tab, or to `itemID` when one was clicked.
    static func commit(_ window: BrowserWindowState, tabs: TabsController, to itemID: UUID? = nil) {
        guard let state = window.tabSwitcher else { return }
        finish(window)
        tabs.select(itemID ?? state.highlighted, in: window)
    }

    static func cancel(_ window: BrowserWindowState) { finish(window) }

    private static func finish(_ window: BrowserWindowState) {
        presentWork?.cancel()
        presentWork = nil
        window.tabSwitcher = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
        if let windowResignObserver { NotificationCenter.default.removeObserver(windowResignObserver) }
        windowResignObserver = nil
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        closeObserver = nil
    }

    private static func install(window: BrowserWindowState, tabs: TabsController) {
        presentWork?.cancel()
        presentWork = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        if let windowResignObserver { NotificationCenter.default.removeObserver(windowResignObserver) }
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        let targetWindow = window.window ?? NSApp.keyWindow
        // A closing or unfocused window takes the card with it.
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: targetWindow, queue: .main) { [weak window] _ in
            MainActor.assumeIsolated { if let window { cancel(window) } }
        }
        windowResignObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: targetWindow, queue: .main) { [weak window] _ in
            MainActor.assumeIsolated { if let window { cancel(window) } }
        }
        // Control let go in another app is never seen here, so losing focus closes the card.
        resignObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak window] _ in
            MainActor.assumeIsolated { if let window { cancel(window) } }
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak window] event in
            guard let window, window.tabSwitcher != nil else { return event }
            switch event.type {
            case .flagsChanged where !event.modifierFlags.contains(.control):
                commit(window, tabs: tabs)
            case .keyDown where event.keyCode == 53: // Escape
                cancel(window)
                return nil
            case .keyDown where event.keyCode == 36 || event.keyCode == 76: // Return, Enter
                commit(window, tabs: tabs)
                return nil
            case .keyDown:
                guard var state = window.tabSwitcher,
                      state.move(keyCode: event.keyCode, characters: event.charactersIgnoringModifiers) else { break }
                window.tabSwitcher = state
                return nil
            default:
                break
            }
            return event
        }
    }
}

/// The card: a row of recent tabs, each its page's picture over its icon and title.
struct TabSwitcherOverlay: View {
    @Environment(BrowserWindowState.self) private var windowState
    @Environment(TabsController.self) private var tabs
    @Environment(\.peekedPage) private var peekedPage

    private let tileWidth: CGFloat = 180
    private let pictureHeight: CGFloat = 112

    var body: some View {
        if let state = windowState.tabSwitcher, state.isPresented {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(tileWidth), spacing: NookDesign.Spacing.sm), count: state.columns),
                      spacing: NookDesign.Spacing.sm) {
                ForEach(Array(state.items.enumerated()), id: \.element) { index, itemID in
                    if let item = tabs.item(itemID) {
                        tile(item, selected: index == state.index)
                    }
                }
            }
            .fixedSize()
            .padding(NookDesign.Spacing.md)
            .nookFloatingSurface(in: NookDesign.Radius.shape(NookDesign.Radius.xl))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .transition(.opacity.combined(with: .scale(scale: 0.97)))
        }
    }

    private func tile(_ item: Item, selected: Bool) -> some View {
        let session = tabs.session(for: item.id)
        let peek = peekedPage(item.id)
        return VStack(alignment: .leading, spacing: NookDesign.Spacing.sm) {
            Group {
                if let picture = session?.switcherSnapshot {
                    Image(platformImage: picture)
                        .resizable()
                        .scaledToFit()
                } else {
                    // A tab whose page has no available picture shows its icon large.
                    ItemFavicon(item: item)
                        .frame(width: NookDesign.Size.essentialsTile, height: NookDesign.Size.essentialsTile)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(width: tileWidth - NookDesign.Spacing.md, height: pictureHeight)
            .background(NookDesign.Surface.fill)
            // The tab's Peek over it, as the window shows it and as Arc's card draws it.
            .overlay {
                if let peek {
                    ZStack {
                        NookDesign.Surface.peekWash
                        Group {
                            if let picture = peek.switcherSnapshot {
                                Image(platformImage: picture)
                                    .resizable()
                                    .scaledToFit()
                            } else {
                                peek.favicon
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: NookDesign.Size.essentialsFavicon, height: NookDesign.Size.essentialsFavicon)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                        }
                        .frame(width: (tileWidth - NookDesign.Spacing.md) * 0.82, height: pictureHeight - 2 * NookDesign.Spacing.xs)
                        .background(NookDesign.Surface.raised)
                        .clipShape(NookDesign.Radius.shape(NookDesign.Radius.sm))
                        .nookElevation(.raised)
                    }
                }
            }
            .clipShape(NookDesign.Radius.shape(NookDesign.Radius.md))
            .overlay(NookDesign.Radius.shape(NookDesign.Radius.md).strokeBorder(NookDesign.Surface.hairline))

            HStack(spacing: NookDesign.Spacing.sm) {
                ItemFavicon(item: item)
                    .frame(width: NookDesign.Size.favicon, height: NookDesign.Size.favicon)
                Text(tabs.title(for: item))
                    .font(NookDesign.Font.body)
                    .lineLimit(1)
                if let peek {
                    Spacer(minLength: NookDesign.Spacing.xs)
                    peek.favicon
                        .resizable()
                        .scaledToFit()
                        .frame(width: NookDesign.Size.favicon, height: NookDesign.Size.favicon)
                }
            }
        }
        .padding(NookDesign.Spacing.sm)
        .frame(width: tileWidth)
        .nookRowSelection(selected, radius: NookDesign.Radius.lg)
        .contentShape(NookDesign.Radius.shape(NookDesign.Radius.lg))
        .onTapGesture { TabSwitcher.commit(windowState, tabs: tabs, to: item.id) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}
