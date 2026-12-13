// Licensed under GPL-3.0. See LICENSE.
//
//  DialogManager.swift
//  Nook
//
//  Created by Maciek Bagiński on 04/08/2025.
//

import Observation
import NookSettings
import AppKit
import SwiftUI
import NookDesign
import NookUI

@MainActor
@Observable
class DialogManager {
    var isVisible: Bool = false
    var activeDialog: AnyView?
    /// False while the shown dialog has to stay up, so a click on the scrim leaves it.
    var closesOnScrimTap = true

    private var tabKeyMonitor: Any?

    isolated deinit {
        if let monitor = tabKeyMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    // MARK: - Presentation

    func showDialog<Content: View>(_ dialog: Content) {
        activeDialog = AnyView(dialog)
        closesOnScrimTap = true
        isVisible = true
        installTabKeyMonitor()
    }

    func showDialog<Content: View>(@ViewBuilder builder: () -> Content) {
        showDialog(builder())
    }

    func closeDialog() {
        guard isVisible else {
            activeDialog = nil
            return
        }

        isVisible = false
        removeTabKeyMonitor()
        // A dialog shown during the fade (a second extension prompt) must not be cleared with it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard self?.isVisible == false else { return }
            self?.activeDialog = nil
        }
    }

    // MARK: - Tab Key Blocking

    private func installTabKeyMonitor() {
        guard tabKeyMonitor == nil else { return }
        tabKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 48 {
                // Allow Tab navigation inside text editors (e.g. multi-field dialogs & Settings).
                if let responder = event.window?.firstResponder,
                   responder is NSTextView || responder is NSTextField {
                    return event
                }
                NSSound.beep()
                return nil
            }
            return event
        }
    }

    private func removeTabKeyMonitor() {
        if let monitor = tabKeyMonitor {
            NSEvent.removeMonitor(monitor)
            tabKeyMonitor = nil
        }
    }

    // MARK: - Convenience Dialogs

    func showQuitDialog(
        onAlwaysQuit: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        showDialog {
            StandardDialog(
                header: {
                    EmptyView()
                },
                content: {
                    VStack(alignment: .leading, spacing: 20) {
                        Image(nsImage: NSApp.applicationIconImage)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 50, height: 50)
                            .nookElevation(.raised)
                            .accessibilityHidden(true)
                        Text("Quit \(ProductDisplayName.current)?")
                            .font(NookDesign.Font.heading)
                            .foregroundStyle(AppColors.textPrimary)
                        Text("You may lose unsaved work in your tabs.")
                            .font(NookDesign.Font.label)
                            .foregroundStyle(AppColors.textSecondary)
                    }
                    .padding(10)
                },
                footer: {
                    DialogFooter(
                        leftButton: DialogButton(
                            text: "Always Quit",
                            variant: .secondary,
                            action: onAlwaysQuit
                        ),
                        rightButtons: [
                            DialogButton(
                                text: "Cancel",
                                customIcon: AnyView(KeycapLabel("esc")),
                                variant: .secondary,
                                keyboardShortcut: .escape,
                                action: closeDialog
                            ),
                            DialogButton(
                                text: "Quit",
                                iconName: "return",
                                variant: .primary,
                                keyboardShortcut: .return,
                                action: onQuit
                            ),
                        ]
                    )
                }
            )
        }
    }
}

protocol DialogPresentable: View {
    associatedtype DialogContent: View

    @ViewBuilder func dialogHeader() -> DialogHeader
    @ViewBuilder func dialogContent() -> DialogContent
    @ViewBuilder func dialogFooter() -> DialogFooter
    @ViewBuilder func dialogChrome(
        header: DialogHeader,
        content: DialogContent,
        footer: DialogFooter
    ) -> AnyView
}

extension DialogPresentable {
    @ViewBuilder
    func dialogChrome(
        header: DialogHeader,
        content: DialogContent,
        footer: DialogFooter
    ) -> AnyView {
        AnyView(
            StandardDialog(
                header: { header },
                content: { content },
                footer: { footer }
            )
        )
    }

    var body: some View {
        let header = dialogHeader()
        let content = dialogContent()
        let footer = dialogFooter()
        return dialogChrome(header: header, content: content, footer: footer)
    }
}

// MARK: - Dialog Surfaces

struct DialogCard<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .padding(NookDesign.Spacing.xl)
            .frame(maxWidth: NookDesign.Size.dialogMaxWidth, alignment: .leading)
            .nookFloatingSurface(in: NookDesign.Radius.shape(NookDesign.Radius.xl))
    }
}

struct StandardDialog<Header: View, Content: View, Footer: View>: View {
    private let header: AnyView?
    private let content: Content
    private let footer: AnyView?
    private let sectionSpacing: CGFloat

