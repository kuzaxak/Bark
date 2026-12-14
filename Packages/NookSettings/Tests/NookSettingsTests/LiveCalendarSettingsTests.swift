// Licensed under GPL-3.0. See LICENSE.

import Foundation
import Testing
@testable import NookSettings

@MainActor
struct LiveCalendarSettingsTests {
    @Test(arguments: [true, false])
    func migrationPreservesLegacyChoiceAndLaterEdits(favoriteMeetingsAndMail: Bool) throws {
        let suite = "LiveCalendarSettingsTests-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(favoriteMeetingsAndMail, forKey: "settings.favoriteMeetingsAndMail")

        let settings = NookSettingsService(userDefaults: defaults)
        settings.migrateLiveCalendar(macOSAuthorized: true)
        #expect(settings.liveCalendar.macOSConnected)
        #expect(settings.liveCalendar.enabled == favoriteMeetingsAndMail)
        #expect(settings.liveCalendar.macOSCalendarIDs == nil)
        #expect(settings.liveCalendar.lead == .five)
        #expect(!settings.groupLiveCalendarEvents)

        settings.liveCalendar.enabled = true
        #expect(!settings.groupLiveCalendarEvents)

        settings.liveCalendar.lead = .ten
        settings.liveCalendar.macOSCalendarIDs = []
        settings.groupLiveCalendarEvents = true
        let reopened = NookSettingsService(userDefaults: defaults)
        reopened.migrateLiveCalendar(macOSAuthorized: false)
        #expect(reopened.liveCalendar == settings.liveCalendar)
        #expect(reopened.liveCalendar.macOSCalendarIDs == [])
        #expect(reopened.favoriteMeetingsAndMail == favoriteMeetingsAndMail)
        #expect(reopened.groupLiveCalendarEvents)
    }
}
