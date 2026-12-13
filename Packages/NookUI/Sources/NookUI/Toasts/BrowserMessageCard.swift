// Licensed under GPL-3.0. See LICENSE.

import AppKit
import NookDesign
import SwiftUI

public struct BrowserMessageCard: View {
    public enum ActionPosition: Hashable { case secondary, primary }

    public struct Action {
        let title: LocalizedStringKey
        let perform: @MainActor () -> Void

        public init(_ title: LocalizedStringKey, perform: @escaping @MainActor () -> Void) {
            self.title = title
            self.perform = perform
        }

        @MainActor public func callAsFunction() { perform() }
    }

    private let title: Text
    private let detail: Text?
    private let icon: String?
    private let secondary: Action?
    private let primary: Action?
    private let accent: Color
    private let fillsWidth: Bool
    private let keyboardAction: ActionPosition?
    @AccessibilityFocusState private var accessibleAction: ActionPosition?

    public init(title: Text, detail: Text? = nil, icon: String? = nil, accent: Color = .accentColor,
                secondary: Action? = nil, primary: Action? = nil, fillsWidth: Bool = false,
                keyboardAction: ActionPosition? = nil) {
        self.title = title
        self.detail = detail
        self.icon = icon
        self.accent = accent
        self.secondary = secondary
        self.primary = primary
        self.fillsWidth = fillsWidth
        self.keyboardAction = keyboardAction
    }

    public var body: some View {
        Group {
            if secondary == nil && primary == nil {
                copy
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: NookDesign.Spacing.md) {
                        copy
                        actions
                    }
                    .fixedSize(horizontal: true, vertical: false)

                    VStack(alignment: .leading, spacing: NookDesign.Spacing.sm) {
                        copy
                        actions.frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(NookDesign.Spacing.sm)
        .frame(maxWidth: fillsWidth ? .infinity : nil, alignment: .leading)
        .nookFloatingSurface(in: NookDesign.Radius.shape(NookDesign.Radius.md))
        .accessibilityElement(children: .contain)
        .onChange(of: keyboardAction, initial: true) { _, action in accessibleAction = action }
    }

    private var copy: some View {
        HStack(alignment: detail == nil ? .center : .top, spacing: NookDesign.Spacing.sm) {
            if let icon {
                Image(systemName: icon)
                    .font(NookDesign.Font.secondary)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            BrowserMessageTypography(title: title, detail: detail)
        }
        .padding(.horizontal, NookDesign.Spacing.xxs)
    }

    private var actions: some View {
        HStack(spacing: NookDesign.Spacing.xs) {
            if let secondary {
                Button(secondary.title) { secondary.perform() }
                    .buttonStyle(BrowserMessageActionStyle(variant: .secondary, accent: accent,
                                                          keyboardFocused: keyboardAction == .secondary))
                    .accessibilityFocused($accessibleAction, equals: .secondary)
            }
            if let primary {
                Button(primary.title) { primary.perform() }
                    .buttonStyle(BrowserMessageActionStyle(variant: .primary, accent: accent,
                                                          keyboardFocused: keyboardAction == .primary))
                    .accessibilityFocused($accessibleAction, equals: .primary)
            }
        }
    }
}

public struct BrowserMessageTypography: View {
    let title: Text
    let detail: Text?
    let isDialog: Bool

    public init(title: Text, detail: Text? = nil, isDialog: Bool = false) {
        self.title = title
        self.detail = detail
        self.isDialog = isDialog
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: NookDesign.Spacing.xxs) {
            title
                .font(isDialog ? NookDesign.Font.heading : NookDesign.Font.label)
                .foregroundStyle(.primary)
                .accessibilityAddTraits(.isHeader)
            if let detail {
                detail
                    .font(isDialog ? NookDesign.Font.bodyRegular : NookDesign.Font.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.leading)
    }
}

public struct BrowserMessageActionStyle: ButtonStyle {
    public enum Variant { case primary, secondary, danger }

    let variant: Variant
    let accent: Color
    let minimumHeight: CGFloat
    let keyboardFocused: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    public init(variant: Variant, accent: Color, minimumHeight: CGFloat = NookDesign.Size.navRow,
                keyboardFocused: Bool = false) {
        self.variant = variant
        self.accent = accent
        self.minimumHeight = minimumHeight
        self.keyboardFocused = keyboardFocused
    }

    public func makeBody(configuration: Configuration) -> some View {
        let shape = NookDesign.Radius.shape(NookDesign.Radius.sm)
        configuration.label
            .font(NookDesign.Font.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, NookDesign.Spacing.md)
            .padding(.vertical, NookDesign.Spacing.xs)
            .frame(minHeight: minimumHeight)
            .foregroundStyle(foreground)
            .background(shape.fill(background))
            .overlay {
                shape.fill(.primary.opacity(isEnabled && (hovered || configuration.isPressed) ? 0.1 : 0))
            }
            .overlay {
                if isFocused || keyboardFocused {
                    shape.strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 2)
                }
            }
            .contentShape(shape)
            .opacity(isEnabled ? 1 : 0.45)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .animation(reduceMotion ? nil : NookDesign.Motion.quick, value: configuration.isPressed)
            .onHover { hovered = $0 }
    }

    private var background: Color {
        switch variant {
        case .primary: accent
        case .secondary: NookDesign.Surface.fill
        case .danger: NookDesign.Surface.danger
        }
    }

    private var foreground: Color {
        switch variant {
        case .secondary: return .primary
        case .danger: return .white
        case .primary:
            guard let rgb = NSColor(accent).usingColorSpace(.sRGB) else { return .primary }
            func linear(_ channel: CGFloat) -> CGFloat {
                channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
            }
            let luminance = 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
            return luminance > 0.179 ? .black : .white
        }
    }
}
