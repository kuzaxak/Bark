// Licensed under GPL-3.0. See LICENSE.

import AppKit
import NookDesign
import NookSettings
import NookUI
import NookWeb
import SwiftUI

/// The renderable part of a live request. Feature owners keep its data, lifetime and response.
@MainActor
struct ChromiumBrowserMessage: Identifiable {
    let id: UUID
    let title: String
    var detail: String?
    let icon: String
    var secondary: BrowserMessageCard.Action?
    var primary: BrowserMessageCard.Action?

    var isActionable: Bool { secondary != nil || primary != nil }

    init(status: BrowserWindowState.BrowserStatus) {
        self.init(id: status.id, title: status.title, icon: status.icon)
    }

    init(id: UUID, title: String, detail: String? = nil, icon: String,
         secondary: BrowserMessageCard.Action? = nil, primary: BrowserMessageCard.Action? = nil) {
        self.id = id
        self.title = title
        self.detail = detail
        self.icon = icon
        self.secondary = secondary
        self.primary = primary
    }

    func card(accent: Color, fillsWidth: Bool = false, keyboardAction: BrowserMessageCard.ActionPosition? = nil) -> some View {
        BrowserMessageCard(title: Text(verbatim: title), detail: detail.map { Text(verbatim: $0) },
                           icon: icon, accent: accent, secondary: secondary, primary: primary,
                           fillsWidth: fillsWidth, keyboardAction: keyboardAction)
    }

    func announce(in window: NSWindow?) {
        guard let window, window.isKeyWindow else { return }
        NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
            .announcement: [title, detail].compactMap { $0 }.joined(separator: ". "),
            .priority: NSAccessibilityPriorityLevel.medium.rawValue
        ])
    }

    static func forDocument(_ page: PageSession, autofill: AutofillManager?, window: NSWindow?,
                            canAnswer: @escaping @MainActor () -> Bool) -> Self? {
        guard page.canAnswerBrowserDocumentMessage else { return nil }
        let origin = page.browserMessageOrigin
        func isCurrent() -> Bool {
            canAnswer() && page.canAnswerBrowserDocumentMessage && page.browserMessageOrigin == origin
        }

        if let window, let offer = autofill?.saveOffer(in: window), offer.origin == origin,
           let view = offer.view, view.window === window, !view.isHiddenOrHasHiddenAncestor {
            let title: String
            let accept: LocalizedStringKey
            switch offer.action {
            case .create: title = String(localized: "Save password to Pawl Vault?"); accept = "Save"
            case .update: title = String(localized: "Update password in Pawl Vault?"); accept = "Update"
            case .manageNew: title = String(localized: "Open Pawl Vault to save this login"); accept = "Open Pawl Vault"
            case .manageExisting: title = String(localized: "Review this login in Pawl Vault"); accept = "Open Pawl Vault"
            }
            let offerID = offer.id
            let answer: @MainActor (Bool) -> Void = { [weak autofill, weak window] save in
                guard isCurrent(), let window, let autofill,
                      let current = autofill.saveOffer(in: window), current.id == offerID,
                      let view = current.view, view.window === window,
                      !view.isHiddenOrHasHiddenAncestor else { return }
                autofill.answerSaveOffer(save, id: offerID, in: window)
            }
            return Self(id: offerID, title: title, detail: String(localized: "\(offer.username) on \(offer.host)"), icon: "key",
                        secondary: .init("Not Now") { answer(false) }, primary: .init(accept) { answer(true) })
        }

        if let title = page.nativeVaultNotice, let identity = page.nativeVaultNoticeIdentity, page.ownsBrowserMessage(identity) {
            return Self(id: identity.id, title: title, icon: "key", secondary: .init("Dismiss") {
                guard isCurrent(), page.nativeVaultNoticeIdentity == identity, page.ownsBrowserMessage(identity) else { return }
                page.nativeVaultNotice = nil
            })
        }

        if let language = page.translationOffer, let identity = page.translationOfferIdentity,
           page.ownsBrowserMessage(identity), !page.isTranslated {
            let code = language.languageCode?.identifier ?? language.minimalIdentifier
            let name = Locale.current.localizedString(forLanguageCode: code) ?? code
            return Self(id: identity.id, title: String(localized: "Translate from \(name)?"), icon: "translate",
                        secondary: .init("Not Now") {
                            if isCurrent() { page.answerTranslationOffer(identity.id, translate: false) }
                        }, primary: .init("Translate") {
                            if isCurrent() { page.answerTranslationOffer(identity.id, translate: true) }
                        })
        }

        if let notice = page.translationNotice, let identity = page.translationNoticeIdentity,
           page.ownsBrowserMessage(identity), page.isTranslated {
            return Self(id: identity.id, title: notice.message, icon: "translate",
                        secondary: .init("Show Original") {
                            guard isCurrent(), page.translationNoticeIdentity == identity, page.ownsBrowserMessage(identity) else { return }
                            page.showOriginal()
                        }, primary: .init("OK") {
                            guard isCurrent(), page.translationNoticeIdentity == identity, page.ownsBrowserMessage(identity) else { return }
                            page.dismissTranslationNotice()
                        })
        }
        return nil
    }
}

