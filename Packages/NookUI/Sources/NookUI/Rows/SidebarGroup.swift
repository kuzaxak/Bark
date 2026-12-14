// Licensed under GPL-3.0. See LICENSE.

import NookDesign
import SwiftUI

/// A labeled surface for related sidebar rows. The content keeps its identity
/// when the frame is hidden.
public struct SidebarGroup<Content: View>: View {
    private let title: LocalizedStringKey
    private let systemImage: String
    private let isGrouped: Bool
    private let content: Content

    public init(_ title: LocalizedStringKey, systemImage: String, isGrouped: Bool = true,
                @ViewBuilder content: () -> Content) {
        self.title = title
        self.systemImage = systemImage
        self.isGrouped = isGrouped
        self.content = content()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if isGrouped {
                Label(title, systemImage: systemImage)
                    .font(NookDesign.Font.captionStrong)
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, NookDesign.Tab.horizontalPadding)
                    .frame(height: NookDesign.Size.addressButton)
            }

            content
                .padding(.horizontal, isGrouped ? NookDesign.Spacing.xs : 0)
                .padding(.bottom, isGrouped ? NookDesign.Spacing.xs : 0)
        }
        .background {
            if isGrouped {
                NookDesign.Radius.shape(NookDesign.Radius.lg).fill(NookDesign.Surface.fill)
            }
        }
        .overlay {
            if isGrouped {
                NookDesign.Radius.shape(NookDesign.Radius.lg)
                    .strokeBorder(.primary.opacity(0.10), lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
    }
}
