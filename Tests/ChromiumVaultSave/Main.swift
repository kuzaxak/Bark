#if BARK_CATALOG_FRAMEWORK
@testable import NookNativeShell
#endif
import AppKit
import NookWeb

@main @MainActor
struct SavePresenterCheck {
    static func main() {
        _ = NSApplication.shared
        let manager = AutofillManager(), view = NSView(), other = NSView()
        func testWindow(_ content: NSView) -> NSWindow {
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 300),
                                  styleMask: .borderless, backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = content
            return window
        }
        let window = testWindow(view), otherWindow = testWindow(other)
        defer { window.close() }

        func document() -> PageSession.BrowserMessageOrigin {
            PageSession(itemID: UUID(), url: URL(string: "https://synthetic.invalid/")!,
                        title: "Test", isPrivate: false, controller: nil).browserMessageOrigin
        }
        let page = document()
        var first: [Bool] = [], second: [Bool] = [], parallel: [Bool] = []
        manager.offerNativeLogin(.create, host: "synthetic.invalid", username: "one", origin: page, in: view) { first.append($0) }
        let old = manager.saveOffer(in: window)!.id
        manager.offerNativeLogin(.create, host: "synthetic.invalid", username: "other", origin: document(), in: other) { parallel.append($0) }
        let parallelID = manager.saveOffer(in: otherWindow)!.id
        precondition(first.isEmpty && manager.saveOffer(in: window)?.id == old)
        manager.offerNativeLogin(.create, host: "synthetic.invalid", username: "two", origin: page, in: view) { second.append($0) }
        let current = manager.saveOffer(in: window)!.id
        precondition(first == [false] && current != old && parallel.isEmpty)
        manager.answerSaveOffer(true, id: old, in: window)
        manager.answerSaveOffer(true, id: parallelID, in: window)
        precondition(second.isEmpty && parallel.isEmpty)
        manager.dismissSave(in: NSView())
        precondition(manager.saveOffer(in: window)?.id == current)
        otherWindow.close()
        precondition(parallel == [false] && manager.saveOffer(in: otherWindow) == nil)
        manager.answerSaveOffer(true, id: current, in: window)
        precondition(second == [true] && manager.saveOffer(in: window) == nil)
        print("PASS native Vault presenter: independent windows, stale and wrong-window ID refusal, close cancellation, exact consent")

        var superseded: [Bool] = [], newest: [Bool] = []
        manager.offerNativeLogin(.create, host: "synthetic.invalid", username: "previous", origin: page, in: view) { accepted in
            precondition(!accepted)
            manager.offerNativeLogin(.create, host: "synthetic.invalid", username: "newest", origin: page, in: view) {
                newest.append($0)
            }
        }
        manager.offerNativeLogin(.create, host: "synthetic.invalid", username: "superseded", origin: page, in: view) {
            superseded.append($0)
        }
        precondition(superseded == [false] && manager.saveOffer(in: window)?.username == "newest")
        manager.dismissSave(in: view)
        precondition(newest == [false] && manager.saveOffer(in: window) == nil)
        print("PASS reentrant replacement preserves the newest Vault request")

        checkMessagePriority()
        var creation: [Bool] = []
        manager.confirmNativePasskeyCreation(rpId: "synthetic.invalid", userName: "synthetic", in: view) {
            creation.append($0)
        }
        precondition(creation == [false] && window.attachedSheet == nil && !window.isVisible)
        var pickerRefused = false
        manager.presentNativePicker(host: "synthetic.invalid", items: [], anchor: .zero, in: view,
                                  validateSelection: { true }) { result in
            if case .focusUnavailable = result { pickerRefused = true }
        }
        precondition(pickerRefused && !manager.ownsNativePicker(in: view))
        print("PASS actual native passkey presenter refuses an offscreen owner without creating a sheet or picker")
    }

    static func checkMessagePriority() {
        let offer = ChromiumBrowserMessage(id: UUID(), title: "Translate?", icon: "translate")
        let status = ChromiumBrowserMessage(id: UUID(), title: "Link copied", icon: "link")
        let chip = ChromiumBrowserMessageSelection(offer: offer, status: status, openedID: offer.id)
        precondition(chip.message?.id == offer.id && chip.feedback?.id == status.id)
        precondition(chip.announcement?.id == status.id)
        let staleChip = ChromiumBrowserMessageSelection(offer: offer, status: status, openedID: UUID())
        precondition(staleChip.message?.id == status.id && staleChip.feedback == nil)
        let toolbar = ChromiumBrowserMessageSelection(offer: offer, status: status, keepsOfferVisible: true)
        precondition(toolbar.message?.id == offer.id && toolbar.feedback?.id == status.id)
        print("PASS browser message priority: status preserves an open offer and the toolbar row")
    }
}
