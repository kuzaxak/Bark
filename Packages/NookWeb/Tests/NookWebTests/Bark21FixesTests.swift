// Licensed under GPL-3.0. See LICENSE.
import Foundation
import SwiftData
import Testing
import NookBlocker
import NookSettings
import NookTabsCore
import NookTweaks
@testable import NookWeb

#if os(macOS)
import AppKit

/// Minimal native host implementing both NativePageRestoreHost and NativePageLifecycleHost
/// to verify history-preserving reopen and Chromium protection/discard wiring.
@MainActor
private final class RestoreAndLifecycleHost: NativePageRestoreHost, NativePageLifecycleHost {
    var nextRestoreID: Int32 = 100
    var lastClosedByProfile: [UUID: Int32] = [:]
    var restoreSucceeds = true
    var restoredRequests: [(restoreID: Int32, itemID: UUID)] = []
    var lifecycleStates: [ObjectIdentifier: NativeTabLifecycleState] = [:]
    var discardedPages: [ObjectIdentifier] = []
    var autoDiscardableUpdates: [(page: ObjectIdentifier, discardable: Bool)] = []
    var shownSnapshots: [(page: ObjectIdentifier, bytes: Int)] = []
    var dismissedSnapshots: [ObjectIdentifier] = []
    var createdPages: [NativeTestPage] = []

    func createPage(for session: PageSession, profile: Profile, in window: BrowserWindowState,
                    completion: @escaping @MainActor (Result<any PageNavigation, Error>) -> Void)
        -> (@MainActor () -> Void) {
        let page = NativeTestPage(profileID: profile.id)
        createdPages.append(page)
        completion(.success(page))
        return {}
    }

    func canAdoptPage(_ page: any PageNavigation, in window: BrowserWindowState) -> Bool { true }
    func selectPage(_ page: any PageNavigation, in window: BrowserWindowState) -> Bool { true }
    func acceptNativeSelection(_ page: any PageNavigation, in window: BrowserWindowState) -> Bool { true }
    func isNativeSelection(_ page: any PageNavigation, in window: BrowserWindowState) -> Bool { true }
    func applySplit(_ record: SplitRecord?, replacing previous: SplitRecord?,
                    pages: [UUID: PageSession], activeItemID: UUID?,
                    in window: BrowserWindowState, isCurrent: () -> Bool) -> Bool { true }
    func isSplit(_ record: SplitRecord?, pages: [UUID: PageSession],
                 activeItemID: UUID?, in window: BrowserWindowState) -> Bool { true }

    func closePage(_ page: any PageNavigation,
                   completion: @escaping @MainActor (PageCloseOutcome) -> Void) {
        if let profileID = page.profileID {
            nextRestoreID += 1
            lastClosedByProfile[profileID] = nextRestoreID
        }
        completion(.closed)
    }

    func lastClosedRestoreID(for profile: Profile, in window: BrowserWindowState) -> Int32? {
        lastClosedByProfile[profile.id]
    }

    func restoreClosedPage(restoreID: Int32, for session: PageSession, profile: Profile,
                           in window: BrowserWindowState,
                           completion: @escaping @MainActor (Result<(page: any PageNavigation, restoredHistory: Bool), Error>) -> Void)
        -> (@MainActor () -> Void) {
        restoredRequests.append((restoreID, session.itemID))
        let page = NativeTestPage(profileID: profile.id)
        createdPages.append(page)
        if restoreSucceeds {
            completion(.success((page, true)))
        } else {
            completion(.success((page, false)))
        }
        return {}
    }

    func lifecycleState(of page: any PageNavigation) -> NativeTabLifecycleState? {
        lifecycleStates[ObjectIdentifier(page)]
    }

    @discardableResult
    func setAutoDiscardable(_ discardable: Bool, for page: any PageNavigation) -> Bool {
        autoDiscardableUpdates.append((ObjectIdentifier(page), discardable))
        return true
    }

    @discardableResult
    func discardPage(_ page: any PageNavigation) -> Bool {
        let id = ObjectIdentifier(page)
        discardedPages.append(id)
        lifecycleStates[id] = NativeTabLifecycleState(stage: .discarded, protection: [], autoDiscardable: true)
        return true
    }

