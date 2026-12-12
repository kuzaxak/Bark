// Licensed under GPL-3.0. See LICENSE.
//
//  SpaceTab.swift
//  Nook
//
//  Created by Maciek Bagiński on 30/07/2025.
//

import SwiftUI
import NookDesign
import NookTabsCore
import NookWeb

/// One tab row in the sidebar outline.
public struct SpaceTab: View {
    let item: Item
    var menuContext: TabMenuContext = .sidebar
    /// A tab with a trail of child tabs draws a chevron that collapses it.
    var hasChildren = false

    @State private var isHovering: Bool = false
    @State private var isCloseHovering: Bool = false
    @State private var isResetHovering: Bool = false
    /// The pointer is on the row or one of its buttons; a button's own tracking area takes the
    /// row's hover away, so both count. A rename hides them, so the field gets the whole row.
    private var showsControls: Bool { !isRenaming && (isHovering || isCloseHovering || isResetHovering) }
    @Environment(\.peekedPage) private var peekedPage
    @State private var draftName: String = ""
    @FocusState private var isTextFieldFocused: Bool
    @Environment(BrowserWindowState.self) private var windowState
    @Environment(\.tabActions) private var actions
    @Environment(\.nookSettings) private var nookSettings
    private let renameState = SidebarRenameState.shared

    @Environment(TabsController.self) private var tabs
    private var session: PageSession? { tabs.session(for: item.id) }
    private var isRenaming: Bool { renameState.itemID == item.id }
    private var isUnloaded: Bool { session?.isUnloaded ?? true }
    private var isHibernated: Bool { session?.isHibernated == true }
    private var isSleeping: Bool { isUnloaded || isHibernated }
    private var isKeptAwake: Bool { tabs.isKeptAwake(item.id) }


    public init(
        item: Item,
        menuContext: TabMenuContext = .sidebar,
        hasChildren: Bool = false
    ) {
        self.item = item
        self.menuContext = menuContext
        self.hasChildren = hasChildren
    }

