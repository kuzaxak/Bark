// Licensed under GPL-3.0. See LICENSE.
//
//  TabsController+Hibernation.swift
//  NookWeb
//
//  Automatic idle tab hibernation and memory-pressure discarding using Chromium's
//  history-preserving native discard APIs, plus per-tab "Keep Awake" opt-out.
//

import Foundation
import NookSettings
import NookTabsCore

extension TabsController {
    /// Minimum idle age before a tab is considered under `.warning` memory pressure.
    static let warningPressureMinIdle: TimeInterval = 60
    /// Minimum idle age before a tab is considered under `.critical` memory pressure.
    static let criticalPressureMinIdle: TimeInterval = 10

    /// Whether the user has opted `itemID` out of automatic hibernation for this session.
    public func isKeptAwake(_ itemID: UUID) -> Bool {
        keepAwakeItemIDs.contains(itemID) || session(for: itemID)?.keepAwake == true
    }

    /// Marks or clears `itemID` as excluded from automatic hibernation and syncs
    /// Chromium's `auto_discardable` flag on any live page.
    public func setKeepAwake(_ keepAwake: Bool, for itemID: UUID) {
        if keepAwake {
            keepAwakeItemIDs.insert(itemID)
        } else {
            keepAwakeItemIDs.remove(itemID)
        }
        guard let page = session(for: itemID) else { return }
        page.keepAwake = keepAwake
        if let nav = page.navigation,
           let lifecycleHost = nativePageHost as? any NativePageLifecycleHost {
            _ = lifecycleHost.setAutoDiscardable(!keepAwake, for: nav)
        }
    }

    public func toggleKeepAwake(for itemID: UUID) {
        setKeepAwake(!isKeptAwake(itemID), for: itemID)
    }

    /// Performs a history-preserving native discard on `page` when supported, updating
    /// `page.isHibernated`. Never destroys the `PageSession` or its disk wake snapshot.
    @discardableResult
    func discardSession(_ page: PageSession, through lifecycleHost: any NativePageLifecycleHost) -> Bool {
        guard let nav = page.navigation, !page.isHibernated else { return false }
        guard lifecycleHost.discardPage(nav) else { return false }
        page.isHibernated = true
        return true
    }

    /// Sweeps background regular tabs that have been idle longer than `settings.tabUnloadTimeout`
    /// and hibernates them in-place via Chromium's native discard when `idleTabUnloadingEnabled` is on.
    @discardableResult
    public func hibernateIdleTabs(now: Date = Date()) -> InactiveUnloadResult {
        var result = InactiveUnloadResult()
        guard !isTerminating, settings.idleTabUnloadingEnabled,
              let lifecycleHost = nativePageHost as? any NativePageLifecycleHost else {
            return result
        }
        let timeout = settings.tabUnloadTimeout
        guard timeout > 0 else { return result }

        for page in sessions where !page.isUnloaded && !page.isHibernated && !page.isPrivate && !page.isAgentPage {
            guard let nav = page.navigation,
                  let state = lifecycleHost.lifecycleState(of: nav) else {
                continue
            }
            if state.stage == .discarded {
                page.isHibernated = true
                continue
            }
            if let reason = inactiveUnloadProtectionReason(for: page) {
                result.retained[reason, default: 0] += 1
                continue
            }
            guard let lastUsed = lastActiveAt[page.itemID] ?? device.lastSeen?[page.itemID] else {
                // Start the idle clock for background tabs with no recorded activity yet.
                lastActiveAt[page.itemID] = now
                continue
            }
            guard now.timeIntervalSince(lastUsed) >= timeout else { continue }
            if discardSession(page, through: lifecycleHost) {
                result.unloaded += 1
            } else {
                result.notReleased += 1
            }
        }
        return result
    }

    /// Proactively hibernates the oldest eligible background tabs when macOS signals
    /// memory pressure. Respects all protection reasons including `keepAwake`.
    @discardableResult
    public func hibernateForMemoryPressure(critical: Bool, now: Date = Date()) -> InactiveUnloadResult {
        var result = InactiveUnloadResult()
        guard !isTerminating, settings.idleTabUnloadingEnabled,
              let lifecycleHost = nativePageHost as? any NativePageLifecycleHost else {
            return result
        }
        let minIdle = critical ? Self.criticalPressureMinIdle : Self.warningPressureMinIdle
        var candidates: [(page: PageSession, lastUsed: Date)] = []

        for page in sessions where !page.isUnloaded && !page.isHibernated && !page.isPrivate && !page.isAgentPage {
            guard let nav = page.navigation,
                  let state = lifecycleHost.lifecycleState(of: nav) else {
                continue
            }
            if state.stage == .discarded {
                page.isHibernated = true
                continue
            }
            if let reason = inactiveUnloadProtectionReason(for: page) {
                result.retained[reason, default: 0] += 1
                continue
            }
            let lastUsed = lastActiveAt[page.itemID] ?? device.lastSeen?[page.itemID] ?? .distantPast
            if now.timeIntervalSince(lastUsed) >= minIdle {
                candidates.append((page, lastUsed))
            }
        }

        candidates.sort { $0.lastUsed < $1.lastUsed }
        let targetCount = critical ? candidates.count : max(1, candidates.count / 2)
        for entry in candidates.prefix(targetCount) {
            if discardSession(entry.page, through: lifecycleHost) {
                result.unloaded += 1
            } else {
                result.notReleased += 1
            }
        }
        return result
    }
}
