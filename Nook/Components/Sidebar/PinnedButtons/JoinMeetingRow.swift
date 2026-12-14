// Licensed under GPL-3.0. See LICENSE.

import SwiftUI
import NookDesign
import NookSettings
import NookUI
import NookWeb

struct LiveActivitiesSidebar: View {
    let spaceID: UUID

    @Environment(TabsController.self) private var tabs
    @Environment(BrowserWindowState.self) private var window
    @Environment(\.nookSettings) private var settings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expandedID: String?
    private let calendar = LiveCalendar.shared

    var body: some View {
        let eligible = !window.isIncognito && window.spaceID == spaceID && tabs.space(spaceID)?.isAgent == false
        let rows = eligible ? calendar.rows : []
        Group {
            if !rows.isEmpty {
                SidebarGroup(calendarGroupTitle(for: rows), systemImage: "calendar",
                             isGrouped: settings.groupLiveCalendarEvents) {
                    ViewThatFits(in: .vertical) {
                        meetingRows(rows).fixedSize(horizontal: false, vertical: true)
                        ScrollView { meetingRows(rows) }
                            .scrollIndicators(.hidden)
                    }
                    .frame(maxHeight: 260, alignment: .top)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .transition(reduceMotion ? .identity : .opacity)
            }
        }
        .animation(reduceMotion || !eligible ? nil : .easeInOut(duration: 0.18), value: rows.map(\.id))
        .onChange(of: rows.map(\.id)) { _, ids in
            if let expandedID, !ids.contains(expandedID) { self.expandedID = nil }
        }
    }

    private func calendarGroupTitle(for rows: [LiveMeetingSchedule.Row]) -> LocalizedStringKey {
        var local = Calendar.current
        local.timeZone = calendar.timeZone
        let now = Date()
        let today = rows.allSatisfy { row in
            row.minutesToStart == nil || local.isDate(row.meeting.start, inSameDayAs: now)
        }
        return today ? "Today" : "Calendar"
    }

    private func meetingRows(_ rows: [LiveMeetingSchedule.Row]) -> some View {
        VStack(spacing: NookDesign.Spacing.rowGap) {
            ForEach(rows) { row in
                LiveMeetingCard(row: row, spaceID: spaceID, expanded: expandedID == row.id) {
                    withAnimation(reduceMotion ? nil : NookDesign.Motion.spring) {
                        expandedID = expandedID == row.id ? nil : row.id
                    }
                }
                .transition(reduceMotion ? .identity : .offset(y: -4).combined(with: .opacity))
            }
        }
    }
}

private struct LiveMeetingCard: View {
    let row: LiveMeetingSchedule.Row
    let spaceID: UUID
    let expanded: Bool
    let toggleDetails: () -> Void

    @Environment(TabsController.self) private var tabs
    @Environment(BrowserWindowState.self) private var window
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false
    @State private var showGuests = false
    @State private var showAttachments = false
    private let calendar = LiveCalendar.shared
    private let headerHeight = NookDesign.Tab.height + NookDesign.Spacing.xs
    private let detailInset = NookDesign.Size.favicon + 2 * NookDesign.Spacing.xs

    private var meeting: Meeting { row.meeting }
    private var eligible: Bool {
        !window.isIncognito && window.spaceID == spaceID && tabs.space(spaceID)?.isAgent == false
    }

    private var title: String { meeting.title.isEmpty ? "Meeting" : meeting.title }

