// Licensed under GPL-3.0. See LICENSE.

import AppKit
import NookSettings
import NookWeb
import OSLog

@MainActor
@Observable
final class LiveCalendar {
    static let shared = LiveCalendar()

    let google = GoogleLiveCalendar()

    private(set) var access: MacCalendarAccess = .unknown
    private(set) var calendars: [LiveCalendarListEntry] = []
    private(set) var rows: [LiveMeetingSchedule.Row] = []
    private(set) var favoriteMeetings: [Meeting] = []
    private(set) var favoriteNow = Date()
    private(set) var isConnecting = false

    @ObservationIgnored private var settings: NookSettingsService?
    @ObservationIgnored private var source: MacCalendarSource?
    @ObservationIgnored private var verificationRoot: URL?
    @ObservationIgnored private var config = LiveCalendarSettings()
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var ready = false
    @ObservationIgnored private var hasWindow = false
    @ObservationIgnored private var hasFavorite = false
    @ObservationIgnored private var settingsDemand = false
    @ObservationIgnored private var lastTimeZone = TimeZone.current
    private(set) var timeZone = TimeZone.current
    @ObservationIgnored private var hidden = LiveCalendarHiddenMeetings()
    @ObservationIgnored private var snapshot: MacCalendarSnapshot?
    @ObservationIgnored private var loadedCards = false
    @ObservationIgnored private var loadedFavorite = false
    @ObservationIgnored private var readTask: Task<Void, Never>?
    @ObservationIgnored private var changeTask: Task<Void, Never>?
    @ObservationIgnored private var transition: Task<Void, Never>?
    @ObservationIgnored private var favoriteClock: Task<Void, Never>?
    @ObservationIgnored private var needsRead = false
    @ObservationIgnored private var generation = 0

    private static let log = Logger(subsystem: "ee.qdo.nook", category: "LiveActivities")
    private var wantsCards: Bool { ready && hasWindow && config.enabled && config.macOSConnected }
    private var wantsFavorite: Bool { ready && hasWindow && hasFavorite }
    private var wantsSource: Bool { wantsCards || wantsFavorite || (settingsDemand && config.macOSConnected) }

