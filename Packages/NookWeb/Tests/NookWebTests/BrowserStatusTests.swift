// Licensed under GPL-3.0. See LICENSE.
import Testing
@testable import NookWeb

@MainActor
struct BrowserStatusTests {
    @Test func expiryBelongsToTheMessageAndItsWindow() async throws {
        let first = BrowserWindowState()
        let second = BrowserWindowState()

        first.showBrowserStatus("First arrival", lifetime: .zero)
        let oldID = first.browserStatus?.id
        first.showBrowserStatus("Second arrival", lifetime: .seconds(10))
        let currentID = try #require(first.browserStatus?.id)
        #expect(currentID != oldID)

        second.showBrowserStatus("Another window", lifetime: .zero)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while second.browserStatus != nil, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }

        #expect(second.browserStatus == nil)
        #expect(first.browserStatus?.id == currentID)
    }
}