@MainActor
struct ChromiumBrowserMessageSelection {
    let message: ChromiumBrowserMessage?
    let feedback: ChromiumBrowserMessage?

    init(offer: ChromiumBrowserMessage?, status: ChromiumBrowserMessage?, openedID: UUID? = nil,
         keepsOfferVisible: Bool = false) {
        if let offer, keepsOfferVisible || offer.id == openedID {
            message = offer
            feedback = status
        } else {
            message = status ?? offer
            feedback = nil
        }
    }

    var announcement: ChromiumBrowserMessage? { feedback ?? message }
}

@MainActor
struct ChromiumAddressMessage {
    let placement: BrowserMessagePlacement
    let message: ChromiumBrowserMessage
    let feedback: ChromiumBrowserMessage?
    let accent: Color
    let colorScheme: ColorScheme
    let openedID: Binding<UUID?>
    let window: () -> NSWindow?
    let restorePageFocus: () -> Void

    var passiveMessage: ChromiumBrowserMessage? { message.isActionable ? feedback : message }

    @ViewBuilder func row(fillsWidth: Bool = true) -> some View {
        if placement == .belowAddress {
            message.card(accent: accent, fillsWidth: fillsWidth)
                .environment(\.colorScheme, colorScheme)
                .frame(maxWidth: fillsWidth ? .infinity : NookDesign.Size.browserMessageMaxWidth, alignment: .leading)
        }
    }
}

extension EnvironmentValues {
    @Entry var chromiumAddressMessage: ChromiumAddressMessage? = nil
}

/// The popover is present only while its exact actionable message is current.
struct ChromiumAddressMessageChip: View {
    let presentation: ChromiumAddressMessage
    @State private var selectedAction: BrowserMessageCard.ActionPosition?
    @State private var keys = ChromiumMessagePopoverKeys()
    @FocusState private var chipFocused: Bool

    private var message: ChromiumBrowserMessage { presentation.message }
    private var isOpen: Binding<Bool> {
        Binding(get: { presentation.openedID.wrappedValue == message.id },
                set: { if !$0 { close(id: message.id) } })
    }

    var body: some View {
        HStack(spacing: NookDesign.Spacing.xs) {
            if message.isActionable { actionChip }
            if let feedback = presentation.passiveMessage { feedbackChip(feedback) }
        }
    }

