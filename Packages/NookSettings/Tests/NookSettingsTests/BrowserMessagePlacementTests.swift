// Licensed under GPL-3.0. See LICENSE.
import Foundation
import Testing
@testable import NookSettings

@MainActor
struct BrowserMessagePlacementTests {
    @Test func defaultsAndRoundTripsEachPlacement() throws {
        let suite = "BrowserMessagePlacementTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        func settings() -> NookSettingsService {
            NookSettingsService(kagiTokenStore: CountingKagiTokenStore(), userDefaults: defaults)
        }

        #expect(settings().browserMessagePlacement == .belowAddress)
        for placement in BrowserMessagePlacement.allCases {
            settings().browserMessagePlacement = placement
            #expect(settings().browserMessagePlacement == placement)
        }

        defaults.set("unknown-placement", forKey: "settings.browserMessagePlacement")
        #expect(settings().browserMessagePlacement == .belowAddress)
    }
}
