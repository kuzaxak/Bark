// Licensed under GPL-3.0. See LICENSE.
//
//  SpaceView.swift
//  Nook
//
//  Created by Maciek Bagiński on 04/08/2025.
//
//  A space's sidebar outline: pinned section rows, the separator and new-tab button, then
//  tabs section rows. Rows come flattened from `TabsController.rows(space:in:)`; each section is
//  one drop zone whose rows all share `Tab.stride` height (including vertical card insets), which the
//  drop position math in `NookDragSessionManager` relies on.
//

import SwiftUI
import NookDesign
import NookTabsCore
import NookWeb
import NookUI

struct SpaceView: View {
    let spaceID: UUID
    let isActive: Bool
    @Binding var isSidebarHovered: Bool

    @EnvironmentObject var browserManager: BrowserManager
    @Environment(BrowserWindowState.self) private var windowState
    @Environment(CommandPalette.self) private var commandPalette
    @Environment(TabOrganizerManager.self) private var tabOrganizerManager
    @Environment(\.nookSettings) private var nookSettings
    @ObservedObject private var dragSession = NookDragSessionManager.shared
    @State private var isNewTabHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(spaceID: UUID, isActive: Bool, isSidebarHovered: Binding<Bool>) {
        self.spaceID = spaceID
        self.isActive = isActive
        self._isSidebarHovered = isSidebarHovered
    }

    private var tabs: TabsController { browserManager.tabs }

    private var outerWidth: CGFloat {
        let visibleWidth = windowState.sidebarWidth
        if visibleWidth > 0 {
            return visibleWidth
        }
        return max(browserManager.getSavedSidebarWidth(for: windowState), 0)
    }

    private var innerWidth: CGFloat {
        max(outerWidth - NookDesign.Spacing.sidebarInset * 2, 0)
    }

    var body: some View {
        let rows = tabs.rows(space: spaceID, in: windowState)
        let pinned = rows.filter { $0.section == .pinned }
        let regular = rows.filter { $0.section == .tabs }
        let split = splitPanes(in: rows)

        ScrollViewReader { proxy in
        ScrollView(.vertical) {
            VStack(spacing: NookDesign.Spacing.sectionGap) {
                // An empty pinned section shows a drop slot only while a drag is on.
                if !pinned.isEmpty {
                    sectionList(.pinned(spaceID: spaceID), rows: pinned, split: split, showsTail: false)
                        .transition(.opacity.combined(with: .scale(scale: 0.95, anchor: .top)))
                }

                VStack(spacing: NookDesign.Spacing.sectionGap) {
                    separatorAndNewTab(regular: regular, hasPinnedRows: !pinned.isEmpty)
                    sectionList(.tabs(spaceID: spaceID), rows: regular, split: split, showsTail: true)
                }
            }
            .animation(reduceMotion || dragSession.isDragging ? nil : NookDesign.Motion.tabClose, value: pinned.isEmpty)
            .frame(minWidth: 0, maxWidth: innerWidth, alignment: .leading)
            // Inset the rows, not the scroll viewport: the indicator belongs at the sidebar edge.
            .padding(.horizontal, NookDesign.Spacing.sidebarInset)
        }
        // Selection from the keyboard, the command bar or the switcher scrolls just enough to
        // show the tab; a click on a visible row scrolls nothing.
        .onChange(of: windowState.selectedItemID) { _, itemID in
            guard isActive, let itemID, !dragSession.isDragging else { return }
            // A selected tab in a collapsed folder may have just been inserted.
            DispatchQueue.main.async {
                guard windowState.spaceID == spaceID, windowState.selectedItemID == itemID,
                      !dragSession.isDragging else { return }
                withAnimation(NookDesign.Motion.standard) { proxy.scrollTo(itemID) }
            }
        }
        .onChange(of: windowState.sidebarRevealItemID, initial: true) { _, itemID in
            guard isActive, let itemID else { return }
            // The folders just opened lay out their rows on the next pass.
            DispatchQueue.main.async {
                guard windowState.spaceID == spaceID, windowState.sidebarRevealItemID == itemID else { return }
                if browserManager.tabs.spaceID(of: itemID) == spaceID {
                    withAnimation(NookDesign.Motion.standard) { proxy.scrollTo(itemID, anchor: .center) }
                }
                windowState.sidebarRevealItemID = nil
            }
        }
        }
        .contentMargins(.trailing, 0, for: .scrollIndicators)
        .modifier(SidebarScrollIndicator())
        .contentShape(Rectangle())
        .frame(minWidth: 0, maxWidth: outerWidth, alignment: .leading)
    }

