// Licensed under GPL-3.0. See LICENSE.

import Foundation
import NookSettings
import NookWeb

@MainActor
enum GoogleCalendarSyncCheck {
    static func run() async throws {
        let suite = "BarkGoogleCalendarCheck." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = NookSettingsService(userDefaults: defaults)
        settings.liveCalendar.googleSubject = "test-account"
        settings.liveCalendar.googleCalendarIDs = ["test-calendar"]

        try await checkRSVPAndRoleChange(settings)
        try await checkAccessFailure(settings, status: 404, reason: "notFound", shouldRecheckImmediately: false)
        try await checkAccessFailure(settings, status: 410, reason: "deleted", shouldRecheckImmediately: false)
        try await checkAccessFailure(settings, status: 410, reason: "fullSyncRequired", shouldRecheckImmediately: true)
        try await checkCancellationAfterSnapshotReplaced(settings, cancelledID: "test-event")
        try await checkCancellationAfterSnapshotReplaced(settings, cancelledID: "test-series")
        try await checkExpiryDuringRead(settings)
        checkHideAcrossProviders()
        try await checkOAuthPreservesVisibility(settings, existingSubject: nil)
        try await checkOAuthPreservesVisibility(settings, existingSubject: "test-account")
    }

    private static let client = GoogleCalendarClient(id: "fixture", secret: nil)
    private static let matches = ["test-calendar": "mac-calendar"]

    private static func checkRSVPAndRoleChange(_ settings: NookSettingsService) async throws {
        let api = CalendarFixture()
        let google = GoogleLiveCalendar(makeSource: { client, subject, authorization in
            source(client, subject, authorization, api: api)
        })
        google.configure(settings: settings, client: client) { [weak google] in
            guard let google, google.calendars.first?.accessRole == "reader" else { return }
            precondition(google.visibleSnapshots.allSatisfy { $0.meetings.isEmpty },
                         "Cached private details must disappear as soon as the calendar role changes")
        }
        defer { google.apply(active: false, cards: false) }

        google.apply(active: true, cards: true)
        try await wait("initial bounded snapshot and change feed") {
            let reads = await api.snapshotReads
            return reads == 2 && google.visibleSnapshots.first?.meetings.first?.response == .tentative
        }
        let meeting = google.visibleSnapshots[0].meetings[0]
        google.respond(meeting.id, response: .accepted)
        try await wait("RSVP write") { await api.hasPendingPatch }

        google.apply(active: false, cards: false)
        precondition(google.visibleSnapshots.isEmpty)
        precondition(google.replying.contains(meeting.id), "Hiding the window must preserve a pending RSVP")
        await api.finishPatch()
        try await wait("confirmation while hidden") { !google.replying.contains(meeting.id) }

        google.apply(active: true, cards: true)
        precondition(google.visibleSnapshots.first?.meetings.first?.response == .accepted)
        try await wait("updated snapshot") { await api.snapshotReads >= 3 }
        let baselineReads = await api.baselineReads
        precondition(baselineReads == 1, "Showing the window must reuse the change cursor")

        await api.restrictAccess()
        google.activate()
        try await wait("calendar access downgrade") {
            google.calendars.first?.accessRole == "reader" && google.visibleSnapshots.first?.calendar.accessRole == "reader"
        }
        print("Google sync cursor reuse, RSVP while hidden and access downgrade passed")
    }

    private static func checkAccessFailure(_ settings: NookSettingsService, status: Int, reason: String,
                                           shouldRecheckImmediately: Bool) async throws {
        var clock = Date()
        let api = CalendarFixture()
        let google = GoogleLiveCalendar(now: { clock }, makeSource: { client, subject, authorization in
            source(client, subject, authorization, api: api)
        })
        google.configure(settings: settings, client: client) {}
        defer { google.apply(active: false, cards: false) }

        google.apply(active: true, cards: true)
        try await wait("initial snapshot and change cursor") {
            let reads = await api.snapshotReads
            return reads == 2 && !google.visibleSnapshots.isEmpty
        }

        await api.failIncremental(status: status, reason: reason)
        clock += 301
        google.activate()
        try await wait("discard cached details after \(status) \(reason)") {
            let failed = await api.incrementalFailed
            return failed && google.visibleSnapshots.isEmpty
        }
        if shouldRecheckImmediately {
            try await wait("revalidate CalendarList after invalidating the cursor") {
                google.status == .unavailable
            }
        }
        let readsWithoutRevalidation = await api.eventReadsAfterFailure
        precondition(readsWithoutRevalidation == 0, "An event read must wait for access revalidation")
        precondition(settings.liveCalendar.googleCalendarIDs == ["test-calendar"])

        await api.restoreAccess()
        clock += 301
        google.activate()
        try await wait("build a fresh snapshot and cursor after access revalidation") {
            let baselines = await api.baselineReads
            return baselines == 2 && !google.visibleSnapshots.isEmpty
        }
        print("Google \(status) \(reason) discards the snapshot before revalidation and recovers")
    }

