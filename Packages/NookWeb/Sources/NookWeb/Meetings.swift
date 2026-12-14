// Licensed under GPL-3.0. See LICENSE.
//
//  Meetings.swift
//  Nook
//
//  What a Google Calendar favorite shows of the person's macOS Calendar events: the countdown
//  under its icon, the Join row under the favorites and the hover timeline. Foundation only;
//  the app reads the events through EventKit.
//

import Foundation

/// One calendar event, as the favorites need it.
public struct Meeting: Identifiable, Equatable, Sendable {
    /// Unique per occurrence: a repeating event's occurrences share their event identifier.
    public let id: String
    public let title: String
    public let start: Date
    public let end: Date
    public let isAllDay: Bool
    public let conferenceURL: URL?

    public let alternateConferenceURLs: [URL]
    public let location: String?
    public let guests: [Guest]
    public let originalURL: URL?
    public let attachments: [Attachment]
    public let occurrence: Occurrence?
    public let response: Response?

    public struct Occurrence: Equatable, Sendable {
        public enum Source: Equatable, Sendable { case macOS, google }

        public let calendarID: String
        public let uid: String?
        public let originalStart: Date?
        public let source: Source

        public init(calendarID: String, uid: String?, originalStart: Date?, source: Source = .macOS) {
            self.calendarID = calendarID
            self.uid = uid
            self.originalStart = originalStart
            self.source = source
        }
    }

    public enum Response: String, Sendable {
        case accepted, declined, tentative, needsAction
    }

    public struct Guest: Equatable, Sendable {
        public let name: String
        public let response: Response?
        public init(name: String, response: Response?) { self.name = name; self.response = response }
    }

    public struct Attachment: Equatable, Sendable {
        public let title: String
        public let url: URL
        public init(title: String, url: URL) { self.title = title; self.url = url }
    }

    public init(id: String, title: String, start: Date, end: Date, isAllDay: Bool = false,
                conferenceURL: URL? = nil, alternateConferenceURLs: [URL] = [],
                location: String? = nil, guests: [Guest] = [], originalURL: URL? = nil,
                attachments: [Attachment] = [], occurrence: Occurrence? = nil, response: Response? = nil) {
        self.id = id
        self.title = title
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
        self.conferenceURL = conferenceURL
        self.alternateConferenceURLs = alternateConferenceURLs
        self.location = location
        self.guests = guests
        self.originalURL = originalURL
        self.attachments = attachments
        self.occurrence = occurrence
        self.response = response
    }
}

/// Recognizes meeting URLs from structured video links and calendar text.
public enum ConferenceLink {
    public static func find(url: URL?, location: String?, notes: String?) -> URL? {
        links(url: url, location: location, notes: notes).first
    }

    public static func links(video: [URL] = [], url: URL?, location: String?, notes: String?) -> [URL] {
        let candidates = video + (url.map { [$0] } ?? []) + [location, notes].compactMap { $0 }.flatMap(extract)
        var seen = Set<URL>()
        return candidates.filter { isCall($0) && seen.insert($0).inserted }
    }

    private static let token = try! NSRegularExpression(
        pattern: #"\bhref\s*=\s*(?:"([^"]+)"|'([^']+)')|((?<![A-Za-z0-9._:/@-])(?:[A-Za-z][A-Za-z0-9+.-]*://)?(?:[A-Za-z0-9-]+\.)+[A-Za-z]{2,}(?::[0-9]+)?/[^\s<>"']+)"#,
        options: .caseInsensitive)
    private static let entity = try! NSRegularExpression(pattern: #"&(?:#[xX][0-9A-Fa-f]+|#[0-9]+|amp|quot|apos|lt|gt|nbsp);"#)
    private static let trailing = CharacterSet(charactersIn: ".,;:!?)]}'\"*")

    private static func decodeEntities(_ text: String) -> String {
        var decoded = text
        for match in entity.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let range = Range(match.range, in: decoded) else { continue }
            let raw = decoded[range].dropFirst().dropLast()
            let named = ["amp": "&", "quot": "\"", "apos": "'", "lt": "<", "gt": ">", "nbsp": " "]
            if let replacement = named[String(raw)] {
                decoded.replaceSubrange(range, with: replacement)
            } else if raw.hasPrefix("#") {
                let digits = raw.dropFirst()
                let hexadecimal = digits.first?.lowercased() == "x"
                if let number = UInt32(hexadecimal ? digits.dropFirst() : digits, radix: hexadecimal ? 16 : 10),
                   let scalar = Unicode.Scalar(number) {
                    decoded.replaceSubrange(range, with: String(scalar))
                }
            }
        }
        return decoded
    }