    /// Clicking the chevron toggles the trail without selecting the tab.
    private var trailChevron: some View {
        let isOpen = tabs.isOpen(folder: item.id)
        return Button(action: {
            RowPress.click { withAnimation(NookDesign.Motion.spring) { tabs.toggleFolder(item.id) } }
        }) {
            Image(systemName: "chevron.right")
                .font(.system(size: NookDesign.Size.rowGlyph - 1, weight: .semibold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(isOpen ? 90 : 0))
                .animation(NookDesign.Motion.standard, value: isOpen)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    public var body: some View {
        let title = tabs.title(for: item)
        Button(action: {
            // As in Arc, a click selects and a double-click renames; clicking the current tab does nothing.
            RowPress.click {
                guard !isCurrentTab else { return }
                if isRenaming { commitRename() }
                tabs.select(item.id, in: windowState)
            }
        }) {
            HStack(spacing: NookDesign.Tab.iconGap) {
                if hasChildren { trailChevron }
                ItemFavicon(item: item)
                    .frame(width: NookDesign.Size.favicon, height: NookDesign.Size.favicon)
                    .clipShape(NookDesign.Radius.shape(NookDesign.Radius.xs))
                    .overlay(alignment: .bottomTrailing) {
                        // The tab DevMCP page tools act on.
                        if tabs.agentItemID == item.id {
                            Image(systemName: "sparkle")
                                .font(NookDesign.Font.micro)
                                .foregroundStyle(.primary)
                                .padding(NookDesign.Spacing.xxs / 2)
                                .background(.background, in: Circle())
                                .offset(x: NookDesign.Spacing.xs, y: NookDesign.Spacing.xs)
                        }
                    }
                    .opacity(isSleeping ? NookDesign.Surface.unloadedOpacity : 1)
                if let session, session.hasAudioContent || session.hasPlayingAudio || session.isAudioMuted {
                    Button(action: { RowPress.click { session.toggleMute() } }) {
                        Image(systemName: session.isAudioMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .contentTransition(.symbolEffect(.replace))
                            .font(.system(size: NookDesign.Size.rowGlyph, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(session.isAudioMuted ? "Unmute" : "Mute")
                }

                if isRenaming {
                    TextField("", text: $draftName)
                        .font(NookDesign.Tab.font)
                        .foregroundStyle(.primary)
                        .opacity(isSleeping ? NookDesign.Surface.unloadedOpacity : 1)
                        .textFieldStyle(.plain)
                        .onSubmit { commitRename() }
                        .onEscapeKey { renameState.itemID = nil }
                        .focused($isTextFieldFocused)
                        .onAppear {
                            if draftName.isEmpty { draftName = title }
                            isTextFieldFocused = true
                            selectAllInRenameField()
                        }
                } else {
                    // Hidden shrinkable copy sizes the row; the visible copy is laid out at
                    // full width and faded, so long titles never widen the row.
                    Text(title)
                        .font(NookDesign.Tab.font)
                        .lineLimit(1)
                        .hidden()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .overlay(alignment: .leading) {
                            label(title)
                                .font(NookDesign.Tab.font)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .id(title)
                                .transition(.blurReplace)
                        }
                        // Only a rename animates; a page changing its own title swaps without motion.
                        .animation(NookDesign.Motion.spring, value: item.customTitle)
                        // On hover the text ends before the close button.
                        .nookTrailingFade(reserving: showsControls ? NookDesign.Size.row + (showsReset ? NookDesign.Size.rowButton : 0)
                                          : (peekedPage(item.id) != nil || (isHibernated && !isUnloaded) || isKeptAwake) ? NookDesign.Size.row : 0)
                        .textSelection(.disabled)
                        .opacity(isSleeping ? NookDesign.Surface.unloadedOpacity : 1)
                }
            }
            .overlay(alignment: .trailing) {
                // A Peek open over this tab, shown by its page's icon where the close button goes, as in Arc.
                if !showsControls, let peek = peekedPage(item.id) {
                    peek.favicon
                        .resizable()
                        .scaledToFit()
                        .frame(width: NookDesign.Size.favicon - 2, height: NookDesign.Size.favicon - 2)
                        .clipShape(NookDesign.Radius.shape(NookDesign.Radius.xs))
                        .frame(width: NookDesign.Size.rowButton, height: NookDesign.Size.rowButton)
                        .help("Peek: \(peek.title)")
                } else if !showsControls, isHibernated && !isUnloaded {
                    Image(systemName: "moon.zzz")
                        .font(.system(size: NookDesign.Size.rowGlyph - 1, weight: .medium))
                        .foregroundStyle(.tertiary)
                        .frame(width: NookDesign.Size.rowButton, height: NookDesign.Size.rowButton)
                        .help("Hibernated — click to wake")
                } else if !showsControls, isKeptAwake {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: NookDesign.Size.rowGlyph - 2, weight: .medium))
                        .foregroundStyle(.tertiary)
                        .frame(width: NookDesign.Size.rowButton, height: NookDesign.Size.rowButton)
                        .help("Kept awake")
                }
                if showsControls {
                    HStack(spacing: 0) {
                        // Resets a pinned tab whose page left its pinned URL; sits left of close and fades in with it.
                        if showsReset {
                            Button { RowPress.click { tabs.resetToHome(item.id) } } label: {
                                Image(systemName: "arrow.uturn.backward")
                                    .font(NookDesign.Font.secondary)
                                    .foregroundStyle(.primary)
                                    .frame(width: NookDesign.Size.rowButton, height: NookDesign.Size.rowButton)
                                    .background(isResetHovering ? NookDesign.Surface.fillPressed : Color.clear)
                                    .clipShape(NookDesign.Radius.shape(NookDesign.Radius.sm))
                            }
                            .buttonStyle(.plain)
                            .help("Reset to Pinned URL")
                            .onHoverTracking { isResetHovering = $0 }
                        }
                        // Loaded bookmarks: "-" unloads the page; unloaded bookmarks: "x" removes the item;
                        // normal tabs: "x" closes.
                        let useUnload = tabs.isBookmark(item.id) && !isUnloaded
                        Button(action: {
                            RowPress.click {
                                if useUnload { tabs.unload(item.id) } else { tabs.remove(item.id) }
                                // The next row slides under the pointer; let it show its close button.
                                HoverResync.request(after: NookDesign.Motion.tabCloseDuration)
                            }
                        }) {
                            Image(systemName: useUnload ? "minus" : "xmark")
                                .font(NookDesign.Font.secondary)
                                .foregroundColor(.primary)
                                .frame(width: NookDesign.Size.rowButton, height: NookDesign.Size.rowButton)
                                .background(isCloseHovering ? NookDesign.Surface.fillPressed : Color.clear)
                                .clipShape(NookDesign.Radius.shape(NookDesign.Radius.sm))
                        }
                        .buttonStyle(PlainButtonStyle())
                        .help(useUnload ? "Unload" : "Close")
                        .onHoverTracking { hovering in
                            isCloseHovering = hovering
                        }
                    }
                }
            }
            .padding(.horizontal, NookDesign.Tab.horizontalPadding)
            .frame(height: NookDesign.Tab.height)
            .frame(minWidth: 0, maxWidth: .infinity)
            .overlay {
                if isRenaming {
                    NookDesign.Radius.shape(NookDesign.Tab.radius)
                        .strokeBorder(accentColor, lineWidth: NookDesign.Size.hairlineWidth)
                }
            }
            .nookTabSurface(selected: isCurrentTab, hovered: showsControls)
            // Developer Mode on this tab's site, marked as Arc marks it.
            .overlay {
                if nookSettings.isDeveloperSite(tabs.currentURL(for: item)?.host) {
                    NookDesign.Radius.shape(NookDesign.Tab.radius)
                        .strokeBorder(Color.yellow, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                }
            }
        }
        .buttonStyle(NookTabButtonStyle())
        .simultaneousGesture(TapGesture(count: 2).onEnded { if !isRenaming { startRename(title) } })
        // The whole title, for one too long for the row.
        .help(isRenaming ? "" : title)
        .padding(.vertical, NookDesign.Tab.verticalInset)
        .onHoverTracking { hovering in
            withAnimation(NookDesign.Motion.quick) {
                isHovering = hovering
            }
            // Read by the middle-click handler. Only clear the slot if
            // it still points at this row, so the enter of the next row wins the race
            // against the exit of this one.
            if hovering {
                windowState.hoveredItemID = item.id
            } else if windowState.hoveredItemID == item.id {
                windowState.hoveredItemID = nil
            }
        }
        .onDisappear {
            if windowState.hoveredItemID == item.id { windowState.hoveredItemID = nil }
        }
        .onChange(of: isTextFieldFocused) { _, focused in
            if isRenaming && !focused { commitRename() }
        }
        .onChange(of: isRenaming) { _, renaming in
            if renaming { draftName = title }
        }
        .contextMenu {
            TabContextMenu(itemID: item.id, context: menuContext)
                .environment(windowState)
                .environment(tabs)
                .environment(\.tabActions, actions)
        }
    }

    private var accentColor: Color { actions?.accentColor ?? .accentColor }

    /// The row text: tidied (`TidyTitles`), and a search page's site in a softer tone after its query.
    private func label(_ title: String) -> Text {
        let tidy = tabs.tidyTitle(for: item)
        guard tidy.showsSite, let site = tidy.siteName else { return Text(tidy.title) }
        return Text(tidy.title) + Text("  " + site).foregroundColor(.secondary)
    }

    private var isCurrentTab: Bool {
        tabs.selectedItemID(in: windowState) == item.id
    }

    private var showsReset: Bool { tabs.hasLeftHome(item.id) }

    private func startRename(_ title: String) {
        draftName = title
        renameState.itemID = item.id
        isTextFieldFocused = true
    }

    /// Empty input clears the custom title.
    private func commitRename() {
        guard isRenaming else { return }
        let name = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        renameState.itemID = nil
        isTextFieldFocused = false
        if name != tabs.title(for: item) || name.isEmpty {
            tabs.rename(item.id, name.isEmpty ? nil : name)
        }
    }
}

public extension EnvironmentValues {
    /// The Peek open over a tab in this window, for the tab's row.
    @Entry var peekedPage: (UUID) -> PageSession? = { _ in nil }
}
