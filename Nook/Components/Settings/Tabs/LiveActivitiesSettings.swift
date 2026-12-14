// Licensed under GPL-3.0. See LICENSE.

import NookSettings
import SwiftUI

struct SettingsLiveActivitiesTab: View {
    @Environment(\.nookSettings) private var settings
    private let calendar = LiveCalendar.shared

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section("Calendar") {
                Toggle("Live Calendar", isOn: $settings.liveCalendar.enabled)
                Toggle("Group calendar events", isOn: $settings.groupLiveCalendarEvents)
                Picker("Show card before meeting", selection: $settings.liveCalendar.lead) {
                    ForEach(LiveCalendarSettings.Lead.allCases, id: \.self) { value in
                        Text("\(value.rawValue) minutes").tag(value)
                    }
                }
            }
            Section("macOS Calendar") {
                if calendar.access == .denied {
                    Text("Allow Bark to access calendars in System Settings → Privacy & Security → Calendars.")
                        .foregroundStyle(.secondary)
                    Button("Open System Settings", action: calendar.openPrivacySettings)
                } else if calendar.access == .granted, settings.liveCalendar.macOSConnected {
                    if calendar.calendars.isEmpty {
                        Text("No calendars available").foregroundStyle(.secondary)
                    }
                    ForEach(calendar.calendars) { entry in
                        Toggle(isOn: Binding(
                            get: { settings.liveCalendar.macOSCalendarIDs?.contains(entry.id) ?? true },
                            set: { calendar.selectCalendar(entry.id, selected: $0) }
                        )) {
                            VStack(alignment: .leading) {
                                Text(entry.title)
                                Text(entry.account).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                } else {
                    Button("Connect macOS Calendar") { calendar.connect(enable: true) }
                        .disabled(calendar.isConnecting)
                }
            }
            Section("Google Calendar") {
                if calendar.google.available {
                    googleSettings
                } else {
                    Text("This build needs a Google Calendar OAuth client to connect directly.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { calendar.showSettings(true) }
        .onDisappear { calendar.showSettings(false) }
    }

    @ViewBuilder
    private var googleSettings: some View {
        let google = calendar.google
        if let message = google.connectionMessage { Text(message).foregroundStyle(.secondary) }
        if settings.liveCalendar.googleSubject == nil {
            Button("Connect Google Calendar") { google.connect(allowRSVP: false) }
                .disabled(google.connecting)
        } else {
            switch google.status {
            case .authorizationRequired:
                Text("Google Calendar access expired or was revoked.").foregroundStyle(.secondary)
                Button("Reconnect Google Calendar") { google.connect(allowRSVP: google.canRespond) }
                    .disabled(google.connecting)
            case .permissionDenied:
                Text("Google denied access to Calendar.").foregroundStyle(.secondary)
                Button("Reconnect Google Calendar") { google.connect(allowRSVP: false) }
                    .disabled(google.connecting)
            case .unavailable:
                Text("Waiting for Google Calendar").foregroundStyle(.secondary)
            case .connected, .needsConnection:
                EmptyView()
            }
            if google.status == .connected, !google.canRespond {
                Button("Allow responses to invitations") { google.connect(allowRSVP: true) }
                    .disabled(google.connecting)
            }
            ForEach(google.calendars) { entry in
                let selected = settings.liveCalendar.googleCalendarIDs?.contains(entry.id) == true
                Toggle(entry.title, isOn: Binding(get: { selected }, set: { google.select(entry.id, selected: $0) }))
                if selected, !calendar.calendars.isEmpty {
                    Picker("Same calendar in macOS", selection: Binding(
                        get: { settings.liveCalendar.googleCalendarMatches?[entry.id] },
                        set: { google.match(entry.id, macOSID: $0) }
                    )) {
                        Text("No match").tag(nil as String?)
                        ForEach(calendar.calendars) { item in
                            Text("\(item.title) (\(item.account))").tag(Optional(item.id))
                        }
                    }
                }
            }
            Button("Disconnect Google Calendar", role: .destructive, action: google.disconnect)
                .disabled(google.connecting)
        }
    }

}