    private static func extract(_ text: String) -> [URL] {
        let ns = text as NSString
        return token.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            let quoted = [match.range(at: 1), match.range(at: 2)].first { $0.location != NSNotFound }
            if let quoted { return URL(string: decodeEntities(ns.substring(with: quoted))) }
            var candidate = decodeEntities(ns.substring(with: match.range(at: 3)))
            while let last = candidate.unicodeScalars.last, trailing.contains(last) { candidate.removeLast() }
            if !candidate.contains("://") { candidate = "https://" + candidate }
            return URL(string: candidate)
        }
    }

    /// The meeting code is stable across account and other URL parameters.
    static func googleMeetCode(_ url: URL) -> Substring? {
        guard url.host?.lowercased() == "meet.google.com", isCall(url) else { return nil }
        return url.path.split(separator: "/").first
    }

    public static func isCall(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host?.lowercased() else { return false }
        let parts = url.path.split(separator: "/")
        func on(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }
        func route(_ component: String) -> Bool { parts.count == 2 && parts[0] == component }
        switch true {
        case host == "meet.google.com":
            return parts.count == 1 && parts[0].range(of: #"^[a-z]{3}-[a-z]{4}-[a-z]{3}$"#, options: .regularExpression) != nil
        case on("zoom.us"):
            return route("my") || (route("j") && parts[1].allSatisfy(\.isNumber))
        case host == "teams.microsoft.com":
            return route("meet") || (parts.count >= 3 && parts[0] == "l" && parts[1] == "meetup-join")
        case host == "teams.live.com":
            return route("meet")
        case on("webex.com"):
            return route("meet") || route("join") || (parts.count == 2 && parts[1] == "j.php" && url.query?.isEmpty == false)
        case host == "global.gotomeeting.com":
            return route("join") && parts[1].allSatisfy(\.isNumber)
        case host == "whereby.com":
            return parts.count == 1 && parts[0].range(of: #"^[A-Za-z0-9][A-Za-z0-9_-]*$"#, options: .regularExpression) != nil
                && !["download", "downloads", "login", "signin", "signup", "pricing", "about", "help", "blog", "product"].contains(parts[0].lowercased())
        default:
            return false
        }
    }
}

public struct LiveMeetingSchedule: Equatable, Sendable {
    public struct Row: Identifiable, Equatable, Sendable {
        public let meeting: Meeting
        public let minutesToStart: Int?
        public var id: String { meeting.id }
    }

    public let rows: [Row]
    public let nextTransition: Date?

    public init(meetings: [Meeting], at now: Date, leadMinutes: Int, hidden: Set<String>) {
        var rows: [Row] = []
        var next: Date?
        func schedule(_ date: Date) {
            if date > now, next.map({ date < $0 }) ?? true { next = date }
        }
        for meeting in meetings where !meeting.isAllDay && meeting.start < meeting.end && meeting.end > now &&
            !hidden.contains(meeting.id) &&
            (meeting.conferenceURL != nil || meeting.location?.isEmpty == false || !meeting.guests.isEmpty) {
            let appearance = meeting.start - Double(leadMinutes * 60)
            if appearance > now {
                schedule(appearance)
                continue
            }
            let seconds = meeting.start.timeIntervalSince(now)
            let minutes = seconds > 0 ? Int(ceil(seconds / 60)) : nil
            rows.append(Row(meeting: meeting, minutesToStart: minutes))
            schedule(meeting.end)
            if let minutes { schedule(meeting.start - Double((minutes - 1) * 60)) }
        }
        self.rows = rows.sorted {
            $0.meeting.start == $1.meeting.start ? $0.id < $1.id : $0.meeting.start < $1.meeting.start
        }
        self.nextTransition = next
    }
}

public enum MeetingBadge: Equatable, Sendable {
    case now
    case startsIn(minutes: Int)

    public var text: String {
        switch self {
        case .now: return "now"
        case .startsIn(let minutes): return "in \(minutes)m"
        }
    }
}

public enum Meetings {
    /// How long before a call's start the Join row appears.
    public static let joinLead: TimeInterval = 10 * 60
    private static let countdown: TimeInterval = 60 * 60

    /// "now" while a timed event runs, else the minutes to the next one within the hour, rounded
    /// up so each count lasts a minute and the last is "in 1m".
    public static func badge(_ meetings: [Meeting], at now: Date) -> MeetingBadge? {
        let timed = meetings.filter { !$0.isAllDay }
        if timed.contains(where: { $0.start <= now && now < $0.end }) { return .now }
        guard let next = timed.filter({ $0.start > now }).map(\.start).min(),
              next.timeIntervalSince(now) <= countdown else { return nil }
        return .startsIn(minutes: Int((next.timeIntervalSince(now) / 60).rounded(.up)))
    }

    /// The call to offer: a timed event with a call link, from `joinLead` before its start until
    /// its end and not hidden, the earliest start first.
    public static func joinable(_ meetings: [Meeting], at now: Date, hidden: Set<String> = []) -> Meeting? {
        meetings
            .filter { !$0.isAllDay && $0.conferenceURL != nil && !hidden.contains($0.id) }
            .filter { $0.start.addingTimeInterval(-joinLead) <= now && now < $0.end }
            .min { $0.start < $1.start }
    }
}

/// Events laid out on the hours from the current one, in hours from its start.
public struct MeetingTimeline: Equatable, Sendable {
    public struct Block: Equatable, Sendable {
        public let meeting: Meeting
        public let top: Double
        public let bottom: Double
        /// Overlapping events share the width: this one's column of `columns`.
        public let column: Int
        public let columns: Int
    }

    /// The start of each hour shown.
    public let hours: [Date]
    /// The current time, in hours from the first.
    public let now: Double
    public let blocks: [Block]
    public let allDay: [Meeting]

    public init(meetings: [Meeting], now: Date, calendar: Calendar = .current, span: Int = 6) {
        let start = calendar.dateInterval(of: .hour, for: now)?.start ?? now
        let end = start.addingTimeInterval(TimeInterval(span) * 3600)
        func hours(_ date: Date) -> Double { min(Double(span), max(0, date.timeIntervalSince(start) / 3600)) }

        self.hours = (0..<span).map { start.addingTimeInterval(TimeInterval($0) * 3600) }
        self.now = now.timeIntervalSince(start) / 3600
        allDay = meetings.filter { $0.isAllDay && $0.start < end && $0.end > start }

        let shown = meetings
            .filter { !$0.isAllDay && $0.start < end && $0.end > start }
            .map { (meeting: $0, top: hours($0.start), bottom: hours($0.end)) }
            .sorted { $0.top != $1.top ? $0.top < $1.top : $0.bottom > $1.bottom }

        var blocks: [Block] = []
        var cluster: [(meeting: Meeting, top: Double, bottom: Double, column: Int)] = []
        var columnEnds: [Double] = []
        func closeCluster() {
            blocks += cluster.map { Block(meeting: $0.meeting, top: $0.top, bottom: $0.bottom, column: $0.column, columns: columnEnds.count) }
            cluster = []
            columnEnds = []
        }
        for event in shown {
            if let reach = columnEnds.max(), event.top >= reach { closeCluster() }
            let column = columnEnds.firstIndex { $0 <= event.top } ?? columnEnds.count
            if column == columnEnds.count { columnEnds.append(event.bottom) } else { columnEnds[column] = event.bottom }
            cluster.append((event.meeting, event.top, event.bottom, column))
        }
        closeCluster()
        self.blocks = blocks
    }
}