    var body: some View {
        VStack(spacing: 0) {
            summary
            if expanded { details.transition(reduceMotion ? .identity : .opacity) }
        }
        .background(hovering || expanded ? NookDesign.Surface.fill : .clear,
                    in: NookDesign.Radius.shape(NookDesign.Radius.md))
        .overlay {
            if expanded {
                NookDesign.Radius.shape(NookDesign.Radius.md)
                    .strokeBorder(.primary.opacity(0.12), lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .clipShape(NookDesign.Radius.shape(NookDesign.Radius.md))
        .onHoverTracking { hovering = $0 }
        .contextMenu {
            Button("Hide This Meeting") { if eligible { calendar.hide(meeting.id) } }
            Button("Turn Off Live Calendar") { if eligible { calendar.turnOff() } }
        }
    }

    private var narrowSidebar: Bool { window.sidebarContentWidth < 190 }

    private var summary: some View {
        let link = meeting.conferenceURL
        let showsJoin = link != nil
        let separateTime = expanded && narrowSidebar && showsJoin
        return ZStack(alignment: .topTrailing) {
            Button(action: toggleDetails) {
                VStack(alignment: .leading, spacing: NookDesign.Spacing.xxs) {
                    HStack(alignment: .top, spacing: NookDesign.Spacing.xs) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(NookDesign.Font.micro)
                            .foregroundStyle(.secondary)
                            .frame(width: NookDesign.Size.favicon, height: headerHeight)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(title)
                                .font(NookDesign.Tab.font)
                                .lineLimit(expanded ? 4 : 1)
                                .fixedSize(horizontal: false, vertical: true)
                            if !separateTime { timeAndStatus }
                        }
                        .padding(.vertical, NookDesign.Spacing.xxs)
                        .frame(maxWidth: .infinity, minHeight: headerHeight, alignment: .leading)
                    }
                    .padding(.trailing, showsJoin ? joinWidth + NookDesign.Spacing.xxs : 0)
                    if separateTime {
                        timeAndStatus
                            .padding(.leading, NookDesign.Size.favicon + NookDesign.Spacing.xs)
                            .padding(.bottom, NookDesign.Spacing.xs)
                    }
                }
                .padding(.horizontal, NookDesign.Spacing.xs)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(title)
            .accessibilityLabel(title)
            .accessibilityValue("\(timeRange), \(status), \(expanded ? "Expanded" : "Collapsed")")
            .accessibilityHint(expanded ? "Hide meeting details" : "Show meeting details")

            if let link { joinButton(for: link).padding(.trailing, NookDesign.Spacing.xs) }
        }
    }

    private let joinWidth: CGFloat = 40

    private func joinButton(for link: URL) -> some View {
        let hasTab = tabs.googleMeetTab(for: link, in: window) != nil
        let buttonLabel: LocalizedStringKey = hasTab ? "Open" : "Join"
        let actionLabel: LocalizedStringKey = hasTab ? "Open \(title)" : "Join \(title)"
        return Button(action: join) {
            Text(buttonLabel)
                .font(NookDesign.Font.secondary.weight(.semibold))
                .foregroundStyle(colorScheme == .dark ? Color.black : Color.white)
                .frame(width: joinWidth, height: NookDesign.Size.addressButton)
                .background(callColor, in: NookDesign.Radius.shape(NookDesign.Radius.sm))
                .contentShape(NookDesign.Radius.shape(NookDesign.Radius.sm))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(actionLabel)
        .help(actionLabel)
        .frame(height: headerHeight)
    }

    private var timeAndStatus: some View {
        ViewThatFits(in: .horizontal) {
            metadata(timeRange, status)
            metadata(timeRange, compactStatus)
            if expanded {
                VStack(alignment: .leading, spacing: 1) {
                    Text(timeRange).foregroundStyle(.secondary)
                    statusText(compactStatus)
                }
            } else {
                metadata(startTime, compactStatus)
                statusText(compactStatus)
            }
        }
        .font(NookDesign.Font.caption)
        .monospacedDigit()
        .accessibilityHidden(true)
    }

    private func metadata(_ time: String, _ status: String) -> some View {
        HStack(spacing: NookDesign.Spacing.sm) {
            Text(time).foregroundStyle(.secondary)
            statusText(status)
        }
        .fixedSize()
    }

    private func statusText(_ status: String) -> some View {
        Text(status).foregroundStyle(row.minutesToStart == nil ? AnyShapeStyle(callColor) : AnyShapeStyle(.secondary))
    }

    private var callColor: Color {
        colorScheme == .dark ? Color(red: 0.73, green: 0.89, blue: 0.79)
                             : Color(red: 0.16, green: 0.33, blue: 0.24)
    }

    private var status: String { row.minutesToStart.map { "In \($0) min" } ?? "In progress" }
    private var compactStatus: String { row.minutesToStart.map { "In \($0)m" } ?? "Now" }

    private var details: some View {
        VStack(alignment: .leading, spacing: NookDesign.Spacing.sm) {
            if let location = meeting.location, !location.isEmpty,
               !([meeting.conferenceURL].compactMap { $0 } + meeting.alternateConferenceURLs)
                    .contains(where: { $0.absoluteString == location }) {
                Label(location, systemImage: "location")
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            if !meeting.guests.isEmpty { guests }
            if !meeting.attachments.isEmpty { attachments }
            if !meeting.alternateConferenceURLs.isEmpty {
                Menu("Other ways to join") {
                    ForEach(meeting.alternateConferenceURLs, id: \.self) { link in
                        Button("Join via \(link.host ?? "video")") { open(link) }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            if let original = meeting.originalURL {
                Button {
                    guard eligible else { return }
                    if original.scheme == "calshow" { NSWorkspace.shared.open(original) }
                    else { open(original) }
                } label: {
                    Label(original.scheme == "calshow" ? "Open Day in Calendar" : "Open in Google Calendar",
                          systemImage: "arrow.up.right")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.link)
            }
            if let response = meeting.response { rsvp(response) }
        }
        .font(NookDesign.Font.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, narrowSidebar ? NookDesign.Spacing.md : detailInset)
        .padding(.trailing, NookDesign.Spacing.md)
        .padding(.bottom, NookDesign.Spacing.md)
    }

    private var guests: some View {
        VStack(alignment: .leading, spacing: NookDesign.Spacing.xs) {
            HStack(spacing: NookDesign.Spacing.xs) {
                Text(meeting.guests.count == 1 ? "1 guest" : "\(meeting.guests.count) guests")
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if meeting.guests.count > 3 {
                    Button("+\(meeting.guests.count - 3) more") { showGuests.toggle() }
                        .buttonStyle(.link)
                        .fixedSize(horizontal: true, vertical: false)
                        .accessibilityLabel("Show all \(meeting.guests.count) guests")
                        .popover(isPresented: $showGuests, arrowEdge: .trailing) {
                            ScrollView {
                                guestList(count: meeting.guests.count, multiline: true)
                                    .padding(NookDesign.Spacing.lg)
                            }
                            .frame(width: 260, height: min(CGFloat(meeting.guests.count) * 28 + 24, 240))
                            .font(NookDesign.Font.caption)
                        }
                }
            }
            guestList(count: min(3, meeting.guests.count))
        }
    }

    private func guestList(count: Int, multiline: Bool = false) -> some View {
        LazyVStack(alignment: .leading, spacing: NookDesign.Spacing.xxs) {
            ForEach(0..<count, id: \.self) { index in
                let guest = meeting.guests[index]
                HStack(spacing: NookDesign.Spacing.xs) {
                    let initials = guest.name.split(separator: " ").prefix(2).compactMap(\.first)
                    Text(String(initials).uppercased())
                        .font(NookDesign.Font.micro)
                        .frame(width: 18, height: 18)
                        .background(NookDesign.Surface.fill, in: Circle())
                        .accessibilityHidden(true)
                    Text(guest.name)
                        .lineLimit(multiline ? 2 : 1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(guest.name)
                    if let response = guest.response {
                        Image(systemName: response.guestSymbol)
                            .foregroundStyle(response == .accepted ? AnyShapeStyle(callColor) : AnyShapeStyle(.secondary))
                            .frame(width: NookDesign.Size.spaceIcon)
                            .help(response.guestLabel)
                            .accessibilityLabel(response.guestLabel)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private var attachments: some View {
        VStack(alignment: .leading, spacing: NookDesign.Spacing.xxs) {
            let count = showAttachments ? meeting.attachments.count : min(3, meeting.attachments.count)
            ForEach(0..<count, id: \.self) { index in
                let attachment = meeting.attachments[index]
                Button { open(attachment.url) } label: {
                    Label(attachment.title, systemImage: "paperclip").lineLimit(1)
                }
                .buttonStyle(.link)
            }
            if meeting.attachments.count > 3 {
                Button(showAttachments ? "Show fewer attachments" : "Show all attachments") { showAttachments.toggle() }
                    .buttonStyle(.link)
            }
        }
    }

    private func rsvp(_ selected: Meeting.Response) -> some View {
        let pending = calendar.google.replying.contains(meeting.id)
        return VStack(alignment: .leading, spacing: NookDesign.Spacing.xs) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: NookDesign.Spacing.xs) {
                    Text("Going?").foregroundStyle(.secondary)
                    responseButtons(selected, pending: pending)
                }
                .fixedSize()
                VStack(alignment: .leading, spacing: NookDesign.Spacing.xxs) {
                    Text("Going?").foregroundStyle(.secondary)
                    responseButtons(selected, pending: pending)
                }
            }
            if pending { Text("Sending response…").foregroundStyle(.secondary) }
            if calendar.google.replyErrors.contains(meeting.id) {
                Text("Could not confirm your response. Try again.").foregroundStyle(.secondary)
            }
        }
    }

    private func responseButtons(_ selected: Meeting.Response, pending: Bool) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: NookDesign.Spacing.xxs) {
                responseButton(.accepted, selected: selected, pending: pending)
                responseButton(.declined, selected: selected, pending: pending)
                responseButton(.tentative, selected: selected, pending: pending)
            }
            .fixedSize()
            VStack(alignment: .leading, spacing: NookDesign.Spacing.xxs) {
                HStack(spacing: NookDesign.Spacing.xxs) {
                    responseButton(.accepted, selected: selected, pending: pending)
                    responseButton(.declined, selected: selected, pending: pending)
                }
                responseButton(.tentative, selected: selected, pending: pending)
            }
        }
    }

    private func responseButton(_ response: Meeting.Response, selected: Meeting.Response, pending: Bool) -> some View {
        Button(response.label) {
            guard eligible else { return }
            calendar.google.respond(meeting.id, response: response)
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .tint(selected == response ? Color.accentColor : nil)
        .accessibilityAddTraits(selected == response ? .isSelected : [])
        .disabled(pending)
    }

    private var timeFormat: Date.FormatStyle {
        var format = Date.FormatStyle().hour().minute()
        format.timeZone = calendar.timeZone
        return format
    }

    private var startTime: String { meeting.start.formatted(timeFormat) }

    private var timeRange: String {
        var local = Calendar.current
        local.timeZone = calendar.timeZone
        let sameDay = local.isDate(meeting.start, inSameDayAs: meeting.end)
        let endFormat = sameDay ? timeFormat : timeFormat.weekday(.abbreviated).month(.abbreviated).day()
        return "\(startTime) – \(meeting.end.formatted(endFormat))"
    }

    private func join() {
        // A refresh can replace a link between SwiftUI layout and the button action.
        guard eligible,
              let link = calendar.rows.first(where: { $0.id == row.id })?.meeting.conferenceURL else { return }
        tabs.openConference(link, in: window)
    }

    private func open(_ url: URL) {
        guard eligible,
              url.scheme?.lowercased() == "https", url.user == nil, url.password == nil else { return }
        tabs.open(url: url, in: window, placement: .newTab)
    }
}

private extension Meeting.Response {
    var guestLabel: String {
        switch self {
        case .accepted: "Accepted"
        case .declined: "Declined"
        case .tentative: "Tentative"
        case .needsAction: "No reply"
        }
    }

    var guestSymbol: String {
        switch self {
        case .accepted: "checkmark.circle"
        case .declined: "xmark.circle"
        case .tentative: "questionmark.circle"
        case .needsAction: "clock"
        }
    }

    var label: String {
        switch self {
        case .accepted: "Yes"
        case .declined: "No"
        case .tentative: "Maybe"
        case .needsAction: "Awaiting reply"
        }
    }
}