    func configure(settings: NookSettingsService, verificationRoot: URL?) {
        guard self.settings == nil else { return }
        self.settings = settings
        self.verificationRoot = verificationRoot
        source = MacCalendarSource(verificationRoot: verificationRoot)
        // Resolve legacy preferences before Settings or MCP can write the new value.
        access = MacCalendarSource.access(verificationRoot: verificationRoot)
        settings.migrateLiveCalendar(macOSAuthorized: verificationRoot == nil && access == .granted)
        config = settings.liveCalendar
        hidden = LiveCalendarHiddenMeetings(expirations: settings.hiddenLiveMeetings)
        google.configure(settings: settings, client: verificationRoot == nil ? .bundled() : nil) { [weak self] in
            self?.project()
        }
        // Explicit settings changes project synchronously through the same path for UI and MCP.
        observers.append(NotificationCenter.default.addObserver(forName: NookSettingsService.liveCalendarDidChange,
                                                                 object: settings, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.settingsChanged() }
        })
    }

    func start(hasWindow: Bool, hasFavorite: Bool) {
        guard !ready else { return }
        Self.log.info("First usable browser surface")
        ready = true
        access = MacCalendarSource.access(verificationRoot: verificationRoot)
        self.hasWindow = hasWindow
        self.hasFavorite = hasFavorite
        reconcile()
    }

    func updateDemand(hasWindow: Bool, hasFavorite: Bool) {
        guard self.hasWindow != hasWindow || self.hasFavorite != hasFavorite else { return }
        self.hasWindow = hasWindow
        self.hasFavorite = hasFavorite
        reconcile()
    }

    func activate() {
        refresh()
        google.activate()
    }

    func refresh() {
        guard ready || settingsDemand else { return }
        let zone = TimeZone.current
        if lastTimeZone != zone { lastTimeZone = zone; timeZone = zone }
        let current = MacCalendarSource.access(verificationRoot: verificationRoot)
        if current != access {
            access = current
            invalidate()
        }
        project()
        if access == .granted, wantsSource {
            if readTask != nil { needsRead = true } else { read() }
        }
    }

    func favoriteHovered() {
        guard wantsFavorite else { return }
        let now = Date()
        favoriteNow = now
        if let end = snapshot?.coveredUntil, end > now + 6 * 3600 { return }
        refresh()
    }

    func showSettings(_ visible: Bool) {
        guard settingsDemand != visible else { return }
        settingsDemand = visible
        if visible { refresh() }
        reconcile()
    }

    func connect(enable: Bool) {
        guard !isConnecting, let source, let settings else { return }
        // TCC is reached only from a Settings or Favorite button.
        if enable {
            var value = settings.liveCalendar
            value.macOSConnected = true
            value.enabled = true
            if value.macOSCalendarIDs == nil, !config.macOSConnected { value.macOSCalendarIDs = [] }
            settings.liveCalendar = value
        }
        isConnecting = true
        Task {
            let access = await source.requestAccess()
            isConnecting = false
            self.access = access
            refresh()
        }
    }

    func openPrivacySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") else { return }
        NSWorkspace.shared.open(url)
    }

    func selectCalendar(_ id: String, selected: Bool) {
        guard let settings else { return }
        var config = settings.liveCalendar
        var ids = Set(config.macOSCalendarIDs ?? calendars.map(\.id))
        if selected { ids.insert(id) } else { ids.remove(id) }
        config.macOSCalendarIDs = ids.sorted()
        settings.liveCalendar = config
    }

    func turnOff() {
        guard let settings else { return }
        settings.liveCalendar.enabled = false
    }

    func hide(_ id: String) {
        guard let meeting = rows.first(where: { $0.id == id })?.meeting else { return }
        hidden.hide(meeting, matches: config.googleCalendarMatches ?? [:])
        settings?.hiddenLiveMeetings = hidden.expirations
        project()
    }

    var connectionStatus: String {
        if google.status == .connected || google.status == .authorizationRequired { return google.status.rawValue }
        guard config.macOSConnected else {
            return config.googleSubject != nil ? google.status.rawValue : "needsConnection"
        }
        switch access {
        case .granted: return "connected"
        case .unknown: return "needsConnection"
        case .denied: return "permissionDenied"
        }
    }

    private func settingsChanged() {
        guard let latest = settings?.liveCalendar, config != latest else { return }
        let previous = config
        config = latest
        if previous.macOSConnected != latest.macOSConnected || previous.macOSCalendarIDs != latest.macOSCalendarIDs {
            invalidate()
        }
        let leadOnly = previous.enabled == latest.enabled && previous.macOSConnected == latest.macOSConnected &&
            previous.macOSCalendarIDs == latest.macOSCalendarIDs && previous.googleSubject == latest.googleSubject &&
            previous.googleCalendarIDs == latest.googleCalendarIDs && previous.googleCalendarMatches == latest.googleCalendarMatches
        reconcile(updateGoogle: !leadOnly)
    }

    private func reconcile(updateGoogle: Bool = true) {
        if updateGoogle {
            let cards = ready && hasWindow && config.enabled
            google.apply(active: cards || settingsDemand, cards: cards)
        }
        // Lead-only changes reuse the data and any in-flight read.
        if !wantsSource, readTask != nil || snapshot != nil {
            invalidate()
        }
        project()
        updateFavoriteClock()
        if snapshot == nil || (wantsCards && !loadedCards) || (wantsFavorite && !loadedFavorite) { read() }
    }

    private func invalidate() {
        generation += 1
        readTask?.cancel()
        readTask = nil
        changeTask?.cancel()
        changeTask = nil
        needsRead = false
        snapshot = nil
        if !wantsSource || access != .granted {
            if !calendars.isEmpty { calendars = [] }
            if let source { Task { await source.stopObserving() } }
        }
    }

    private func read() {
        guard let source, wantsSource, access == .granted else { return }
        if readTask != nil { return }
        let generation = generation
        let wantsCards = wantsCards
        let wantsFavorite = wantsFavorite
        let ids = config.macOSCalendarIDs
        Self.log.info("Calendar source read")
        readTask = Task(priority: .utility) { [weak self] in
            let snapshot = await source.read(now: Date(), selectedIDs: ids,
                wantsCards: wantsCards, wantsFavorite: wantsFavorite) { [weak self] in
                Task { @MainActor in self?.sourceChanged() }
            }
            guard let self, !Task.isCancelled, self.generation == generation else { return }
            self.readTask = nil
            if let snapshot {
                self.snapshot = snapshot
                self.loadedCards = wantsCards
                self.loadedFavorite = wantsFavorite
                if self.calendars != snapshot.calendars { self.calendars = snapshot.calendars }
            } else {
                self.access = MacCalendarSource.access(verificationRoot: self.verificationRoot)
                if self.access != .granted { self.invalidate() }
            }
            self.project()
            if self.needsRead || wantsCards != self.wantsCards || wantsFavorite != self.wantsFavorite {
                self.needsRead = false
                self.read()
            }
        }
    }

    private func sourceChanged() {
        guard wantsSource else { return }
        changeTask?.cancel()
        changeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let self else { return }
            self.changeTask = nil
            if self.readTask != nil { self.needsRead = true } else { self.refresh() }
        }
    }

    private func project() {
        let now = Date()
        let current = now.timeIntervalSinceReferenceDate
        let suppression = settings?.suppressedCalendarCopies ?? [:]
        let activeSuppression = suppression.filter { $0.value > current }
        if activeSuppression != suppression { settings?.suppressedCalendarCopies = activeSuppression }
        let showsCards = ready && hasWindow && config.enabled
        let previousHides = hidden.expirations
        let projection = LiveCalendarProjection(macMeetings: showsCards ? snapshot?.meetings ?? [] : [],
                                                 googleSnapshots: showsCards ? google.snapshots : [],
                                                 at: now, leadMinutes: config.lead.rawValue,
                                                 matches: config.googleCalendarMatches ?? [:],
                                                 suppressed: activeSuppression, hidden: &hidden)
        if previousHides != hidden.expirations { settings?.hiddenLiveMeetings = hidden.expirations }
        if rows != projection.rows {
            rows = projection.rows
            if verificationRoot != nil {
                let inProgress = rows.count(where: { $0.minutesToStart == nil })
                Self.log.info("Verification calendar rows: \(self.rows.count, privacy: .public); in progress: \(inProgress, privacy: .public)")
            }
        }
        let favorites = wantsFavorite ? snapshot?.favoriteMeetings ?? [] : []
        if favoriteMeetings != favorites { favoriteMeetings = favorites }
        transition?.cancel()
        transition = nil
        let refreshAt = wantsCards ? snapshot.map { $0.coveredUntil - 600 } : nil
        if let refreshAt, refreshAt <= now { read() }
        let next = [projection.nextTransition, refreshAt.flatMap { $0 > now ? $0 : nil }].compactMap { $0 }.min()
        guard let next else { return }
        transition = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            self?.project()
        }
    }

    private func updateFavoriteClock() {
        if !wantsFavorite {
            favoriteClock?.cancel()
            favoriteClock = nil
        } else if favoriteClock == nil {
            favoriteClock = Task { [weak self] in
                while !Task.isCancelled, let now = self?.tickFavoriteClock() {
                    let seconds = 60 - now.timeIntervalSince1970.truncatingRemainder(dividingBy: 60)
                    try? await Task.sleep(for: .seconds(seconds))
                }
            }
        }
    }

    private func tickFavoriteClock() -> Date {
        let now = Date()
        favoriteNow = now
        if let end = snapshot?.coveredUntil, end <= now + 3600 { read() }
        return now
    }
}