    private static func checkOAuthPreservesVisibility(_ settings: NookSettingsService,
                                                       existingSubject: String?) async throws {
        settings.liveCalendar.googleSubject = existingSubject
        settings.liveCalendar.enabled = existingSubject != nil
        let gate = AuthorizationGate()
        let api = CalendarFixture()
        let google = GoogleLiveCalendar(authorize: { _, allowRSVP, subject in
            precondition(subject == existingSubject)
            await gate.wait()
            return fixtureAuthorization("test-account", allowRSVP: allowRSVP)
        }, makeSource: { client, subject, authorization in
            source(client, subject, authorization, api: api)
        })
        google.configure(settings: settings, client: client) {}
        defer { google.apply(active: false, cards: false) }

        google.connect(allowRSVP: existingSubject != nil)
        try await wait("OAuth consent started") { gate.continuation != nil }
        settings.liveCalendar.enabled = false
        google.apply(active: true, cards: false)
        gate.finish()
        try await wait("OAuth completed") { !google.connecting && google.status == .connected }
        precondition(settings.liveCalendar.googleSubject == "test-account")
        precondition(google.canRespond == (existingSubject != nil))
        precondition(!settings.liveCalendar.enabled && google.visibleSnapshots.isEmpty,
                     "OAuth must preserve the latest visibility preference")
        print("Google OAuth preserves visibility for \(existingSubject == nil ? "initial connection" : "RSVP consent")")
    }

    private static func checkCancellationAfterSnapshotReplaced(_ settings: NookSettingsService, cancelledID: String) async throws {
        var clock = Date()
        let api = CalendarFixture()
        settings.liveCalendar.googleCalendarMatches = matches
        settings.suppressedCalendarCopies = [:]
        let google = GoogleLiveCalendar(now: { clock }, makeSource: { client, subject, authorization in
            source(client, subject, authorization, api: api)
        })
        google.configure(settings: settings, client: client) {}
        defer { google.apply(active: false, cards: false) }

        google.apply(active: true, cards: true)
        try await wait("initial bounded snapshot with meeting") {
            let reads = await api.snapshotReads
            return reads == 2 && google.visibleSnapshots.first?.meetings.count == 1
        }
        let eventKitCopy = macMeeting(for: google.visibleSnapshots[0].meetings[0])

        await api.cancelAfterBoundedRead(cancelledID)
        clock += 301
        google.activate()
        try await wait("persist cancellation after the new bounded snapshot lost the meeting") {
            google.visibleSnapshots.first?.events.isEmpty == true && !settings.suppressedCalendarCopies.isEmpty
        }
        var hidden = LiveCalendarHiddenMeetings()
        let fallback = LiveCalendarProjection(macMeetings: [eventKitCopy], googleSnapshots: [], at: clock,
                                              leadMinutes: 5, matches: matches,
                                              suppressed: settings.suppressedCalendarCopies, hidden: &hidden)
        precondition(fallback.rows.isEmpty, "A cancelled Google occurrence must stay hidden in EventKit fallback")
        print("Google cancellation of \(cancelledID) suppresses EventKit fallback after bounded replacement")
    }

