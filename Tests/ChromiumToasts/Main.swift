// Licensed under GPL-3.0. See LICENSE.
// Measure the shared browser message at the widths offered by its native hosts.
import AppKit
import SwiftUI

@main @MainActor enum Check {
    static func size(_ card: BrowserMessageCard, width: CGFloat) -> CGSize {
        NSHostingController(rootView: card).sizeThatFits(in: CGSize(width: width, height: 10_000))
    }

    static func main() {
        let sidebar: CGFloat = 208
        let status = BrowserMessageCard(title: Text("Link copied"), icon: "link")
        let long = BrowserMessageCard(title: Text("Developer Mode isn’t available in private windows"), icon: "info.circle")
        let shortSize = size(status, width: sidebar)
        let narrowSize = size(long, width: sidebar)
        let wideSize = size(long, width: 900)
        precondition(shortSize.width < sidebar, "A short status fits to its text: \(shortSize)")
        precondition(narrowSize.width <= sidebar && narrowSize.height > wideSize.height, "Long text wraps: \(narrowSize)")

        let offer = BrowserMessageCard(title: Text("Translate from French?"), icon: "translate",
                                      secondary: .init("Not Now") {}, primary: .init("Translate") {})
        let narrowOffer = size(offer, width: sidebar)
        let wideOffer = size(offer, width: 900)
        precondition(narrowOffer.width <= sidebar && narrowOffer.height >= wideOffer.height + 12,
                     "The actions share a separate row at sidebar width: \(narrowOffer), \(wideOffer)")
        precondition(narrowOffer.height < 72, "The English actions fit without wrapping: \(narrowOffer)")

        let localized = BrowserMessageCard(title: Text("Seite übersetzen?"), icon: "translate",
                                          secondary: .init("Dieses Mal nicht übersetzen") {},
                                          primary: .init("In meine Sprache übersetzen") {})
        let localizedSize = size(localized, width: sidebar)
        precondition(localizedSize.width <= sidebar && localizedSize.height > narrowOffer.height,
                     "Long labels wrap inside the card: \(localizedSize)")
        print("Browser messages fit their text, move actions together below the title, and wrap long labels")
    }
}
