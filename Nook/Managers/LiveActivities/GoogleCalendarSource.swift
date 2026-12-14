// Licensed under GPL-3.0. See LICENSE.

import Foundation
import NookWeb

struct GoogleCalendarListEntry: Decodable, Equatable, Sendable, Identifiable {
    let id: String
    let summary: String
    let summaryOverride: String?
    let primary: Bool?
    let accessRole: String?
    var title: String { summaryOverride ?? summary }
    var canWrite: Bool { accessRole == "owner" || accessRole == "writer" }
}

struct GoogleCalendarEvent: Decodable, Sendable {
    struct EventTime: Decodable, Sendable {
        let instant: Date?

        enum CodingKeys: String, CodingKey { case dateTime }

        init(from decoder: Decoder) throws {
            let value = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(String.self, forKey: .dateTime)
            instant = value.flatMap(GoogleCalendarEvent.parseDate)
        }
    }
    struct Attendee: Decodable, Sendable {
        let email: String?
        let displayName: String?
        let organizer: Bool?
        let resource: Bool?
        let responseStatus: String?
        let isSelf: Bool?

        enum CodingKeys: String, CodingKey {
            case email, displayName, organizer, resource, responseStatus, isSelf = "self"
        }

        var response: Meeting.Response? { responseStatus.flatMap(Meeting.Response.init(rawValue:)) }
    }
    struct Conference: Decodable, Sendable {
        struct Entry: Decodable, Sendable { let entryPointType: String; let uri: String? }
        let entryPoints: [Entry]?
    }
    struct Attachment: Decodable, Sendable { let title: String?; let fileUrl: String? }
    struct Source: Decodable, Sendable { let url: String? }

    let id: String
    let etag: String?
    let status: String?
    let summary: String?
    let location: String?
    let description: String?
    let htmlLink: String?
    let hangoutLink: String?
    let source: Source?
    let iCalUID: String?
    let recurringEventId: String?
    let originalStartTime: EventTime?
    let start: EventTime?
    let end: EventTime?
    let organizer: Attendee?
    let attendees: [Attendee]?
    let attachments: [Attachment]?
    let conferenceData: Conference?

    static let fields = "id,etag,status,summary,location,description,htmlLink,hangoutLink,source(url),iCalUID,recurringEventId,originalStartTime,start,end,organizer(email,self),attendees(email,displayName,organizer,resource,responseStatus,self),attachments(title,fileUrl),conferenceData(entryPoints(entryPointType,uri))"

    var originalStart: Date? { originalStartTime?.instant }
    var cancelled: Bool { status == "cancelled" }

    func attendee(in calendar: GoogleCalendarListEntry, credential: GoogleCalendarCredential) -> Attendee? {
        guard credential.canRespond, calendar.primary == true, calendar.canWrite, !cancelled,
              let email = credential.email, organizer?.isSelf != true,
              organizer?.email?.caseInsensitiveCompare(email) != .orderedSame else { return nil }
        return attendees?.first {
            $0.isSelf == true && $0.organizer != true && $0.resource != true &&
                $0.email?.caseInsensitiveCompare(email) == .orderedSame
        }
    }

    var declined: Bool { attendees?.first(where: { $0.isSelf == true })?.response == .declined }

    func meeting(calendar: GoogleCalendarListEntry, credential: GoogleCalendarCredential) -> Meeting? {
        guard !cancelled, !declined, let start = start?.instant, let end = end?.instant else { return nil }
        let videos = (conferenceData?.entryPoints ?? []).compactMap { entry in
            entry.entryPointType == "video" ? Self.https(entry.uri) : nil
        } + [Self.https(hangoutLink)].compactMap { $0 }
        let original = Self.https(htmlLink).flatMap { url in
            ["calendar.google.com", "www.google.com"].contains(url.host ?? "") ? url : nil
        }
        let links = ConferenceLink.links(video: videos, url: Self.https(source?.url) ?? Self.https(htmlLink),
                                         location: location, notes: description)
        let guests = (attendees ?? []).compactMap { guest -> Meeting.Guest? in
            guard guest.resource != true, let name = guest.displayName ?? guest.email else { return nil }
            return Meeting.Guest(name: name, response: guest.response)
        }
        let files = (attachments ?? []).compactMap { attachment -> Meeting.Attachment? in
            guard let url = Self.https(attachment.fileUrl) else { return nil }
            return Meeting.Attachment(title: attachment.title ?? "Attachment", url: url)
        }
        return Meeting(id: rowID(calendar: calendar.id, subject: credential.subject),
                       title: summary ?? "", start: start, end: end, conferenceURL: links.first,
                       alternateConferenceURLs: Array(links.dropFirst()),
                       location: location?.trimmingCharacters(in: .whitespacesAndNewlines),
                       guests: guests, originalURL: original, attachments: files,
                       occurrence: iCalUID.map {
                           .init(calendarID: calendar.id, uid: $0, originalStart: originalStart, source: .google)
                       },
                       response: attendee(in: calendar, credential: credential).map { $0.response ?? .needsAction })
    }