    private static func checkExpiryDuringRead(_ settings: NookSettingsService) async throws {
        var clock = Date()
        let api = CalendarFixture()
        settings.suppressedCalendarCopies = [:]
        let google = GoogleLiveCalendar(now: { clock }, makeSource: { client, subject, authorization in
            source(client, subject, authorization, api: api)
        })
        google.configure(settings: settings, client: client) {}
        defer { google.apply(active: false, cards: false) }

        google.apply(active: true, cards: true)
        try await wait("initial fresh snapshot") {
            let reads = await api.snapshotReads
            return reads == 2 && !google.visibleSnapshots.isEmpty
        }
        let snapshot = google.visibleSnapshots[0]
        let eventKitCopy = macMeeting(for: snapshot.meetings[0])
        var hidden = LiveCalendarHiddenMeetings()
        let before = LiveCalendarProjection(macMeetings: [eventKitCopy], googleSnapshots: google.snapshots, at: clock,
                                            leadMinutes: 5, matches: matches, suppressed: [:], hidden: &hidden)
        precondition(before.rows.map(\.id) == snapshot.meetings.map(\.id) && before.nextTransition == snapshot.validUntil)

        await api.holdNextSnapshot()
        clock += 15 * 60
        google.activate()
        try await wait("held refresh") { await api.hasPendingSnapshot }
        clock = snapshot.validUntil
        let expired = LiveCalendarProjection(macMeetings: [eventKitCopy], googleSnapshots: google.snapshots, at: clock,
                                             leadMinutes: 5, matches: matches, suppressed: [:], hidden: &hidden)
        let stillWaiting = await api.hasPendingSnapshot
        precondition(stillWaiting && expired.rows.map(\.id) == [eventKitCopy.id],
                     "The local expiry deadline must replace the stale Google row while refresh is still pending")
        await api.finishSnapshot()
        print("Google snapshot expiry switches to EventKit while the network refresh is suspended")
    }

    private static func checkHideAcrossProviders() {
        let now = Date()
        let uid = "shared@example.test"
        let originalStart = now - 60
        let direct = Meeting(id: "google-row", title: "Google meeting", start: now - 60, end: now + 1800,
                             location: "Room", occurrence: .init(calendarID: "test-calendar", uid: uid,
                                                                 originalStart: originalStart, source: .google))
        let fallback = macMeeting(for: direct)
        let otherOccurrence = Meeting(id: "other", title: "Other instance", start: now - 30, end: now + 1800,
                                      location: "Room", occurrence: .init(calendarID: "mac-calendar", uid: uid,
                                                                          originalStart: originalStart + 3600))
        var hidden = LiveCalendarHiddenMeetings()
        hidden.hide(direct, matches: matches)
        var reopened = LiveCalendarHiddenMeetings(expirations: hidden.expirations)
        let result = LiveCalendarProjection(macMeetings: [fallback, otherOccurrence], googleSnapshots: [], at: now,
                                            leadMinutes: 5, matches: matches, suppressed: [:], hidden: &reopened)
        precondition(result.rows.map(\.id) == [otherOccurrence.id],
                     "A hide must follow only the same occurrence even if the providers were never loaded together")
        print("A persisted hide survives the switch from Google to EventKit and leaves other instances visible")
    }

    private static func macMeeting(for direct: Meeting) -> Meeting {
        Meeting(id: "mac-row", title: "EventKit copy", start: direct.start, end: direct.end, location: "Room",
                occurrence: .init(calendarID: "mac-calendar", uid: direct.occurrence?.uid,
                                  originalStart: direct.occurrence?.originalStart))
    }

    private static func source(_ client: GoogleCalendarClient, _ subject: String,
                               _ authorization: GoogleLiveCalendar.Authorization?, api: CalendarFixture) -> GoogleCalendarSource {
        GoogleCalendarSource(client: client, subject: subject, authorization: authorization ?? fixtureAuthorization(subject)) {
            try await api.send($0)
        }
    }

    private static func fixtureAuthorization(_ subject: String, allowRSVP: Bool = true) -> GoogleLiveCalendar.Authorization {
        let credential = GoogleCalendarCredential(subject: subject, email: "guest@example.test",
                                                  canRespond: allowRSVP, refreshToken: "fixture")
        let token = GoogleCalendarToken(accessToken: "fixture", expiresIn: 3600, refreshToken: nil,
                                        idToken: nil, scope: nil)
        return (credential, token)
    }

