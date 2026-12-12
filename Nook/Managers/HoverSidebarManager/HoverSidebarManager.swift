// Licensed under GPL-3.0. See LICENSE.
//
//  HoverSidebarManager.swift
//  Nook
//
//  Created by Jonathan Caudill on 2025-09-13.
//

import SwiftUI
import AppKit
import NookSettings
import NookWeb

/// Manages reveal/hide of the overlay sidebar when the real sidebar is collapsed.
/// Uses a global mouse-move monitor to handle edge hover, including slight overshoot
/// beyond the window's left boundary.
@MainActor
final class HoverSidebarManager: ObservableObject {
    // MARK: - Published State
    @Published var isOverlayVisible: Bool = false

    // MARK: - Configuration
    /// Width inside the window that triggers reveal when hovered.
    var triggerWidth: CGFloat = 6
    /// Horizontal slack to the left of the window to catch slight overshoot.
    var overshootSlack: CGFloat = 12
    /// Extra horizontal margin past the overlay to keep it open while interacting.
    var keepOpenHysteresis: CGFloat = 52
    /// Vertical slack to allow small overshoot above/below the window frame.
    var verticalSlack: CGFloat = 24

    // MARK: - Dependencies
    weak var browserManager: BrowserManager?
    weak var windowRegistry: WindowRegistry?
    weak var nookSettings: NookSettingsService?

    // MARK: - Monitors
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var appObservers: [NSObjectProtocol] = []
    private var isMonitoring: Bool = false
    private var mouseMovePending: Bool = false
    private var hiddenSidebarWindows = Set<UUID>()
    private var addressEditingWindows = Set<UUID>()

    init() {
        appObservers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: NSApp, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateMonitoring() }
        })
        appObservers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: NSApp, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateMonitoring() }
        })
    }

    func setAddressEditing(_ editing: Bool, in windowID: UUID) {
        if editing { addressEditingWindows.insert(windowID) }
        else {
            addressEditingWindows.remove(windowID)
            if isMonitoring { scheduleHandleMouseMovement() }
        }
    }

    func setSidebarVisible(_ visible: Bool, for windowID: UUID) {
        if visible {
            hiddenSidebarWindows.remove(windowID)
        } else {
            hiddenSidebarWindows.insert(windowID)
        }
        updateMonitoring()
    }

    func removeWindow(_ windowID: UUID) {
        hiddenSidebarWindows.remove(windowID)
        addressEditingWindows.remove(windowID)
        updateMonitoring()
    }

    // MARK: - Lifecycle
    func attach(browserManager: BrowserManager) {
        self.browserManager = browserManager
    }

    func start() {
        installMonitors()
    }

    private func updateMonitoring() {
        let shouldMonitor = !hiddenSidebarWindows.isEmpty && NSApp.isActive
        if shouldMonitor {
            installMonitors()
        } else {
            removeMonitors()
            if isOverlayVisible { isOverlayVisible = false }
        }
    }

    private func installMonitors() {
        guard !isMonitoring else { return }
        isMonitoring = true

        // Local monitor for responsive updates while the app is active
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged]) { [weak self] event in
            self?.scheduleHandleMouseMovement()
            return event
        }

        // Global monitor to detect near-edge hovers even when cursor overshoots beyond window bounds
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged]) { [weak self] _ in
            self?.scheduleHandleMouseMovement()
        }
    }

    private func removeMonitors() {
        isMonitoring = false
        mouseMovePending = false
        if let token = localMonitor { NSEvent.removeMonitor(token); localMonitor = nil }
        if let token = globalMonitor { NSEvent.removeMonitor(token); globalMonitor = nil }
    }

    func stop() {
        removeMonitors()
        if isOverlayVisible { isOverlayVisible = false }
    }

    isolated deinit {
        removeMonitors()
        for observer in appObservers { NotificationCenter.default.removeObserver(observer) }
    }

    // MARK: - Mouse Logic
    private func scheduleHandleMouseMovement() {
        guard !mouseMovePending else { return }
        mouseMovePending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.mouseMovePending = false
            self.handleMouseMovementOnMain()
        }
    }

    private func handleMouseMovementOnMain() {
        guard browserManager != nil,
              let registry = windowRegistry,
              let activeState = registry.activeWindow else { return }

        // Never show overlay while the real sidebar is visible
        if activeState.isSidebarVisible {
            if isOverlayVisible {
                isOverlayVisible = false
            }
            return
        }

        guard let window = activeState.window, window.isKeyWindow else {
            if isOverlayVisible {
                isOverlayVisible = false
            }
            return
        }

        // The expanded address panel extends beyond the sidebar. Keep its host alive
        // until the editor dismisses through Escape, navigation, or an outside click.
        if isOverlayVisible, addressEditingWindows.contains(activeState.id) { return }
        // A favorite's hover card reaches past the sidebar's edge.
        if isOverlayVisible, FavoritePreview.shared.isShowing(in: activeState.id) { return }

        // Mouse and window frames are in screen coordinates
        let mouse = NSEvent.mouseLocation
        let frame = window.frame

        // Allow slight vertical overshoot
        let verticalOK = mouse.y >= frame.minY - verticalSlack && mouse.y <= frame.maxY + verticalSlack
        if !verticalOK {
            if isOverlayVisible {
                isOverlayVisible = false
            }
            return
        }

        // Use saved width when sidebar is collapsed to size the overlay and sticky zone
        let overlayWidth = max(activeState.sidebarWidth, activeState.savedSidebarWidth)

        // Bark's ChromiumWindowRoot always hosts the sidebar on the leading (left) edge.
        let inTriggerZone = (mouse.x >= frame.minX - overshootSlack) && (mouse.x <= frame.minX + triggerWidth)
        let inKeepOpenZone = (mouse.x >= frame.minX) && (mouse.x <= frame.minX + overlayWidth + keepOpenHysteresis)
        let inSidebarContentZone = (mouse.x >= frame.minX) && (mouse.x <= frame.minX + overlayWidth)

        // Show sidebar if: in trigger zone, OR (sidebar visible AND (in keep-open zone OR over sidebar content))
        let shouldShow = inTriggerZone || (isOverlayVisible && (inKeepOpenZone || inSidebarContentZone))
        if shouldShow != isOverlayVisible {
            withAnimation(.easeInOut(duration: 0.15)) {
                isOverlayVisible = shouldShow
            }
        }
    }
}