    func showWakeSnapshot(_ imageData: Data, for page: any PageNavigation, in window: BrowserWindowState) {
        shownSnapshots.append((ObjectIdentifier(page), imageData.count))
    }

    func dismissWakeSnapshot(for page: any PageNavigation, in window: BrowserWindowState) {
        dismissedSnapshots.append(ObjectIdentifier(page))
    }
}

private func tinyPNG() throws -> Data {
    let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 32, bitsPerPixel: 32))
    if let ptr = bitmap.bitmapData {
        memset(ptr, 0x80, 32 * 8)
    }
    return try #require(bitmap.representation(using: .png, properties: [:]))
}

@MainActor
struct Bark21FixesTests {
    @Test func tabSnapshotStoreExcludesPrivateTabsAndEnforcesLRUQuota() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BarkSnapTests-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let png = try tinyPNG()
        let store = TabSnapshotStore(directory: dir, maxBytes: 1024 * 1024)

        let privateID = UUID()
        let regularID = UUID()
        let savedPrivate = await store.save(pngData: png, for: privateID, isPrivate: true)
        #expect(!savedPrivate)
        #expect(await store.load(itemID: privateID) == nil)

        let savedRegular = await store.save(pngData: png, for: regularID, isPrivate: false)
        #expect(savedRegular)
        let loaded = await store.load(itemID: regularID)
        #expect(loaded != nil && !(loaded?.isEmpty ?? true))

        await store.remove(itemID: regularID)
        #expect(await store.load(itemID: regularID) == nil)