    func rowID(calendar: String, subject: String) -> String {
        (["Google", subject, calendar, id] + (originalStart.map { [String($0.timeIntervalSince1970)] } ?? []))
            .map { "\($0.utf8.count):\($0)" }.joined()
    }

    private static func https(_ raw: String?) -> URL? {
        guard let raw, let url = URL(string: raw), url.scheme?.lowercased() == "https",
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
        return url
    }

    private static func parseDate(_ date: String) -> Date? {
        (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(date))
            ?? (try? Date.ISO8601FormatStyle().parse(date))
    }
}

struct GoogleCalendarSnapshot: Sendable {
    let calendar: GoogleCalendarListEntry
    let events: [GoogleCalendarEvent]
    let meetings: [Meeting]
    let coveredUntil: Date
    let readAt: Date

    var validUntil: Date { min(coveredUntil, readAt + 20 * 60) }
}

/// Google API operations for a bound account. Credentials and token refresh stay on this actor.
actor GoogleCalendarSource {
    private struct ListPage<T: Decodable>: Decodable {
        let items: [T]?
        let nextPageToken: String?
        let nextSyncToken: String?
    }
    private struct Change: Decodable { let id: String; let status: String? }

    private let client: GoogleCalendarClient
    private let subject: String
    private let send: @Sendable (URLRequest) async throws -> Data
    private var credential: GoogleCalendarCredential?
    private var access: (token: String, expiry: Date)?
    private var refreshing: Task<GoogleCalendarToken, Error>?

    init(client: GoogleCalendarClient, subject: String,
         authorization: (GoogleCalendarCredential, GoogleCalendarToken)? = nil,
         send: @escaping @Sendable (URLRequest) async throws -> Data = { try await GoogleCalendarTransport.send($0) }) {
        self.client = client
        self.subject = subject
        self.send = send
        if let authorization {
            credential = authorization.0
            access = (authorization.1.accessToken, Date() + Double(authorization.1.expiresIn))
        }
    }

    func account() throws -> GoogleCalendarCredential {
        if let credential { return credential }
        let saved = try GoogleCalendarKeychain.read(subject)
        credential = saved
        return saved
    }

    func disconnect() throws -> String? {
        refreshing?.cancel()
        let refreshToken = try? account().refreshToken
        access = nil
        credential = nil
        try GoogleCalendarKeychain.remove(subject)
        return refreshToken
    }

    func calendarList() async throws -> [GoogleCalendarListEntry] {
        let (items, _) = try await pages("users/me/calendarList", [
            .init(name: "fields", value: "nextPageToken,items(id,summary,summaryOverride,primary,accessRole)")
        ], type: GoogleCalendarListEntry.self)
        return items.sorted { ($0.primary != true ? 1 : 0, $0.title, $0.id) < ($1.primary != true ? 1 : 0, $1.title, $1.id) }
    }

    func snapshot(calendar: GoogleCalendarListEntry, now: Date) async throws -> GoogleCalendarSnapshot {
        let end = now + 7 * 3600
        let date = ISO8601DateFormatter()
        let (events, _) = try await pages(eventPath(calendar.id), [
            .init(name: "singleEvents", value: "true"),
            .init(name: "timeMin", value: date.string(from: now - 60)),
            .init(name: "timeMax", value: date.string(from: end)),
            .init(name: "fields", value: "nextPageToken,items(\(GoogleCalendarEvent.fields))")
        ], type: GoogleCalendarEvent.self)
        let credential = try account()
        return .init(calendar: calendar, events: events,
                     meetings: events.compactMap { $0.meeting(calendar: calendar, credential: credential) },
                     coveredUntil: end, readAt: now)
    }

    func changes(calendar: String, since token: String?) async throws -> (token: String, changed: Bool, cancelled: Set<String>) {
        var query: [URLQueryItem] = [
            .init(name: "singleEvents", value: "false"), .init(name: "showDeleted", value: "true"),
            .init(name: "maxResults", value: "2500"),
            .init(name: "fields", value: "nextPageToken,nextSyncToken,items(id,status)")
        ]
        if let token { query.append(.init(name: "syncToken", value: token)) }
        let (items, next) = try await pages(eventPath(calendar), query, type: Change.self)
        guard let next else { throw GoogleCalendarError.invalidResponse }
        return (next, !items.isEmpty, Set(items.filter { $0.status == "cancelled" }.map(\.id)))
    }

    func respond(calendarID: String, eventID: String, with response: Meeting.Response) async throws -> GoogleCalendarEvent {
        guard response != .needsAction else { throw GoogleCalendarError.invalidResponse }
        let credential = try account()
        guard credential.canRespond else { throw GoogleCalendarError.permission }
        let calendar: GoogleCalendarListEntry = try await get("users/me/calendarList/" + Self.segment(calendarID))
        guard calendar.id == calendarID, calendar.primary == true, calendar.canWrite else { throw GoogleCalendarError.permission }
        let path = eventPath(calendarID) + "/" + Self.segment(eventID)
        let event: GoogleCalendarEvent = try await get(path)
        guard event.id == eventID, let attendee = event.attendee(in: calendar, credential: credential),
              let etag = event.etag, let email = attendee.email, event.start?.instant != nil,
              event.end?.instant.map({ $0 > Date() }) == true else { throw GoogleCalendarError.permission }
        if attendee.response == response { return event }
        let body = try JSONSerialization.data(withJSONObject: [
            "attendeesOmitted": true,
            "attendees": [["email": email, "responseStatus": response.rawValue]]
        ])
        // A timeout can follow a successful write. Confirm through the attendee's exact event copy.
        do {
            _ = try await api(path, query: [.init(name: "sendUpdates", value: "all"),
                                           .init(name: "conferenceDataVersion", value: "1"),
                                           .init(name: "supportsAttachments", value: "true")],
                              method: "PATCH", body: body, etag: etag)
        } catch {
            if Task.isCancelled { throw error }
            if let actual: GoogleCalendarEvent = try? await get(path),
               actual.attendee(in: calendar, credential: credential)?.response == response { return actual }
            throw error
        }
        let confirmed: GoogleCalendarEvent = try await get(path)
        guard confirmed.attendee(in: calendar, credential: credential)?.response == response else {
            throw GoogleCalendarError.conflict
        }
        return confirmed
    }

    func normalize(_ event: GoogleCalendarEvent, in calendar: GoogleCalendarListEntry) throws -> Meeting? {
        event.meeting(calendar: calendar, credential: try account())
    }

    private func get<T: Decodable>(_ path: String) async throws -> T {
        try JSONDecoder().decode(T.self, from: await api(path))
    }

    private func pages<T: Decodable>(_ path: String, _ query: [URLQueryItem], type: T.Type) async throws -> ([T], String?) {
        var items: [T] = []
        var cursor: String?
        var seen = Set<String>()
        repeat {
            try Task.checkCancellation()
            var params = query
            if let cursor { params.append(.init(name: "pageToken", value: cursor)) }
            let page = try JSONDecoder().decode(ListPage<T>.self, from: await api(path, query: params))
            items += page.items ?? []
            cursor = page.nextPageToken
            if let cursor, !seen.insert(cursor).inserted { throw GoogleCalendarError.invalidResponse }
            if cursor == nil { return (items, page.nextSyncToken) }
        } while cursor != nil
        return (items, nil)
    }

    private func eventPath(_ calendar: String) -> String { "calendars/" + Self.segment(calendar) + "/events" }

    private static func segment(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_~")) ?? ""
    }

    private func api(_ path: String, query: [URLQueryItem] = [], method: String = "GET",
                     body: Data? = nil, etag: String? = nil) async throws -> Data {
        var url = URLComponents(string: "https://www.googleapis.com/calendar/v3/")!
        url.percentEncodedPath += path
        if !query.isEmpty { url.queryItems = query }
        guard let endpoint = url.url else { throw GoogleCalendarError.invalidResponse }
        var request = URLRequest(url: endpoint)
        request.httpMethod = method
        request.httpBody = body
        if let body, !body.isEmpty { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-Match") }
        let token = try await accessToken()
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        do {
            return try await send(request)
        } catch GoogleCalendarError.authorization {
            if access?.token == token { access = nil }
            // Only reads can be replayed automatically.
            guard method == "GET" else { throw GoogleCalendarError.authorization }
            request.setValue("Bearer " + (try await accessToken()), forHTTPHeaderField: "Authorization")
            return try await send(request)
        }
    }

    private func accessToken() async throws -> String {
        try Task.checkCancellation()
        if let access, access.expiry > Date() + 60 { return access.token }
        if let refreshing { return try await refreshing.value.accessToken }
        let client = client
        let credential = try account()
        let task = Task {
            try await GoogleCalendarOAuth.requestToken(client, fields: [
                "refresh_token": credential.refreshToken, "grant_type": "refresh_token"
            ])
        }
        refreshing = task
        defer { refreshing = nil }
        let token: GoogleCalendarToken
        do {
            token = try await task.value
        } catch GoogleCalendarError.revoked {
            self.credential = nil
            access = nil
            try? GoogleCalendarKeychain.removeIfCurrent(credential)
            throw GoogleCalendarError.revoked
        }
        access = (token.accessToken, Date() + Double(token.expiresIn))
        try Task.checkCancellation()
        return token.accessToken
    }
}