    init(
        spacing: CGFloat = 32,
        @ViewBuilder header: () -> Header,
        @ViewBuilder content: () -> Content,
        @ViewBuilder footer: () -> Footer
    ) {
        let headerView = header()
        self.header = Header.self == EmptyView.self ? nil : AnyView(headerView)
        self.content = content()
        let footerView = footer()
        self.footer = Footer.self == EmptyView.self ? nil : AnyView(footerView)
        self.sectionSpacing = spacing
    }

    var body: some View {
        DialogCard {
            VStack(alignment: .leading, spacing: 25) {
                if let header {

                    header
                }

                content

                if let footer {
                    VStack(alignment: .leading, spacing: 15) {
                        //                        Divider()
                        footer
                    }
                }

            }
        }
    }

}

struct DialogHeader: View {
    @Environment(\.chromiumDialogAccent) private var owningAccent
    @EnvironmentObject var gradientColorManager: GradientColorManager
    let icon: String
    let title: String
    let subtitle: String?

    init(icon: String, title: String, subtitle: String? = nil) {
        self.icon = icon
        self.title = title
        self.subtitle = subtitle
    }
    var body: some View {
        let accent = owningAccent ?? gradientColorManager.accentColor
        HStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(accent.opacity(0.1))
                    .frame(width: 48, height: 48)

                Image(systemName: icon)
                    .font(NookDesign.Font.titleLarge)
                    .foregroundStyle(accent).frame(
                        width: 48,
                        height: 48
                    )
            }

            BrowserMessageTypography(title: Text(verbatim: title), detail: subtitle.map { Text(verbatim: $0) },
                                     isDialog: true)
        }
        .padding(.top, 8)
    }
}

struct DialogFooter: View {
    @Environment(\.chromiumDialogAccent) private var owningAccent
    @EnvironmentObject var gradientColorManager: GradientColorManager
    let leftButton: DialogButton?
    let rightButtons: [DialogButton]

    init(leftButton: DialogButton? = nil, rightButtons: [DialogButton]) {
        self.leftButton = leftButton
        self.rightButtons = rightButtons
    }

    var body: some View {
        HStack {
            if let leftButton { control(leftButton) }
            Spacer()
            HStack(spacing: NookDesign.Spacing.md) {
                ForEach(rightButtons.indices, id: \.self) { index in
                    control(rightButtons[index])
                }
            }
        }
    }

    private func control(_ button: DialogButton) -> some View {
        Button(action: button.action) {
            HStack(spacing: NookDesign.Spacing.md) {
                Text(button.text)
                button.resolvedIcon?.accessibilityHidden(true)
            }
        }
        .buttonStyle(BrowserMessageActionStyle(variant: button.variant,
            accent: owningAccent ?? gradientColorManager.accentColor, minimumHeight: NookDesign.Size.chromeControl))
        .disabled(!button.isEnabled)
        .modifier(OptionalKeyboardShortcut(shortcut: button.keyboardShortcut))
    }
}

struct DialogButton {
    let text: String
    let iconName: String?
    let customIcon: AnyView?
    let variant: BrowserMessageActionStyle.Variant
    let action: () -> Void
    let keyboardShortcut: KeyEquivalent?
    let shadowStyle: NookButtonStyle.ShadowStyle
    let isEnabled: Bool

    /// The resolved icon view: customIcon takes priority, then iconName as SF Symbol
    var resolvedIcon: AnyView? {
        if let customIcon { return customIcon }
        return iconName.map { AnyView(Image(systemName: $0)) }
    }

    init(
        text: String,
        iconName: String? = nil,
        customIcon: AnyView? = nil,
        variant: BrowserMessageActionStyle.Variant = .secondary,
        keyboardShortcut: KeyEquivalent? = nil,
        shadowStyle: NookButtonStyle.ShadowStyle = .subtle,
        isEnabled: Bool = true,
        action: @escaping () -> Void
    ) {
        self.text = text
        self.iconName = iconName
        self.customIcon = customIcon
        self.variant = variant
        self.action = action
        self.keyboardShortcut = keyboardShortcut
        self.shadowStyle = shadowStyle
        self.isEnabled = isEnabled
    }
}

struct OptionalKeyboardShortcut: ViewModifier {
    let shortcut: KeyEquivalent?

    func body(content: Content) -> some View {
        if let shortcut = shortcut {
            content.keyboardShortcut(shortcut, modifiers: [])
        } else {
            content
        }
    }
}

/// A small rounded badge for displaying keyboard shortcut hints (e.g. "esc", "tab")
struct KeycapLabel: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text.uppercased())
            .font(NookDesign.Font.caption)
            .fontDesign(.rounded)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(NookDesign.Surface.fill)
            .clipShape(NookDesign.Radius.shape(NookDesign.Radius.xs))
    }
}

extension EnvironmentValues {
    @Entry var chromiumDialogAccent: Color? = nil
}