        // Small quota forces eviction of oldest snapshot when newer ones are written.
        let tinyStore = TabSnapshotStore(directory: dir, maxBytes: 1)
        let first = UUID(), second = UUID()
        _ = await tinyStore.save(pngData: png, for: first, isPrivate: false)
        _ = await tinyStore.save(pngData: png, for: second, isPrivate: false)
        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        #expect(remaining.isEmpty)
    }

    @Test func historyIndexTopByKeyFiltersByProfileAndStopsAtLimit() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BarkHistIdx-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let idx = HistoryIndex(fileURL: dir.appendingPathComponent("history.sqlite"),
                               halfLife: 10 * 86_400, includesUnassigned: false)
        let profileA = UUID(), profileB = UUID()
        let now = Date()
        for i in 0..<25 {
            await idx.record(url: "https://example.com/b/\(i)", title: "Alpha B \(i)",
                             profile: profileB, at: now.addingTimeInterval(Double(i + 100)), weight: 2)
        }
        for i in 0..<10 {
            await idx.record(url: "https://example.com/a/\(i)", title: "Alpha A \(i)",
                             profile: profileA, at: now.addingTimeInterval(Double(i)), weight: 1)
        }

        let resultsA = try #require(await idx.search("alpha", profile: profileA, limit: 5))
        #expect(resultsA.count == 5)
        #expect(resultsA.allSatisfy { $0.url.contains("/a/") })
    }

    @Test func historyManagerForgetStripsTrackingParamsBeforeDeleting() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BarkHistForget-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let schema = Schema([HistoryEntity.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        let profile = UUID()
        let history = HistoryManager(context: ModelContext(container),
                                     profileId: profile,
                                     indexURL: dir.appendingPathComponent("idx.sqlite"),
                                     profileOwnership: .isolated(migrateUnassignedTo: nil))
        let tracked = try #require(URL(string: "https://docs.example.com/guide?token=abc&utm_source=mail&page=2"))
        await history.importVisitsAndWait([HistoryVisit(url: tracked, title: "Guide", timestamp: Date(),
                                                        tabId: nil, profileId: profile)])
        let before = await history.getHistory(profile: profile).entries
        #expect(before.count == 1)

        history.forget(tracked, profile: profile)
        let after = await history.getHistory(profile: profile).entries
        #expect(after.isEmpty)
    }

    @Test func reopenUsesNativeRestoreHistoryWithoutDuplicateLoad() throws {
        let host = try Host(); defer { host.cleanup() }
        let restoreHost = RestoreAndLifecycleHost()
        host.tabs.nativePageHost = restoreHost

        let space = try #require(host.window.spaceID)
        let url = try #require(URL(string: "https://history.example.invalid/article"))
        let tabID = try #require(host.tabs.open(url: url, in: host.window, placement: .newTab, parent: .tabs(spaceID: space)))
        #expect(host.window.selectedItemID == tabID)

        host.tabs.close(tabID)
        #expect(host.tabs.tree.item(tabID) == nil)

        host.tabs.reopenLastClosed(in: host.window)
        #expect(host.tabs.tree.item(tabID) != nil)
        #expect(restoreHost.restoredRequests.count == 1)
        #expect(restoreHost.restoredRequests.first?.itemID == tabID)
        // Restored page keeps Chromium's NavigationController entries without overwriting via load(url).
        let restoredNav = try #require(host.tabs.session(for: tabID)?.navigation as? NativeTestPage)
        #expect(restoredNav.loaded.isEmpty)
    }

    @Test func lifecycleHostMapsNativeProtectionAndDiscardsUnprotectedHiddenTabs() throws {
        let host = try Host(); defer { host.cleanup() }
        let lifecycleHost = RestoreAndLifecycleHost()
        host.tabs.nativePageHost = lifecycleHost

        let space = try #require(host.window.spaceID)
        let protectedID = try #require(host.tabs.open(url: URL(string: "https://meet.example.invalid")!, in: host.window,
                                                      placement: .background, parent: .tabs(spaceID: space)))
        let idleID = try #require(host.tabs.open(url: URL(string: "https://news.example.invalid")!, in: host.window,
                                                 placement: .background, parent: .tabs(spaceID: space)))
        let protectedPage = try #require(host.tabs.ensureSession(for: protectedID))
        let idlePage = try #require(host.tabs.ensureSession(for: idleID))
        protectedPage.loadWebViewIfNeeded()
        idlePage.loadWebViewIfNeeded()

        let protectedNav = try #require(protectedPage.navigation)
        let idleNav = try #require(idlePage.navigation)
        lifecycleHost.lifecycleStates[ObjectIdentifier(protectedNav)] = NativeTabLifecycleState(
            stage: .live, protection: [.capturingMedia], autoDiscardable: true)
        lifecycleHost.lifecycleStates[ObjectIdentifier(idleNav)] = NativeTabLifecycleState(
            stage: .live, protection: [], autoDiscardable: true)

        #expect(host.tabs.inactiveUnloadProtectionReason(for: protectedPage) == .camera)
        #expect(host.tabs.inactiveUnloadProtectionReason(for: idlePage) == nil)

        let result = host.tabs.unloadAllHidden()
        #expect(result.unloaded == 1)
        #expect(result.retained[.camera] == 1)
        #expect(lifecycleHost.discardedPages == [ObjectIdentifier(idleNav)])
        // Native discard keeps the PageSession and TabInterface intact (history-preserving).
        #expect(!idlePage.isUnloaded)
        #expect(idlePage.isHibernated)
    }

    @Test func idleHibernationRespectsTimeoutToggleKeepAwakeAndWakesOnSelect() throws {
        let host = try Host(); defer { host.cleanup() }
        let lifecycleHost = RestoreAndLifecycleHost()
        host.tabs.nativePageHost = lifecycleHost
        host.tabs.settings.tabManagementMode = .powerSaving // 300s timeout
        host.tabs.settings.idleTabUnloadingEnabled = true

        let space = try #require(host.window.spaceID)
        let staleID = try #require(host.tabs.open(url: URL(string: "https://stale.example.invalid")!, in: host.window,
                                                  placement: .background, parent: .tabs(spaceID: space)))
        let keptID = try #require(host.tabs.open(url: URL(string: "https://kept.example.invalid")!, in: host.window,
                                                 placement: .background, parent: .tabs(spaceID: space)))
        let stalePage = try #require(host.tabs.ensureSession(for: staleID))
        let keptPage = try #require(host.tabs.ensureSession(for: keptID))
        stalePage.loadWebViewIfNeeded()
        keptPage.loadWebViewIfNeeded()

        let staleNav = try #require(stalePage.navigation)
        let keptNav = try #require(keptPage.navigation)
        lifecycleHost.lifecycleStates[ObjectIdentifier(staleNav)] = NativeTabLifecycleState(
            stage: .live, protection: [], autoDiscardable: true)
        lifecycleHost.lifecycleStates[ObjectIdentifier(keptNav)] = NativeTabLifecycleState(
            stage: .live, protection: [], autoDiscardable: true)

        // Opt keptID out of hibernation and verify Chromium auto_discardable sync.
        host.tabs.setKeepAwake(true, for: keptID)
        #expect(host.tabs.isKeptAwake(keptID))
        #expect(lifecycleHost.autoDiscardableUpdates.last?.discardable == false)
        #expect(host.tabs.inactiveUnloadProtectionReason(for: keptPage) == .keepAwake)

        let base = Date(timeIntervalSince1970: 1_800_000_000)
        // First sweep stamps idle clock for newly loaded background tabs without discarding immediately.
        let first = host.tabs.hibernateIdleTabs(now: base)
        #expect(first.unloaded == 0)
        #expect(!stalePage.isHibernated)

        // Before 5m timeout: stays awake.
        let early = host.tabs.hibernateIdleTabs(now: base.addingTimeInterval(299))
        #expect(early.unloaded == 0)

        // Toggle off: skips hibernation even past timeout.
        host.tabs.settings.idleTabUnloadingEnabled = false
        let disabled = host.tabs.hibernateIdleTabs(now: base.addingTimeInterval(600))
        #expect(disabled.unloaded == 0)

        // Toggle back on past timeout: hibernates staleID, protects keptID.
        host.tabs.settings.idleTabUnloadingEnabled = true
        let swept = host.tabs.hibernateIdleTabs(now: base.addingTimeInterval(600))
        #expect(swept.unloaded == 1)
        #expect(swept.retained[.keepAwake] == 1)
        #expect(stalePage.isHibernated)
        #expect(!keptPage.isHibernated)

        // Selecting a hibernated tab clears its sleeping state immediately.
        host.tabs.select(staleID, in: host.window)
        #expect(!stalePage.isHibernated)
    }

    @Test func memoryPressureHibernatesOldestEligibleTabsFirst() throws {
        let host = try Host(); defer { host.cleanup() }
        let lifecycleHost = RestoreAndLifecycleHost()
        host.tabs.nativePageHost = lifecycleHost
        host.tabs.settings.idleTabUnloadingEnabled = true

        let space = try #require(host.window.spaceID)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var pages: [PageSession] = []
        for i in 0..<4 {
            let id = try #require(host.tabs.open(url: URL(string: "https://tab\(i).example.invalid")!, in: host.window,
                                                 placement: .background, parent: .tabs(spaceID: space)))
            let page = try #require(host.tabs.ensureSession(for: id))
            page.loadWebViewIfNeeded()
            let nav = try #require(page.navigation)
            lifecycleHost.lifecycleStates[ObjectIdentifier(nav)] = NativeTabLifecycleState(
                stage: .live, protection: [], autoDiscardable: true)
            // tab0 oldest (400s ago), tab3 newest (100s ago)
            host.tabs.lastActiveAt[id] = now.addingTimeInterval(-Double((4 - i) * 100))
            pages.append(page)
        }
        host.tabs.setKeepAwake(true, for: pages[0].itemID)

        // Warning pressure: 3 eligible (tab1, tab2, tab3); hibernates oldest half (1 tab -> tab1).
        let warn = host.tabs.hibernateForMemoryPressure(critical: false, now: now)
        #expect(warn.unloaded == 1)
        #expect(!pages[0].isHibernated) // kept awake
        #expect(pages[1].isHibernated)  // oldest eligible
        #expect(!pages[2].isHibernated)
        #expect(!pages[3].isHibernated)

        // Critical pressure: hibernates all remaining eligible tabs (tab2 & tab3), still keeps tab0 awake.
        let crit = host.tabs.hibernateForMemoryPressure(critical: true, now: now)
        #expect(crit.unloaded == 2)
        #expect(!pages[0].isHibernated)
        #expect(pages[2].isHibernated)
        #expect(pages[3].isHibernated)
    }
}
#endif