    private static func wait(_ label: String, until condition: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        preconditionFailure("Timed out waiting for \(label)")
    }
}

@MainActor
private final class AuthorizationGate {
    private(set) var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation { continuation = $0 }
    }

    func finish() {
        continuation?.resume()
        continuation = nil
    }
}

private actor CalendarFixture {
    private var role = "writer"
    private var response = "tentative"
    private var patch: CheckedContinuation<Void, Never>?
    private var incrementalError: (status: Int, reason: String)?
    private var cancelledID: String?
    private var shouldHoldSnapshot = false
    private var snapshotGate: CheckedContinuation<Void, Never>?
    private(set) var snapshotReads = 0
    private(set) var baselineReads = 0
    private(set) var incrementalFailed = false
    private(set) var eventReadsAfterFailure = 0
    var hasPendingPatch: Bool { patch != nil }
    var hasPendingSnapshot: Bool { snapshotGate != nil }

    func restrictAccess() { role = "reader" }

    func cancelAfterBoundedRead(_ id: String) { cancelledID = id }

    func holdNextSnapshot() { shouldHoldSnapshot = true }

    func finishSnapshot() {
        snapshotGate?.resume()
        snapshotGate = nil
    }

    func failIncremental(status: Int, reason: String) {
        incrementalError = (status, reason)
    }

    func restoreAccess() {
        incrementalError = nil
        incrementalFailed = false
    }

    func finishPatch() {
        response = "accepted"
        patch?.resume()
        patch = nil
    }

    func send(_ request: URLRequest) async throws -> Data {
        try Task.checkCancellation()
        let url = request.url!
        let calendar: [String: Any] = ["id": "test-calendar", "summary": "Test", "primary": true, "accessRole": role]
        let event: [String: Any] = [
            "id": "test-event", "summary": "Synthetic private meeting", "etag": "test-etag",
            "iCalUID": "test@example.test", "recurringEventId": "test-series",
            "originalStartTime": ["dateTime": "2026-03-01T10:00:00Z"],
            "start": ["dateTime": (Date() - 60).ISO8601Format()],
            "end": ["dateTime": (Date() + 1800).ISO8601Format()],
            "hangoutLink": "https://meet.google.com/abc-defg-hij",
            "attendees": [["self": true, "email": "guest@example.test", "responseStatus": response]]
        ]
        let payload: [String: Any]
        switch url.path {
        case "/calendar/v3/users/me/calendarList":
            if incrementalFailed { throw GoogleCalendarError.unavailable }
            payload = ["items": [calendar]]
        case "/calendar/v3/users/me/calendarList/test-calendar":
            payload = calendar
        case "/calendar/v3/calendars/test-calendar/events":
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if query.contains(where: { $0.name == "timeMin" }) {
                if incrementalFailed {
                    eventReadsAfterFailure += 1
                    throw GoogleCalendarError.unavailable
                }
                snapshotReads += 1
                if shouldHoldSnapshot {
                    shouldHoldSnapshot = false
                    await withCheckedContinuation { snapshotGate = $0 }
                    try Task.checkCancellation()
                }
                payload = ["items": role == "reader" || cancelledID != nil ? [] : [event]]
            } else {
                if query.contains(where: { $0.name == "syncToken" }) {
                    if let incrementalError {
                        incrementalFailed = true
                        let error = try JSONSerialization.data(withJSONObject: [
                            "error": ["errors": [["reason": incrementalError.reason]]]
                        ])
                        return try GoogleCalendarTransport.responseData(error, status: incrementalError.status, host: url.host)
                    }
                } else {
                    baselineReads += 1
                }
                let cancellations = cancelledID.map { [["id": $0, "status": "cancelled"]] } ?? []
                payload = ["items": cancellations, "nextSyncToken": "test-cursor"]
            }
        case "/calendar/v3/calendars/test-calendar/events/test-event":
            if request.httpMethod == "PATCH" {
                await withCheckedContinuation { patch = $0 }
                try Task.checkCancellation()
            }
            payload = event
        default:
            preconditionFailure("Unexpected Calendar request path \(url.path)")
        }
        return try JSONSerialization.data(withJSONObject: payload)
    }
}