    private var actionChip: some View {
        Button(action: open) {
            Image(systemName: message.icon)
                .frame(minWidth: NookDesign.Size.addressButton)
        }
        .buttonStyle(BrowserMessageActionStyle(variant: .secondary, accent: presentation.accent))
        .help(message.title)
        .accessibilityLabel(Text(verbatim: message.title))
        .accessibilityValue(isOpen.wrappedValue ? Text("Expanded") : Text("Collapsed"))
        .focusable()
        .focused($chipFocused)
        .popover(isPresented: isOpen, arrowEdge: .bottom) {
            message.card(accent: presentation.accent, keyboardAction: selectedAction)
                .id(message.id)
                .frame(maxWidth: NookDesign.Size.browserMessageMaxWidth)
                .environment(\.colorScheme, presentation.colorScheme)
        }
        .onChange(of: message.id) { previous, _ in close(id: previous) }
        .onDisappear { close(id: message.id) }
    }

    private func feedbackChip(_ feedback: ChromiumBrowserMessage) -> some View {
        Text(verbatim: feedback.title)
            .font(NookDesign.Font.captionStrong)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, NookDesign.Spacing.sm)
            .frame(minHeight: NookDesign.Size.navRow)
            .frame(maxWidth: 112)
            .nookControlSurface(in: NookDesign.Radius.shape(NookDesign.Radius.sm))
            .layoutPriority(1)
            .help(feedback.title)
    }

    private func open() {
        guard let window = presentation.window(), message.isActionable else { return }
        let current = message
        let openID = presentation.openedID
        let selection = $selectedAction
        let restorePageFocus = presentation.restorePageFocus
        selectedAction = current.secondary == nil ? .primary : .secondary
        openID.wrappedValue = current.id
        keys.take(in: window) { [weak keys] event in
            guard openID.wrappedValue == current.id,
                  event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
                return event
            }
            @MainActor func finish() {
                openID.wrappedValue = nil
                selection.wrappedValue = nil
                keys?.giveBack(orFocusPage: restorePageFocus)
            }
            switch event.keyCode {
            case 53:
                finish()
            case 48:
                if current.secondary != nil, current.primary != nil {
                    selection.wrappedValue = selection.wrappedValue == .secondary ? .primary : .secondary
                }
            case 36, 49, 76:
                let action = selection.wrappedValue == .secondary ? current.secondary : current.primary
                finish()
                if let action { action() }
            default:
                return event
            }
            return nil
        }
    }

    private func close(id: UUID) {
        guard presentation.openedID.wrappedValue == id else { return }
        presentation.openedID.wrappedValue = nil
        selectedAction = nil
        keys.giveBack(orFocusPage: presentation.restorePageFocus)
    }
}

/// A SwiftUI popover with buttons can remain non-key on macOS. While it is open, route just
/// navigation and activation keys from its owning window and restore that window's responder.
@MainActor
private final class ChromiumMessagePopoverKeys {
    private weak var owner: NSWindow?
    private weak var previous: NSResponder?
    private var monitor: Any?

    func take(in window: NSWindow, handle: @escaping @MainActor (NSEvent) -> NSEvent?) {
        giveBack()
        owner = window
        let responder = window.firstResponder
        previous = (responder as? NSTextView).flatMap { $0.isFieldEditor ? $0.delegate as? NSResponder : nil } ?? responder
        window.makeFirstResponder(nil)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak window] event in
            MainActor.assumeIsolated {
                guard let window, event.window === window || event.window?.parent === window else { return event }
                return handle(event)
            }
        }
    }

    func giveBack(orFocusPage focusPage: () -> Void = {}) {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        defer { owner = nil; previous = nil }
        guard let owner, owner.firstResponder === owner else { return }
        if let previous = previous as? NSView, previous.window === owner,
           !previous.isHiddenOrHasHiddenAncestor, owner.makeFirstResponder(previous) { return }
        focusPage()
    }

    isolated deinit { giveBack() }
}

func chromiumBrowserMessageAccent(hex: String?, isPrivate: Bool) -> Color {
    Color(hex: isPrivate ? "#8E8E93" : (hex ?? SpaceAccent.defaultHex))
}

@MainActor
func chromiumWindowCanAnswerBrowserMessage(_ window: NSWindow?) -> Bool {
    guard let window, window.attachedSheet == nil, let key = NSApp.keyWindow else { return false }
    return key === window || key.parent === window
}
