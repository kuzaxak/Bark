// Licensed under GPL-3.0. See LICENSE.

import AppKit
import NookWeb

/// Admits app-owned activities after the first usable surface of a visible regular window.
@MainActor
final class LiveActivities {
    static let shared = LiveActivities()

    private weak var tabs: TabsController?
    private weak var windows: WindowRegistry?
    private weak var host: ChromiumNativePageHost?
    private var observers: [NSObjectProtocol] = []
    private var workspaceObserver: NSObjectProtocol?
    private struct LegacyPaintProbe {
        weak var page: ChromiumPageNavigation?
        let document: Int
        let attempt: UUID
        let failures: Int
        var task: Task<Void, Never>?
        var painted = false
    }
    private var legacyProbes: [UUID: LegacyPaintProbe] = [:]
    private var probe: Task<Void, Never>?
    private var needsSurfaceCheck = false
    private var waitingForSurface = false
    private var hostReady = false
    private var admitted = false
    private let calendar = LiveCalendar.shared

    func configure(tabs: TabsController, windows: WindowRegistry, host: ChromiumNativePageHost, verificationRoot: URL?) {
        guard self.tabs == nil else { return }
        self.tabs = tabs
        self.windows = windows
        self.host = host
        calendar.configure(settings: tabs.settings, verificationRoot: verificationRoot)
        for event in [NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification,
                      NSWindow.didBecomeKeyNotification, NSApplication.didBecomeActiveNotification,
                      NSNotification.Name.NSSystemClockDidChange, NSNotification.Name.NSSystemTimeZoneDidChange] {
            observers.append(NotificationCenter.default.addObserver(forName: event, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.update()
                    if event == NSApplication.didBecomeActiveNotification || event == .NSSystemClockDidChange
                        || event == .NSSystemTimeZoneDidChange { self?.calendar.activate() }
                }
            })
        }
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                                                 object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.update(); self?.calendar.activate() }
        }
        observeDemand()
    }

    func startupCompleted() {
        hostReady = true
        update()
    }

    func windowPresented() {
        update()
    }

    func surfaceChanged() {
        guard waitingForSurface else { return }
        needsSurfaceCheck = true
        guard probe == nil else { return }
        probe = Task { [weak self] in
            guard let self else { return }
            while self.waitingForSurface && self.needsSurfaceCheck && !Task.isCancelled {
                self.needsSurfaceCheck = false
                if await self.tryAdmit() { break }
            }
            self.probe = nil
        }
    }

    private func observeDemand() {
        withObservationTracking {
            _ = demand
            if !admitted {
                _ = tabs?.settings.liveCalendar.enabled
                _ = windows?.allWindows.map(\.selectedItemID)
            }
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.observeDemand()
                self?.update()
            }
        }
    }

    private var visibleWindows: [BrowserWindowState] {
        guard let tabs else { return [] }
        return (windows?.allWindows ?? []).filter { state in
            !state.isIncognito && state.spaceID.flatMap(tabs.space)?.isAgent == false &&
                state.window?.isVisible == true && state.window?.occlusionState.contains(.visible) == true
        }.sorted { ($0.id == windows?.activeWindowId ? 0 : 1, $0.id.uuidString) <
                   ($1.id == windows?.activeWindowId ? 0 : 1, $1.id.uuidString) }
    }

    private var demand: (hasWindow: Bool, hasFavorite: Bool) {
        let visible = visibleWindows
        guard let tabs else { return (false, false) }
        let favorite = visible.contains { window in
            guard window.isSidebarVisible, let spaceID = window.spaceID else { return false }
            return LiveFavorites.showsMeetings(inSpace: spaceID, window: window, tabs: tabs)
        }
        return (!visible.isEmpty, favorite)
    }

    private func update() {
        let demand = demand
        if admitted {
            calendar.updateDemand(hasWindow: demand.hasWindow, hasFavorite: demand.hasFavorite)
            return
        }
        waitingForSurface = hostReady && demand.hasWindow &&
            (tabs?.settings.liveCalendar.enabled == true || demand.hasFavorite)
        if waitingForSurface { surfaceChanged() } else { clearLegacyProbes() }
    }

    private func tryAdmit() async -> Bool {
        guard let tabs, let host else { return false }
        for window in visibleWindows {
            let selected = window.selectedItemID
            let space = window.spaceID
            if host.replacedEmptySpaceSelection(in: window) || tabs.showsPageElsewhere(in: window) {
                try? await Task.sleep(for: .milliseconds(40))
                guard waitingForSurface, visibleWindows.contains(where: { $0 === window }), window.spaceID == space,
                      window.selectedItemID == selected,
                      host.replacedEmptySpaceSelection(in: window) || tabs.showsPageElsewhere(in: window) else { continue }
                return admit()
            }
            guard let page = tabs.selectedSession(in: window)?.navigation as? ChromiumPageNavigation,
                  host.isNativeSelection(page, in: window) else { continue }
            let document = page.liveActivitiesDocument
            let loading = page.state.isLoading
            guard !page.liveActivitiesHasPendingCommit else { continue }
            if loading && page.liveActivitiesNativePaint != true {
                guard page.liveActivitiesNativePaint == nil, legacyPaint(in: window, page: page, document: document) else { continue }
            }
            // Let the presented native surface reach the next UI turn, including
            // settled documents such as about:blank that may never paint content.
            try? await Task.sleep(for: .milliseconds(40))
            guard waitingForSurface, visibleWindows.contains(where: { $0 === window }), window.spaceID == space,
                  window.selectedItemID == selected, tabs.selectedSession(in: window)?.navigation === page,
                  page.liveActivitiesDocument == document, !page.isClosed,
                  !page.liveActivitiesHasPendingCommit,
                  (loading || !page.state.isLoading), host.isNativeSelection(page, in: window) else { continue }
            return admit()
        }
        return false
    }

    private func legacyPaint(in window: BrowserWindowState, page: ChromiumPageNavigation, document: Int) -> Bool {
        let id = window.id
        let failures: Int
        if let prior = legacyProbes[id], prior.page === page, prior.document == document {
            if prior.painted { return true }
            if prior.task != nil { return false }
            failures = prior.failures
        } else {
            legacyProbes[id]?.task?.cancel()
            failures = 0
        }
        let attempt = UUID()
        let task = Task { [weak self, weak page] in
            guard let page else { return }
            // This compatibility path is used by existing SDKs. Give each
            // window its own bounded probe so an unresponsive page can't defer another.
            let script = Task { try await page.evaluateScript(
                "performance.getEntriesByName('first-contentful-paint', 'paint').length > 0",
                mode: .expression, world: .isolated) }
            let timeout = Task {
                try? await Task.sleep(for: .milliseconds(200))
                if !Task.isCancelled { script.cancel() }
            }
            let painted = await withTaskCancellationHandler {
                (try? await script.value.json) == "true"
            } onCancel: { script.cancel() }
            timeout.cancel()
            if !painted && !Task.isCancelled {
                let retry = min(2, 0.15 * pow(2, Double(failures)))
                try? await Task.sleep(for: .seconds(retry))
            }
            guard let self, self.legacyProbes[id]?.attempt == attempt, !Task.isCancelled else { return }
            self.legacyProbes[id]?.task = nil
            self.legacyProbes[id]?.painted = painted
            self.surfaceChanged()
        }
        legacyProbes[id] = LegacyPaintProbe(page: page, document: document, attempt: attempt,
                                            failures: min(failures + 1, 5), task: task)
        return false
    }

    private func clearLegacyProbes() {
        for entry in legacyProbes.values { entry.task?.cancel() }
        legacyProbes.removeAll()
    }

    private func admit() -> Bool {
        admitted = true
        waitingForSurface = false
        clearLegacyProbes()
        let demand = demand
        calendar.start(hasWindow: demand.hasWindow, hasFavorite: demand.hasFavorite)
        return true
    }
}