    // MARK: - Sections

    private func sectionList(_ section: Parent, rows allRows: [Row], split: SplitPanes?, showsTail: Bool) -> some View {
        // The split is one row at its anchor; its other panes' own rows are hidden.
        let rows = split.map { split in allRows.filter { !split.contains($0.id) || $0.id == split.anchorID } } ?? allRows
        let zone = DropZoneID.section(section)
        let position = dragSession.dropPosition?.zone == zone ? dragSession.dropPosition : nil
        let isSource = dragSession.isDragging && dragSession.sourceZone == zone
        let isDestination = position != nil || (isSource && dragSession.dropPosition == nil && dragSession.activeZone == zone)
        let boundary = position.map { $0.index + ($0.placement == .after ? 1 : 0) }
        let preview = TabReorderPreview(
            rows: rows, draggedID: dragSession.draggedItem?.tabId ?? spaceID,
            destinationBoundary: boundary, sourceInThisSection: isSource,
            isDestination: isDestination, isIntoFolder: position?.placement == .into
        )
        return NookDropZoneHostView(
            zoneID: zone,
            layout: .rows(rows),
            manager: dragSession,
            onDrop: { itemID, position in
                tabs.drop(itemID, at: position, section: section, rows: rows)
            }
        ) {
            VStack(spacing: 0) {
                let content = Group {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        rowView(row, zone: zone, split: split, isDropTarget: position == DropPosition(zone: zone, index: index, placement: .into))
                            .padding(.leading, CGFloat(row.depth) * NookDesign.Spacing.folderIndent)
                            .transition(.asymmetric(
                                insertion: .identity,
                                removal: .opacity
                            ))
                            // Zen keeps a dimmed source in place while its floating card
                            // follows the pointer freely; only the insertion marker moves.
                            .opacity(preview.containsDraggedRow(id: row.id) ? (dragSession.isFinishingDrag ? 0 : 0.3) : 1)
                            // Only release makes the neighboring rows move aside, in sync
                            // with the native floating card's 100ms landing animation.
                            .offset(y: dragSession.isFinishingDrag ? CGFloat(preview.rowOffset(for: row.id)) * NookDesign.Tab.stride : 0)
                            .animation(reduceMotion ? nil : NookDesign.Motion.tabReorder, value: dragSession.isFinishingDrag)
                    }
                }
                if dragSession.isDragging {
                    VStack(spacing: 0) { content }
                } else {
                    LazyVStack(spacing: 0) { content }
                        // Keep row identities stable so remaining tabs slide into the gap.
                        // Apply the same layout animation to temporary and pinned rows.
                        .animation(reduceMotion ? nil : NookDesign.Motion.tabClose, value: rows.map(\.id))
                }
                if dragSession.isFinishingDrag, !isSource, isDestination, preview.gapIndex != nil, !rows.isEmpty {
                    Color.clear.frame(height: NookDesign.Tab.stride)
                }

                if allRows.isEmpty, !showsTail {
                    emptySectionSlot(isActive: dragSession.activeZone == zone)
                }

                if showsTail {
                    Color.clear
                        .contentShape(Rectangle())
                        .conditionalWindowDrag()
                        .frame(minHeight: NookDesign.Size.dropTail, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 0, maxWidth: innerWidth, alignment: .leading)
            .overlay(alignment: .topLeading) {
                if !dragSession.isFinishingDrag, let gap = boundary, preview.gapIndex != nil {
                    dropLine
                        .padding(.leading, dropLineIndent)
                        .offset(y: CGFloat(gap) * NookDesign.Tab.stride)
                        .animation(reduceMotion ? nil : NookDesign.Motion.tabReorder, value: gap)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            // Rows have their own menus; this one covers the gaps and the tail of the section.
            .contextMenu {
                Button {
                    tabs.createFolderForRename(in: section, after: tabs.children(of: section).last?.id)
                } label: {
                    Label("New Folder", systemImage: "folder.badge.plus")
                }
            }
        }
    }

    private func emptySectionSlot(isActive: Bool) -> some View {
        NookDesign.Radius.shape(NookDesign.Radius.md)
            .strokeBorder(style: StrokeStyle(lineWidth: NookDesign.Size.hairlineWidth, dash: [NookDesign.Spacing.sm, NookDesign.Spacing.xs]))
            .foregroundStyle(isActive ? NookDesign.Surface.dropBorderActive : NookDesign.Surface.dropBorderIdle)
            .background(NookDesign.Radius.shape(NookDesign.Radius.md).fill(isActive ? NookDesign.Surface.fillPressed : Color.clear))
            .frame(height: NookDesign.Tab.height)
            .padding(.vertical, NookDesign.Tab.verticalInset)
            .animation(NookDesign.Motion.quick, value: isActive)
    }

    /// Leading inset of a drop line. The overlay spans the row including its depth padding.
    private var dropLineIndent: CGFloat {
        CGFloat(dragSession.dropDepth) * NookDesign.Spacing.folderIndent
    }

    private var dropLine: some View {
        HStack(spacing: 0) {
            Circle()
                .strokeBorder(Color.primary.opacity(0.7), lineWidth: NookDesign.Tab.dropIndicatorHeight)
                .frame(width: NookDesign.Tab.dropIndicatorDot, height: NookDesign.Tab.dropIndicatorDot)
            Capsule()
                .fill(Color.primary.opacity(0.7))
                .frame(height: NookDesign.Tab.dropIndicatorHeight)
        }
        .frame(height: NookDesign.Tab.dropIndicatorDot)
        .offset(y: -NookDesign.Tab.dropIndicatorDot / 2)
    }

    @ViewBuilder
    private func rowView(_ row: Row, zone: DropZoneID, split: SplitPanes?, isDropTarget: Bool) -> some View {
        if let split, row.id == split.anchorID {
            SplitTabRow(items: split.items, zoneID: zone)
        } else {
            NookDragSourceView(
                item: NookDragItem(tabId: row.item.id, title: tabs.title(for: row.item), urlString: tabs.currentURL(for: row.item)?.absoluteString ?? ""),
                icon: row.item.isFolder ? Image(systemName: "folder.fill") : tabs.favicon(for: row.item),
                zoneID: zone,
                manager: dragSession
            ) {
                if row.item.isFolder {
                    TabFolderView(item: row.item, spaceID: spaceID, isDropTarget: isDropTarget)
                } else {
                    SpaceTab(item: row.item, hasChildren: row.hasChildren)
                }
            }
            .id(row.item.id)
        }
    }

    // MARK: - Split

    private struct SplitPanes {
        let items: [Item]
        /// The row the split is drawn at.
        let anchorID: UUID

        func contains(_ id: UUID) -> Bool { items.contains { $0.id == id } }
    }

    /// The window's split, anchored at the row of its first pane that appears in the outline.
    private func splitPanes(in rows: [Row]) -> SplitPanes? {
        guard let split = windowState.split,
              let anchor = split.itemIDs.first(where: { id in rows.contains { $0.id == id } })
        else { return nil }
        let items = split.itemIDs.compactMap(tabs.item)
        guard items.count == split.itemIDs.count else { return nil }
        return SplitPanes(items: items, anchorID: anchor)
    }

    // MARK: - Separator and New Tab

    private func separatorAndNewTab(regular: [Row], hasPinnedRows: Bool) -> some View {
        let looseTabs = regular.filter { $0.depth == 0 && !$0.item.isFolder }.map(\.item.id)
        return VStack(spacing: NookDesign.Spacing.xs) {
            SpaceSeparator(
                isHovering: $isSidebarHovered,
                onClear: { tabs.clearTabs(in: spaceID) },
                onOrganize: nookSettings.tabOrganizerEnabled && tabOrganizerManager.isAvailable ? {
                    Task {
                        await tabOrganizerManager.organizeTabs(in: spaceID, using: tabs)
                    }
                } : nil,
                isOrganizing: tabOrganizerManager.isOrganizing,
                tabCount: looseTabs.count,
                clearCount: tabs.tabsToClear(in: spaceID).count
            )
            .padding(.horizontal, NookDesign.Spacing.md)

            if !hasPinnedRows, dragSession.isDragging {
                // Reuse the New Tab slot, so revealing an empty pin target cannot push the
                // whole list down beneath the pointer at the start of a drag.
                sectionList(.pinned(spaceID: spaceID), rows: [], split: nil, showsTail: false)
            } else {
                newTabButton
            }
        }
    }

    private var newTabButton: some View {
        Button {
            commandPalette.open()
        } label: {
            HStack(spacing: NookDesign.Tab.iconGap) {
                Image(systemName: "plus")
                    .font(.system(size: NookDesign.Size.favicon, weight: .medium))
                    .frame(width: NookDesign.Size.favicon)
                Text("New Tab")
                    .font(NookDesign.Tab.font)
                Spacer(minLength: 0)
                if isNewTabHovering {
                    Text("⌘T")
                        .font(NookDesign.Font.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .foregroundStyle(isNewTabHovering ? .secondary : .tertiary)
            .padding(.horizontal, NookDesign.Tab.horizontalPadding)
            .frame(height: NookDesign.Tab.height)
            .frame(maxWidth: .infinity)
            .background(isNewTabHovering ? NookDesign.Surface.fill : Color.clear)
            .clipShape(NookDesign.Radius.shape(NookDesign.Radius.md))
            .contentShape(NookDesign.Radius.shape(NookDesign.Radius.md))
            .padding(.vertical, NookDesign.Tab.verticalInset)
        }
        .buttonStyle(NookTabButtonStyle())
        .onHoverTracking { hovering in
            withAnimation(NookDesign.Motion.quick) { isNewTabHovering = hovering }
        }
    }
}

private struct SidebarScrollIndicator: ViewModifier {
    @Environment(BrowserWindowState.self) private var windowState
    @State private var isUserScrolling = false
    @State private var showsScrollIndicator = false

    func body(content: Content) -> some View {
        content
            // `.hidden` still shows a scroller when the system is set to always show them; `.never` does not.
            .scrollIndicators(showsScrollIndicator && !windowState.isSidebarResizeHovered && NSScroller.preferredScrollerStyle == .overlay ? .visible : .never)
            .onScrollPhaseChange { _, phase in
                // Tracking alone (a finger resting on the pad) is not scrolling.
                isUserScrolling = phase == .interacting || phase == .decelerating
                if isUserScrolling { showsScrollIndicator = true }
            }
            .task(id: isUserScrolling) {
                guard !isUserScrolling else { return }
                do {
                    try await Task.sleep(for: .milliseconds(650))
                    showsScrollIndicator = false
                } catch {
                    // A new scroll cancels the pending hide.
                }
            }
            .onDisappear {
                isUserScrolling = false
                showsScrollIndicator = false
            }
    }
}
