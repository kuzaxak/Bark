// Licensed under GPL-3.0. See LICENSE.
//
//  TopBarView.swift
//  Nook
//
//  Created by Reynold on 23/09/2025.
//

import AppKit
import SwiftUI
import NookDesign
import NookWeb
import NookUI

enum TopBarMetrics {
    static let height: CGFloat = 40
    static let horizontalPadding: CGFloat = 6
    static let verticalPadding: CGFloat = 5
}

struct TopBarView: View {
    @EnvironmentObject var browserManager: BrowserManager
    @Environment(BrowserWindowState.self) private var windowState
    @Environment(\.nookSettings) var nookSettings
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.chromiumAddressMessage) private var browserMessage
    @State private var previousTabId: UUID? = nil

    var body: some View {
        let cornerRadius: CGFloat = nookSettings.hideWebContentBorder ? 0 : NookDesign.Radius.page

        HStack(alignment: .top, spacing: NookDesign.Spacing.md) {
            HStack(spacing: NookDesign.Spacing.md) {
                if !windowState.isSidebarVisible {
                    Button("Toggle Sidebar", systemImage: "sidebar.left") {
                        browserManager.toggleSidebar(for: windowState)
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(NookIconButtonStyle())
                }
                SidebarHistoryButtons(atTop: true)
            }
            .frame(height: TopBarMetrics.height)

            VStack(alignment: .leading, spacing: 0) {
                URLBarView(isSidebarHovered: false, nativeTopBar: true)
                    .frame(height: TopBarMetrics.height)
                if let browserMessage, browserMessage.placement == .belowAddress, browserMessage.message.isActionable {
                    browserMessage.row(fillsWidth: false)
                        .padding(.bottom, NookDesign.Spacing.sm)
                }
            }
            .background {
                if let browserMessage, browserMessage.placement == .belowAddress,
                   let status = browserMessage.passiveMessage {
                    // Copy feedback and other brief statuses do not resize the renderer.
                    AddressAnchoredPanel(width: NookDesign.Size.browserMessageMaxWidth, passiveBelowAddress: true,
                                         canPresent: { $0 === windowState.window && !browserManager.dialogManager.isVisible }) {
                        status.card(accent: browserMessage.accent)
                            .frame(maxWidth: NookDesign.Size.browserMessageMaxWidth)
                            .environment(\.colorScheme, browserMessage.colorScheme)
                    }
                }
            }

            Spacer(minLength: 0)

            if browserManager.nookSettings?.showAIAssistant ?? false, !windowState.isSidebarAIChatVisible {
                ChatButton()
                    .frame(height: TopBarMetrics.height)
            }
        }
        // Toolbar commands follow the page color; browser messages use their window's appearance.
        .environment(\.colorScheme, pageColor.map { $0.isPerceivedDark ? .dark : .light } ?? colorScheme)
        .padding(.horizontal, TopBarMetrics.horizontalPadding)
        .frame(maxWidth: .infinity)
        .background(topBarBackgroundColor)
        .animation(shouldAnimateColorChange ? NookDesign.Motion.standard : nil, value: topBarBackgroundColor)
        .clipShape(
            UnevenRoundedRectangle(
                topLeadingRadius: cornerRadius,
                bottomLeadingRadius: 0,
                bottomTrailingRadius: 0,
                topTrailingRadius: cornerRadius,
                style: .continuous
            )
        )
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(bottomBorderColor)
                .frame(height: NookDesign.Size.hairlineWidth)
                .animation(shouldAnimateColorChange ? NookDesign.Motion.standard : nil, value: bottomBorderColor)
        }
        .background(
            GeometryReader { geometry in
                Color.clear
                    .preference(
                        key: URLBarFramePreferenceKey.self,
                        value: geometry.frame(in: .named("WindowSpace"))
                    )
            }
        )
        .onAppear {
            // Initialize previousTabId to the selection so the first color change doesn't animate
            previousTabId = windowState.selectedItemID
        }
        .onChange(of: windowState.selectedItemID) { oldId, newId in
            previousTabId = oldId
            // Update previousTabId after a brief delay so the next color change within this page animates
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                previousTabId = newId
            }
        }
    }

    // Determine if we should animate color changes (within same tab) or snap (tab switch)
    private var shouldAnimateColorChange: Bool {
        let selectedItemID = browserManager.tabs.selectedSession(in: windowState)?.id
        return selectedItemID == previousTabId
    }

    /// The colour the page reports for its top edge, else its background; nil before it loads.
    private var pageColor: NSColor? {
        let session = browserManager.frontPage(in: windowState)
        return session?.topBarBackgroundColor ?? session?.pageBackgroundColor
    }

    private var topBarBackgroundColor: Color {
        pageColor.map { Color(nsColor: $0) } ?? Color(nsColor: .windowBackgroundColor)
    }

    // Bottom border color - lighter when dark, darker when light
    private var bottomBorderColor: Color {
        if let currentTab = browserManager.tabs.selectedSession(in: windowState),
            let topBarColor = currentTab.topBarBackgroundColor
        {
            let baseColor = Color(nsColor: topBarColor)
            // Make lighter if dark, darker if light
            return adjustColorBrightness(
                baseColor,
                factor: topBarColor.isPerceivedDark ? 1.2 : 0.85
            )
        }
        // Fallback to page background color
        if let currentTab = browserManager.tabs.selectedSession(in: windowState),
            let pageColor = currentTab.pageBackgroundColor
        {
            let baseColor = Color(nsColor: pageColor)
            return adjustColorBrightness(
                baseColor,
                factor: pageColor.isPerceivedDark ? 1.2 : 0.85
            )
        }
        // Fallback to system separator color
        return Color(nsColor: .separatorColor)
    }

    // Helper to adjust color brightness
    private func adjustColorBrightness(_ color: Color, factor: CGFloat) -> Color
    {
        #if canImport(AppKit)
            guard let nsColor = NSColor(color).usingColorSpace(.sRGB) else {
                return color
            }
            var r: CGFloat = 0
            var g: CGFloat = 0
            var b: CGFloat = 0
            var a: CGFloat = 0
            nsColor.getRed(&r, green: &g, blue: &b, alpha: &a)

            // Clamp values between 0 and 1
            r = min(1.0, max(0.0, r * factor))
            g = min(1.0, max(0.0, g * factor))
            b = min(1.0, max(0.0, b * factor))

            return Color(
                nsColor: NSColor(srgbRed: r, green: g, blue: b, alpha: a)
            )
        #else
            return color
        #endif
    }
}

struct ChatButton: View {
    @EnvironmentObject var browserManager: BrowserManager
    @Environment(BrowserWindowState.self) private var windowState
    @State private var isHovered: Bool = false

    var body: some View {
        Button {
            browserManager.toggleAISidebar(for: windowState)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "message.fill")
                Text("Chat")
            }
            .font(NookDesign.Font.body)
            .foregroundStyle(.primary)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(backgroundColor)
            .clipShape(
                NookDesign.Radius.shape(NookDesign.Radius.sm)
            )
            .contentShape(
                NookDesign.Radius.shape(NookDesign.Radius.sm)
            )
        }
        .buttonStyle(.plain)
        .onHoverTracking { state in
            isHovered = state
        }

    }
    
    private var backgroundColor: Color {
        let isDark = browserManager.tabs.selectedSession(in: windowState)?.topBarBackgroundColor?.isPerceivedDark == true
        if isHovered {
            return isDark ? .white.opacity(0.15) : .black.opacity(0.1)
        } else {
            return isDark ? .white.opacity(0.1) : .black.opacity(0.05)
        }
    }

}
