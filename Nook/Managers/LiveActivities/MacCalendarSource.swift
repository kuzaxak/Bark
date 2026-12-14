// Licensed under GPL-3.0. See LICENSE.

import EventKit
import Foundation
import NookWeb

struct LiveCalendarListEntry: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let account: String
}

enum MacCalendarAccess: String, Sendable {
    case unknown, granted, denied
}

struct MacCalendarSnapshot: Sendable {
    let calendars: [LiveCalendarListEntry]
    let meetings: [Meeting]
    let favoriteMeetings: [Meeting]
    let coveredUntil: Date
}

/// Keeps EventKit objects and synchronous database access on one executor.
actor MacCalendarSource {
    private var store: EKEventStore?
    private var observer: NSObjectProtocol?
    private let verificationRoot: URL?

    init(verificationRoot: URL?) { self.verificationRoot = verificationRoot }

    nonisolated static func access(verificationRoot: URL?) -> MacCalendarAccess {
        if let verificationRoot {
            return FileManager.default.fileExists(atPath: verificationRoot.appendingPathComponent("live-calendar-fixture.json").path)
                ? .granted : .unknown
        }
        guard Bundle.main.object(forInfoDictionaryKey: "NSCalendarsFullAccessUsageDescription") != nil else { return .denied }
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: return .granted
        case .notDetermined: return .unknown
        default: return .denied
        }
    }

    private func eventStore() -> EKEventStore {
        if let store { return store }
        let store = EKEventStore()
        self.store = store
        return store
    }

    func requestAccess() async -> MacCalendarAccess {
        if verificationRoot == nil, Self.access(verificationRoot: nil) == .unknown {
            _ = try? await eventStore().requestFullAccessToEvents()
        }
        return Self.access(verificationRoot: verificationRoot)
    }

    func stopObserving() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }

    func read(now: Date, selectedIDs: [String]?, wantsCards: Bool, wantsFavorite: Bool,
              changed: @escaping @Sendable () -> Void) -> MacCalendarSnapshot? {
        guard !Task.isCancelled, Self.access(verificationRoot: verificationRoot) == .granted else { return nil }
        let start = Calendar.current.dateInterval(of: .hour, for: now)?.start ?? now
        let end = start + 7 * 3600
        if let verificationRoot {
            return fixture(at: verificationRoot, end: end, selectedIDs: selectedIDs,
                           wantsCards: wantsCards, wantsFavorite: wantsFavorite)
        }
        let store = eventStore()
        if observer == nil {
            observer = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: nil) { _ in
                changed()
            }
        }
        let calendars = store.calendars(for: .event)
        let selected = Set(selectedIDs ?? calendars.map(\.calendarIdentifier))
        let relevant = calendars.filter { wantsFavorite || (wantsCards && selected.contains($0.calendarIdentifier)) }
        let list = calendars.map { LiveCalendarListEntry(id: $0.calendarIdentifier, title: $0.title, account: $0.source.title) }
            .sorted { ($0.account, $0.title, $0.id) < ($1.account, $1.title, $1.id) }
        guard !relevant.isEmpty else { return MacCalendarSnapshot(calendars: list, meetings: [], favoriteMeetings: [], coveredUntil: end) }
        // EventKit matches intersections with the requested interval, including events that start before it.
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: relevant)
        var meetings: [String: Meeting] = [:]
        var favorites: [String: Meeting] = [:]
        for event in store.events(matching: predicate) {
            guard !Task.isCancelled else { return nil }
            guard event.status != .canceled,
                  event.attendees?.first(where: \.isCurrentUser)?.participantStatus != .declined,
                  let start = event.startDate, let end = event.endDate, let calendar = event.calendar else { continue }
            let series = event.calendarItemExternalIdentifier ?? event.calendarItemIdentifier ?? event.eventIdentifier
            guard let series else { continue }
            // Detached instances retain the original recurrence date when EventKit supplies it.
            let originalStart = (event.hasRecurrenceRules || event.isDetached) ? event.occurrenceDate ?? start : nil
            let id = (["macOS", calendar.source.sourceIdentifier, calendar.calendarIdentifier, series] +
                      (originalStart.map { [String($0.timeIntervalSince1970)] } ?? []))
                .map { "\($0.utf8.count):\($0)" }.joined()
            let links = ConferenceLink.links(url: event.url, location: event.location, notes: event.notes)
            let guests = (event.attendees ?? []).compactMap { guest -> Meeting.Guest? in
                guard guest.participantType != .resource, let name = guest.name, !name.isEmpty else { return nil }
                let response: Meeting.Response? = switch guest.participantStatus {
                case .accepted: .accepted
                case .declined: .declined
                case .tentative: .tentative
                case .pending: .needsAction
                default: nil
                }
                return Meeting.Guest(name: name, response: response)
            }
            // Calendar's public date URL opens the event's day.
            let day = URL(string: "calshow:\(Int(start.timeIntervalSinceReferenceDate))")
            let meeting = Meeting(id: id, title: event.title ?? "", start: start, end: end, isAllDay: event.isAllDay,
                                  conferenceURL: links.first, alternateConferenceURLs: Array(links.dropFirst()),
                                  location: event.location?.trimmingCharacters(in: .whitespacesAndNewlines),
                                  guests: guests, originalURL: day,
                                  occurrence: .init(calendarID: calendar.calendarIdentifier,
                                                    uid: event.calendarItemExternalIdentifier, originalStart: originalStart))
            if wantsCards, selected.contains(calendar.calendarIdentifier), meetings[id] == nil || event.isDetached { meetings[id] = meeting }
            if wantsFavorite, favorites[id] == nil || event.isDetached { favorites[id] = meeting }
        }
        return MacCalendarSnapshot(calendars: list, meetings: Array(meetings.values), favoriteMeetings: Array(favorites.values), coveredUntil: end)
    }

    private func fixture(at root: URL, end: Date, selectedIDs: [String]?, wantsCards: Bool, wantsFavorite: Bool) -> MacCalendarSnapshot {
        struct Fixture: Decodable {
            let id: String
            let title: String
            let start: Date
            let end: Date
            let url: URL?
            let location: String?
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let events = (try? Data(contentsOf: root.appendingPathComponent("live-calendar-fixture.json")))
            .flatMap { try? decoder.decode([Fixture].self, from: $0) } ?? []
        let meetings = events.map {
            Meeting(id: "fixture:" + $0.id, title: $0.title, start: $0.start, end: $0.end,
                    conferenceURL: $0.url.flatMap { ConferenceLink.isCall($0) ? $0 : nil }, location: $0.location)
        }
        return MacCalendarSnapshot(calendars: [.init(id: "fixture", title: "Test Calendar", account: "Verification")],
                                   meetings: wantsCards && (selectedIDs?.contains("fixture") ?? true) ? meetings : [],
                                   favoriteMeetings: wantsFavorite ? meetings : [], coveredUntil: end)
    }
}
