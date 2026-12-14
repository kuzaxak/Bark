// Licensed under GPL-3.0. See LICENSE.

import Foundation
import NookWeb

enum LiveCalendarOccurrenceKey {
    static func eventKitCopy(calendarID: String, uid: String, originalStart: Date?) -> String {
        ([calendarID, uid] + (originalStart.map { [String($0.timeIntervalSince1970)] } ?? []))
            .map { "\($0.utf8.count):\($0)" }.joined()
    }

    static func hidden(_ occurrence: Meeting.Occurrence?, matches: [String: String]) -> String? {
        guard let occurrence, let uid = occurrence.uid, !uid.isEmpty else { return nil }
        let calendarID = occurrence.source == .macOS ? occurrence.calendarID : matches[occurrence.calendarID]
        guard let calendarID else { return nil }
        return "occurrence:" + eventKitCopy(calendarID: calendarID, uid: uid, originalStart: occurrence.originalStart)
    }
}

struct LiveCalendarHiddenMeetings {
    var expirations: [String: TimeInterval] = [:]

    mutating func hide(_ meeting: Meeting, matches: [String: String]) {
        record(meeting, key: LiveCalendarOccurrenceKey.hidden(meeting.occurrence, matches: matches))
    }

    mutating func hiddenIDs(in meetings: [Meeting], at now: Date, matches: [String: String]) -> Set<String> {
        let current = now.timeIntervalSinceReferenceDate
        expirations = expirations.filter { $0.value > current }
        guard !expirations.isEmpty else { return [] }

        let instances = meetings.filter { $0.end > now }.map {
            ($0, LiveCalendarOccurrenceKey.hidden($0.occurrence, matches: matches))
        }
        // Upgrade existing row-only hides as soon as a matching occurrence becomes available.
        for (meeting, key) in instances where expirations[meeting.id] != nil {
            record(meeting, key: key)
        }
        var hidden: Set<String> = []
        for (meeting, key) in instances where expirations[meeting.id] != nil || key.flatMap({ expirations[$0] }) != nil {
            hidden.insert(meeting.id)
            record(meeting, key: key)
        }
        return hidden
    }

    private mutating func record(_ meeting: Meeting, key: String?) {
        let end = meeting.end.timeIntervalSinceReferenceDate
        expirations[meeting.id] = end
        if let key { expirations[key] = max(expirations[key] ?? end, end) }
    }
}

struct LiveCalendarProjection {
    let rows: [LiveMeetingSchedule.Row]
    let nextTransition: Date?

    init(macMeetings: [Meeting], googleSnapshots: [GoogleCalendarSnapshot], at now: Date, leadMinutes: Int,
         matches: [String: String], suppressed: [String: TimeInterval], hidden: inout LiveCalendarHiddenMeetings) {
        let google = googleSnapshots.filter { $0.validUntil > now }
        let direct = google.flatMap(\.meetings)
        let covered = google.compactMap { snapshot in matches[snapshot.calendar.id].map { ($0, snapshot) } }
        let current = now.timeIntervalSinceReferenceDate
        let fallback = macMeetings.filter { meeting in
            guard let occurrence = meeting.occurrence else { return true }
            guard !covered.contains(where: { id, snapshot in
                occurrence.calendarID == id && meeting.end > snapshot.readAt - 60 && meeting.start < snapshot.coveredUntil
            }) else { return false }
            guard let uid = occurrence.uid else { return true }
            let key = LiveCalendarOccurrenceKey.eventKitCopy(calendarID: occurrence.calendarID, uid: uid,
                                                             originalStart: occurrence.originalStart)
            return (suppressed[key] ?? current) <= current
        }
        let hiddenIDs = hidden.hiddenIDs(in: macMeetings + direct, at: now, matches: matches)
        let schedule = LiveMeetingSchedule(meetings: fallback + direct, at: now, leadMinutes: leadMinutes, hidden: hiddenIDs)
        rows = schedule.rows
        // Reproject on expiry even when the network worker is blocked.
        nextTransition = [schedule.nextTransition, google.map(\.validUntil).min()].compactMap { $0 }.min()
    }
}
