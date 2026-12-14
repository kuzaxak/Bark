// Licensed under GPL-3.0. See LICENSE.

import Foundation
import NookSettings
import NookWeb

@MainActor
@Observable
final class GoogleLiveCalendar {
    typealias Authorization = (GoogleCalendarCredential, GoogleCalendarToken)

    enum Status: String {
        case needsConnection, connected, unavailable, authorizationRequired, permissionDenied
    }

    private(set) var status: Status = .needsConnection
    private(set) var calendars: [GoogleCalendarListEntry] = []
    private(set) var canRespond = false
    private(set) var connecting = false
    private(set) var replying: Set<String> = []
    private(set) var replyErrors: Set<String> = []
    private(set) var connectionMessage: String?

    @ObservationIgnored private var client: GoogleCalendarClient?
    @ObservationIgnored private weak var settings: NookSettingsService?
    @ObservationIgnored private var source: GoogleCalendarSource?
    @ObservationIgnored private var connectionTask: Task<Void, Never>?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var rsvp: [String: (calendar: String, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var states: [String: SyncState] = [:]
    @ObservationIgnored private var listDue = Date.distantPast
    @ObservationIgnored private var reasonToRefresh = false
    @ObservationIgnored private var disconnecting = false
    @ObservationIgnored private var active = false
    @ObservationIgnored private var cards = false
    @ObservationIgnored private var subject: String?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var update: (() -> Void)?
    private let now: () -> Date
    private let authorize: (GoogleCalendarClient, Bool, String?) async throws -> Authorization
    private let makeSource: (GoogleCalendarClient, String, Authorization?) -> GoogleCalendarSource

    private struct SyncState {
        let identity = UUID()
        var snapshot: GoogleCalendarSnapshot?
        var cursor: String?
        var dirty = true
        var nextFeed = Date.distantPast
        var retryAt = Date.distantPast
        var failures = 0
        var revision = 0
        var confirmedReplies: [String: Int] = [:]
        // A bounded read may drop an event before the change feed reports its deletion.
        var knownOccurrences: [String: KnownOccurrence] = [:]
    }

    private struct KnownOccurrence {
        let uid: String
        let originalStart: Date?
        let seriesID: String?
        let end: Date

        init?(_ event: GoogleCalendarEvent, previous: KnownOccurrence?) {
            guard let uid = event.iCalUID ?? previous?.uid, !uid.isEmpty,
                  let end = event.end?.instant ?? previous?.end else { return nil }
            self.uid = uid
            self.end = end
            originalStart = event.originalStart ?? previous?.originalStart
            seriesID = event.recurringEventId ?? previous?.seriesID
        }

        func wasCancelled(_ ids: Set<String>, eventID: String) -> Bool {
            ids.contains(eventID) || seriesID.map(ids.contains) == true
        }
    }

    var available: Bool { client != nil }

    init(now: @escaping () -> Date = Date.init,
         authorize: @escaping (GoogleCalendarClient, Bool, String?) async throws -> Authorization = {
             try await GoogleCalendarOAuth.connect(client: $0, allowRSVP: $1, existingSubject: $2)
         },
         makeSource: @escaping (GoogleCalendarClient, String, Authorization?) -> GoogleCalendarSource = {
             GoogleCalendarSource(client: $0, subject: $1, authorization: $2)
         }) {
        self.now = now
        self.authorize = authorize
        self.makeSource = makeSource
    }

    func configure(settings: NookSettingsService, client: GoogleCalendarClient?, update: @escaping () -> Void) {
        self.settings = settings
        self.client = client
        self.update = update
    }

    func apply(active: Bool, cards: Bool) {
        let wasActive = self.active
        let hadCards = self.cards
        self.active = active
        self.cards = cards
        let subject = settings?.liveCalendar.googleSubject
        guard let client, let subject else {
            if self.subject != nil { reset(clearCalendarList: true) }
            self.subject = nil
            status = .needsConnection
            return
        }
        guard !disconnecting else { return }
        if subject != self.subject || source == nil {
            reset(clearCalendarList: true)
            self.subject = subject
            source = makeSource(client, subject, nil)
            status = .unavailable
        }
        let chosen = Set(settings?.liveCalendar.googleCalendarIDs ?? [])
        removeCalendars(Set(states.keys).subtracting(chosen))
        if !active {
            stopSync()
            return
        }
        if hadCards && !cards { stopSync() }
        if cards {
            for id in chosen where states[id] == nil { states[id] = SyncState() }
        }
        if !wasActive || (cards && !hadCards) || listDue <= now() ||
            (cards && states.values.contains(where: { $0.snapshot == nil })) { sync() }
        armTimer()
    }

    func activate() {
        guard active, !disconnecting else { return }
        listDue = .distantPast
        if cards {
            for key in states.keys {
                states[key]?.dirty = true
                states[key]?.revision += 1
            }
        }
        reasonToRefresh = work != nil
        sync()
    }

    func connect(allowRSVP: Bool) {
        guard let client, connectionTask == nil, let settings else { return }
        let existingSubject = settings.liveCalendar.googleSubject
        let authorize = authorize
        connecting = true
        connectionMessage = nil
        connectionTask = Task { [weak self] in
            defer { self?.connecting = false; self?.connectionTask = nil }
            do {
                let authorization = try await authorize(client, allowRSVP, existingSubject)
                guard let self, !Task.isCancelled else { return }
                let credential = authorization.0
                self.reset(clearCalendarList: true)
                self.status = .unavailable
                self.subject = credential.subject
                self.canRespond = credential.canRespond
                self.source = self.makeSource(client, credential.subject, authorization)
                if settings.liveCalendar.googleSubject != credential.subject {
                    settings.liveCalendar.googleSubject = credential.subject
                }
                self.apply(active: self.active, cards: self.cards)
                self.update?()
            } catch GoogleCalendarError.identity {
                self?.connectionMessage = "Choose the Google account already connected to Bark."
            } catch GoogleCalendarError.cancelled {
                self?.connectionMessage = "Google Calendar connection was cancelled."
            } catch {
                if !Task.isCancelled { self?.connectionMessage = "Could not connect Google Calendar. Try again." }
            }
        }
    }

    func disconnect() {
        guard let settings, let source, connectionTask == nil else { return }
        disconnecting = true
        reset(clearCalendarList: true)
        update?()
        connecting = true
        connectionTask = Task { [weak self] in
            defer { self?.connecting = false; self?.disconnecting = false; self?.connectionTask = nil }
            do {
                let refreshToken = try await source.disconnect()
                var value = settings.liveCalendar
                value.googleSubject = nil
                value.googleCalendarIDs = nil
                value.googleCalendarMatches = nil
                settings.liveCalendar = value
                if let refreshToken {
                    do {
                        _ = try await GoogleCalendarTransport.form(["token": refreshToken], endpoint: "revoke")
                    } catch {
                        self?.connectionMessage = "Google did not confirm token revocation."
                    }
                }
            } catch {
                self?.disconnecting = false
                self?.connectionMessage = "Could not remove the Google Calendar credential. Try again."
                self?.apply(active: self?.active == true, cards: self?.cards == true)
            }
        }
    }

    func select(_ id: String, selected: Bool) {
        guard let settings else { return }
        var config = settings.liveCalendar
        var ids = Set(config.googleCalendarIDs ?? [])
        if selected { ids.insert(id) } else { ids.remove(id) }
        config.googleCalendarIDs = ids.sorted()
        settings.liveCalendar = config
    }

    func match(_ googleID: String, macOSID: String?) {
        guard let settings else { return }
        var config = settings.liveCalendar
        var matches = config.googleCalendarMatches ?? [:]
        if let macOSID { matches = matches.filter { $0.value != macOSID } }
        matches[googleID] = macOSID
        config.googleCalendarMatches = matches
        settings.liveCalendar = config
    }

    func respond(_ id: String, response: Meeting.Response) {
        guard active, cards, let subject, let source, rsvp[id] == nil,
              let state = states.values.first(where: { $0.snapshot?.meetings.contains(where: { $0.id == id && $0.response != nil }) == true }),
              let snapshot = state.snapshot, snapshot.validUntil > now(),
              let event = snapshot.events.first(where: { $0.rowID(calendar: snapshot.calendar.id, subject: subject) == id })
        else { return }
        let key = snapshot.calendar.id
        replying.insert(id)
        replyErrors.remove(id)
        let identity = state.identity
        let request = Task { [weak self] in
            defer {
                if let self, self.states[key]?.identity == identity {
                    self.replying.remove(id)
                    self.rsvp[id] = nil
                }
            }
            do {
                let confirmed = try await source.respond(calendarID: key, eventID: event.id, with: response)
                let meeting = try await source.normalize(confirmed, in: snapshot.calendar)
                guard let self, !Task.isCancelled, self.states[key]?.identity == identity else { return }
                let previous = KnownOccurrence(event, previous: self.states[key]?.knownOccurrences[event.id])
                if let occurrence = KnownOccurrence(confirmed, previous: previous) {
                    self.states[key]?.knownOccurrences[event.id] = occurrence
                    self.updateSuppression(in: key) { suppressed, target in
                        self.setSuppressed(confirmed.declined, occurrence: occurrence, target: target, in: &suppressed)
                    }
                }
                guard let prior = self.states[key]?.snapshot,
                      prior.events.contains(where: { $0.id == confirmed.id && !$0.cancelled }) else { return }
                if var confirmedState = self.states[key] {
                    confirmedState.revision += 1
                    confirmedState.confirmedReplies[confirmed.id] = confirmedState.revision
                    confirmedState.dirty = true
                    self.states[key] = confirmedState
                }
                self.states[key]?.snapshot = GoogleCalendarSnapshot(calendar: prior.calendar,
                    events: prior.events.filter { $0.id != confirmed.id } + [confirmed],
                    meetings: prior.meetings.filter { $0.id != id } + (meeting.map { [$0] } ?? []),
                    coveredUntil: prior.coveredUntil, readAt: prior.readAt)
                self.update?()
                self.sync()
            } catch {
                guard let self, !Task.isCancelled, self.states[key]?.identity == identity else { return }
                self.replyErrors.insert(id)
                if let error = error as? GoogleCalendarError, [.authorization, .revoked].contains(error) {
                    self.invalidateAuthorization()
                }
            }
        }
        rsvp[id] = (key, request)
    }

    var snapshots: [GoogleCalendarSnapshot] {
        cards ? states.values.compactMap(\.snapshot) : []
    }

    var visibleSnapshots: [GoogleCalendarSnapshot] {
        let now = now()
        return snapshots.filter { $0.validUntil > now }
    }

    private func removeCalendars(_ removed: Set<String>) {
        for id in removed { states[id] = nil }
        for (row, pending) in rsvp where removed.contains(pending.calendar) {
            pending.task.cancel()
            rsvp[row] = nil
            replying.remove(row)
            replyErrors.remove(row)
        }
    }

    private func reset(clearCalendarList: Bool) {
        stopWork()
        source = nil
        states.removeAll()
        listDue = .distantPast
        canRespond = false
        if clearCalendarList { calendars = [] }
    }

    private func stopWork() {
        stopSync()
        for pending in rsvp.values { pending.task.cancel() }
        rsvp.removeAll()
        replying.removeAll()
        replyErrors.removeAll()
    }

    private func stopSync() {
        generation += 1
        work?.cancel()
        work = nil
        timer?.cancel()
        timer = nil
        reasonToRefresh = false
    }

    private func sync() {
        guard active, !disconnecting, work == nil, let source, status != .authorizationRequired else { return }
        let generation = generation
        // A single task bounds concurrency across the selected calendars. Each snapshot is
        // published before building the separate feed baselines.
        work = Task { [weak self] in await self?.run(source: source, generation: generation) }
    }

    private func run(source: GoogleCalendarSource, generation: Int) async {
        defer {
            if self.generation == generation {
                work = nil
                if reasonToRefresh { reasonToRefresh = false; sync() } else { armTimer() }
            }
        }
        let now = now()
        if listDue <= now {
            do {
                let account = try await source.account()
                let list = try await source.calendarList()
                guard current(generation) else { return }
                let previous = Dictionary(calendars.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                let changedAccess = list.compactMap { entry -> String? in
                    guard let prior = previous[entry.id],
                          prior.accessRole != entry.accessRole || prior.primary != entry.primary else { return nil }
                    return entry.id
                }
                let legitimate = Set(list.map(\.id))
                removeCalendars(Set(states.keys).subtracting(legitimate).union(changedAccess))
                calendars = list
                status = .connected
                canRespond = account.canRespond
                listDue = now + 10 * 60
                if cards {
                    for key in (settings?.liveCalendar.googleCalendarIDs ?? []) where legitimate.contains(key) && states[key] == nil {
                        states[key] = SyncState()
                    }
                }
                update?()
            } catch {
                guard current(generation) else { return }
                handleListError(error)
                return
            }
        }
        let keys = states.keys.sorted()
        for key in keys {
            guard current(generation), cards else { return }
            if shouldRead(key, now: now) { await fetch(key, source: source, generation: generation) }
        }
        for key in keys {
            guard current(generation), cards else { return }
            await fetchFeed(key, source: source, generation: generation)
        }
    }

    private func shouldRead(_ key: String, now: Date) -> Bool {
        guard let state = states[key], state.retryAt <= now else { return false }
        guard let snapshot = state.snapshot else { return true }
        return state.dirty || snapshot.coveredUntil <= now + 600 || snapshot.readAt <= now - 15 * 60
    }

    private func fetch(_ key: String, source: GoogleCalendarSource, generation: Int) async {
        guard let calendar = calendars.first(where: { $0.id == key }), let state = states[key] else { return }
        let revision = state.revision
        do {
            let snapshot = try await source.snapshot(calendar: calendar, now: now())
            guard isCurrent(generation, key: key, identity: state.identity),
                  var current = states[key], current.revision == revision else { return }
            let now = now()
            current.knownOccurrences = current.knownOccurrences.filter { $0.value.end > now }
            updateSuppression(in: key) { suppressed, target in
                for event in snapshot.events {
                    guard let occurrence = KnownOccurrence(event, previous: current.knownOccurrences[event.id]) else { continue }
                    current.knownOccurrences[event.id] = occurrence.end > now ? occurrence : nil
                    setSuppressed(event.declined || event.cancelled, occurrence: occurrence, target: target, in: &suppressed)
                }
            }
            current.snapshot = snapshot
            current.dirty = false
            current.failures = 0
            current.retryAt = .distantPast
            states[key] = current
            update?()
        } catch { failure(error, for: key, identity: state.identity, generation: generation) }
    }

    private func fetchFeed(_ key: String, source: GoogleCalendarSource, generation: Int) async {
        let now = now()
        guard let state = states[key], state.nextFeed <= now, state.retryAt <= now,
              calendars.contains(where: { $0.id == key }) else { return }
        do {
            let changes = try await source.changes(calendar: key, since: state.cursor)
            guard isCurrent(generation, key: key, identity: state.identity) else { return }
            states[key]?.cursor = changes.token
            states[key]?.nextFeed = self.now() + 5 * 60
            if states[key]?.dirty == false { states[key]?.failures = 0 }
            if changes.changed || state.cursor == nil {
                applyCancellations(changes.cancelled, to: key, feedRevision: state.revision)
                states[key]?.dirty = true
                await fetch(key, source: source, generation: generation)
            }
        } catch GoogleCalendarError.syncTokenInvalid where state.cursor != nil {
            guard isCurrent(generation, key: key, identity: state.identity) else { return }
            // A changed ACL can invalidate a cursor. Discard its details before checking CalendarList again.
            reasonToRefresh = true
            invalidateCalendar(key, retryAt: .distantPast)
        } catch { failure(error, for: key, identity: state.identity, generation: generation) }
    }

    private func applyCancellations(_ ids: Set<String>, to key: String, feedRevision: Int) {
        guard !ids.isEmpty, let state = states[key], let subject else { return }
        updateSuppression(in: key) { suppressed, target in
            for (eventID, occurrence) in state.knownOccurrences where
                (state.confirmedReplies[eventID] ?? 0) <= feedRevision && occurrence.wasCancelled(ids, eventID: eventID) {
                setSuppressed(true, occurrence: occurrence, target: target, in: &suppressed)
            }
        }
        if let snapshot = state.snapshot {
            let removed = snapshot.events.filter { event in
                (state.confirmedReplies[event.id] ?? 0) <= feedRevision &&
                    (ids.contains(event.id) || event.recurringEventId.map(ids.contains) == true)
            }
            if !removed.isEmpty {
                let removedEvents = Set(removed.map(\.id))
                let removedRows = Set(removed.map { $0.rowID(calendar: key, subject: subject) })
                states[key]?.snapshot = GoogleCalendarSnapshot(calendar: snapshot.calendar,
                    events: snapshot.events.filter { !removedEvents.contains($0.id) },
                    meetings: snapshot.meetings.filter { !removedRows.contains($0.id) },
                    coveredUntil: snapshot.coveredUntil, readAt: snapshot.readAt)
            }
        }
        update?()
    }

    private func failure(_ error: Error, for key: String, identity: UUID, generation: Int) {
        guard isCurrent(generation, key: key, identity: identity), let state = states[key] else { return }
        switch error as? GoogleCalendarError {
        case .authorization, .revoked:
            invalidateAuthorization()
        case .permission, .notFound, .gone, .syncTokenInvalid:
            invalidateCalendar(key, retryAt: now() + 300)
        default:
            states[key]?.failures = state.failures + 1
            states[key]?.retryAt = now() + min(300, pow(2, Double(min(state.failures, 6))) * 5)
            update?()
        }
    }

    private func invalidateCalendar(_ key: String, retryAt: Date) {
        removeCalendars([key])
        states[key] = SyncState(retryAt: retryAt)
        listDue = min(listDue, retryAt)
        update?()
    }

    private func handleListError(_ error: Error) {
        switch error as? GoogleCalendarError {
        case .authorization, .revoked: invalidateAuthorization()
        case .permission, .notFound, .gone, .syncTokenInvalid:
            status = .permissionDenied
            calendars = []
            removeCalendars(Set(states.keys))
            listDue = now() + 300
        default:
            status = .unavailable
            listDue = now() + 30
        }
        update?()
    }

    private func invalidateAuthorization() {
        stopWork()
        status = .authorizationRequired
        calendars = []
        states.removeAll()
        canRespond = false
        listDue = .distantFuture
        update?()
    }

    private func armTimer() {
        timer?.cancel()
        timer = nil
        guard active, work == nil, status != .authorizationRequired else { return }
        if !cards, status == .connected { return }
        let now = now()
        let snapshotDates = states.filter { key, _ in
            status == .connected && calendars.contains { $0.id == key }
        }.values.flatMap { state -> [Date] in
            var times = [max(state.nextFeed, state.retryAt)]
            if state.dirty || state.snapshot == nil {
                times.append(max(state.retryAt, .distantPast))
            } else if let snapshot = state.snapshot {
                times.append(max(state.retryAt, min(snapshot.coveredUntil - 600, snapshot.readAt + 15 * 60)))
            }
            return times
        }
        let next = min(snapshotDates.min() ?? listDue, listDue)
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(1, next.timeIntervalSince(now))))
            guard !Task.isCancelled else { return }
            self?.update?()
            self?.sync()
        }
    }

    private func current(_ generation: Int) -> Bool { self.generation == generation && !Task.isCancelled }

    private func isCurrent(_ generation: Int, key: String, identity: UUID) -> Bool {
        current(generation) && states[key]?.identity == identity
    }

    private func updateSuppression(in key: String, _ apply: (inout [String: TimeInterval], String?) -> Void) {
        let previous = settings?.suppressedCalendarCopies ?? [:]
        var suppressed = previous
        apply(&suppressed, settings?.liveCalendar.googleCalendarMatches?[key])
        if suppressed != previous { settings?.suppressedCalendarCopies = suppressed }
    }

    private func setSuppressed(_ hide: Bool, occurrence: KnownOccurrence, target: String?,
                               in suppressed: inout [String: TimeInterval]) {
        guard let target else { return }
        let key = LiveCalendarOccurrenceKey.eventKitCopy(calendarID: target, uid: occurrence.uid,
                                                         originalStart: occurrence.originalStart)
        suppressed[key] = hide && occurrence.end > now() ? occurrence.end.timeIntervalSinceReferenceDate : nil
    }
}
