// Licensed under GPL-3.0. See LICENSE.

import Foundation
import NookWeb

@main
struct GoogleCalendarCheck {
    @MainActor
    static func main() async throws {
        try checkNormalization()
        try await GoogleCalendarSyncCheck.run()
    }

    private static func checkNormalization() throws {
        let primary = try load(GoogleCalendarListEntry.self, #"{"id":"primary-id","summary":"Test","primary":true,"accessRole":"owner"}"#)
        let delegated = try load(GoogleCalendarListEntry.self, #"{"id":"delegated-id","summary":"Test","primary":false,"accessRole":"writer"}"#)
        let reader = try load(GoogleCalendarListEntry.self, #"{"id":"primary-id","summary":"Test","primary":true,"accessRole":"reader"}"#)
        let credential = GoogleCalendarCredential(subject: "account-opaque-id", email: "guest@example.test",
                                                  canRespond: true, refreshToken: "fixture")
        let replacement = GoogleCalendarCredential(subject: credential.subject, email: credential.email,
                                                   canRespond: credential.canRespond, refreshToken: credential.refreshToken)
        precondition(credential != replacement, "A new OAuth authorization must have its own identity")
        let legacy = try load(GoogleCalendarCredential.self,
                              #"{"subject":"account-opaque-id","canRespond":false,"refreshToken":"fixture"}"#)
        precondition(legacy.revision == nil)
        let instanceJSON = """
        {
          "id": "series_20261212T100000Z",
          "iCalUID": "fixture@example.test",
          "etag": "fixture-etag",
          "recurringEventId": "series",
          "originalStartTime": {"dateTime":"2026-12-12T10:00:00Z"},
          "start": {"dateTime":"2026-12-12T12:05:00.500+02:00"},
          "end": {"dateTime":"2026-12-12T12:35:00+02:00"},
          "htmlLink": "https://calendar.google.com/calendar/event?eid=fixture",
          "hangoutLink": "https://meet.google.com/abc-defg-hij",
          "source": {"url":"https://whereby.com/reference-room"},
          "organizer": {"email":"owner@example.test"},
          "attendees": [
            {"email":"guest@example.test","self":true,"responseStatus":"tentative"},
            {"email":"other@example.test","responseStatus":"accepted"}
          ],
          "conferenceData":{
            "entryPoints":[
              {"entryPointType":"phone","uri":"tel:+1234"},
              {"entryPointType":"video","uri":"https://zoom.us/j/234?pwd=AbC"}
            ]
          },
          "attachments":[
            {"title":"Agenda","fileUrl":"https://drive.google.com/open?id=fixture"},
            {"title":"Unexpected","fileUrl":"file:///tmp/fixture"}
          ]
        }
        """
        let event = try load(GoogleCalendarEvent.self, instanceJSON)
        guard let meeting = event.meeting(calendar: primary, credential: credential) else {
            fatalError("Timed invitation should be visible")
        }
        precondition(meeting.response == .tentative)
        precondition(meeting.conferenceURL?.absoluteString == "https://zoom.us/j/234?pwd=AbC")
        precondition(meeting.alternateConferenceURLs.map(\.absoluteString) == [
            "https://meet.google.com/abc-defg-hij", "https://whereby.com/reference-room"
        ])
        precondition(meeting.attachments.map(\.title) == ["Agenda"])
        precondition(meeting.occurrence?.uid == "fixture@example.test")
        precondition(meeting.start.timeIntervalSince(meeting.occurrence!.originalStart!) == 300.5)
        precondition(event.attendee(in: delegated, credential: credential) == nil)
        precondition(event.attendee(in: reader, credential: credential) == nil)

        let readOnly = GoogleCalendarCredential(subject: credential.subject, email: credential.email,
                                                canRespond: false, refreshToken: "fixture")
        precondition(event.attendee(in: primary, credential: readOnly) == nil)
        let otherAccount = GoogleCalendarCredential(subject: "other", email: "other@example.test",
                                                     canRespond: true, refreshToken: "fixture")
        precondition(event.attendee(in: primary, credential: otherAccount) == nil)
        let declined = try load(GoogleCalendarEvent.self, instanceJSON.replacingOccurrences(of: "tentative", with: "declined"))
        precondition(declined.meeting(calendar: primary, credential: credential) == nil)
        let accepted = try load(GoogleCalendarEvent.self, instanceJSON.replacingOccurrences(of: "tentative", with: "accepted"))
        precondition(accepted.meeting(calendar: primary, credential: credential)?.response == .accepted)
        let organizer = try load(GoogleCalendarEvent.self, instanceJSON.replacingOccurrences(of: "owner@example.test", with: "guest@example.test"))
        precondition(organizer.attendee(in: primary, credential: credential) == nil)
        print("Google normalization, recurring instance identity, links, attachments and RSVP eligibility passed")
    }

    private static func load<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }
}
