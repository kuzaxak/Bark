// Licensed under GPL-3.0. See LICENSE.
import Foundation
import Observation
import Synchronization
import Testing
import NookTabsCore
@testable import NookWeb

/// A space's sidebar rows. A space page's body asks for them more than once each time it runs, so
/// asking again with nothing changed must not walk and sort the whole tree again; the rows still
/// follow every change to the tree and to which folders are open, and a view reading them hears it.
@MainActor
struct SpaceRowsTests {
    @Test func askingAgainForUnchangedRowsIsCheap() throws {
        let host = try Host(); defer { host.cleanup() }
        let spaceID = try #require(host.window.spaceID)
        host.tabs.perform(.main, "seed", undoable: false) { tree in
            var after: UUID?
            for index in 0..<1000 {
                let id = UUID()
                _ = try tree.createTab(id: id, url: URL(string: "https://tab\(index).invalid")!, title: "Tab \(index)",
                                       in: .tabs(spaceID: spaceID), after: after)
                after = id
            }
            return Change()
        }
        #expect(host.tabs.rows(space: spaceID).count > 1000)

        let elapsed = ContinuousClock().measure {
            for _ in 0..<100 { _ = host.tabs.rows(space: spaceID) }
        }
        #expect(elapsed < .milliseconds(25), "100 asks for unchanged rows took \(elapsed)")
    }

    /// A navigation or a page title changes the tree; the three space pages then ask for their
    /// rows, and the tree's items are grouped by parent once for all of them.
    @Test func aTitleChangeGroupsTheTreeOnceForEverySpace() throws {
        let host = try Host(); defer { host.cleanup() }
        let first = try #require(host.window.spaceID)
        host.tabs.perform(.main, "seed", undoable: false) { tree in
            var after = first
            for name in ["Work", "Home"] {
                let space = UUID()
                _ = tree.createSpace(id: space, name: name, icon: "house", accentHex: "#7C7C7C", after: after)
                _ = try tree.createTab(url: URL(string: "https://\(name).invalid")!, title: name, in: .tabs(spaceID: space), after: nil)
                after = space
            }
            return Change()
        }
        let spaces = host.tabs.orderedSpaces.map(\.id)
        #expect(spaces.count == 3)
        let tab = try #require(host.tabs.open(url: URL(string: "https://page.invalid")!, in: host.window,
                                               placement: .background, parent: .tabs(spaceID: first)))
        for space in spaces { _ = host.tabs.rows(space: space) }

        let before = host.tabs.treeWalks
        host.tabs.pageTitleChanged(itemID: tab, title: "Loaded")
        for space in spaces { _ = host.tabs.rows(space: space) }
        #expect(host.tabs.treeWalks - before == 1, "three spaces' rows after one title change")
        let row = try #require(host.tabs.rows(space: first).first { $0.id == tab })
        guard case .tab(_, let title) = row.item.kind else { Issue.record("a tab row"); return }
        #expect(title == "Loaded")
    }

    @Test func rowsFollowTabsAndFolders() throws {
        let host = try Host(); defer { host.cleanup() }
        let spaceID = try #require(host.window.spaceID)
        func ids() -> [UUID] { host.tabs.rows(space: spaceID).map(\.id) }
        let before = ids()

        let tab = try #require(host.tabs.open(url: URL(string: "https://one.invalid")!, in: host.window,
                                               placement: .background, parent: .tabs(spaceID: spaceID)))
        #expect(ids().contains(tab))

        let folder = try #require(host.tabs.createFolder(title: "Folder", in: .tabs(spaceID: spaceID), after: nil))
        let inside = try #require(host.tabs.open(url: URL(string: "https://inside.invalid")!, in: host.window,
                                                  placement: .background, parent: .folder(itemID: folder)))
        #expect(ids().contains(folder) && ids().contains(inside), "a new folder opens with its tab showing")
        host.tabs.toggleFolder(folder)
        #expect(ids().contains(folder) && !ids().contains(inside), "a closed folder hides its tab")
        host.tabs.toggleFolder(folder)
        #expect(ids().contains(inside))

        host.tabs.remove(tab)
        #expect(!ids().contains(tab))
        #expect(ids() == host.tabs.tree.visibleRows(space: spaceID, openFolders: host.tabs.device.openFolders).map(\.id))
        #expect(Set(before).isSubset(of: Set(ids())))
    }

    @Test func aViewReadingRowsHearsChanges() throws {
        let host = try Host(); defer { host.cleanup() }
        let spaceID = try #require(host.window.spaceID)
        let folder = try #require(host.tabs.createFolder(title: "Folder", in: .tabs(spaceID: spaceID), after: nil))
        _ = host.tabs.rows(space: spaceID)

        func changes(after edit: () -> Void) -> Bool {
            var heard = false
            withObservationTracking { _ = host.tabs.rows(space: spaceID) } onChange: { heard = true }
            edit()
            return heard
        }
        #expect(changes { _ = host.tabs.open(url: URL(string: "https://two.invalid")!, in: host.window, placement: .background, parent: .tabs(spaceID: spaceID)) },
                "a new tab")
        #expect(changes { host.tabs.toggleFolder(folder) }, "a folder closing")
    }

    /// A page tells the sidebar its URL and title again and again: a same-document commit, a
    /// reload's commit and finish, a title it already had. A view showing the space's rows must
    /// not hear any of it, and the tree must not be grouped again; a new URL or title is heard.
    @Test func aPageRepeatingItsURLAndTitleLeavesTheRowsAlone() throws {
        let host = try Host(); defer { host.cleanup() }
        let spaceID = try #require(host.window.spaceID)
        let tab = try #require(host.window.selectedItemID)
        let page = try #require(host.tabs.session(for: tab)?.navigation as? NativeTestPage)
        let url = URL(string: "https://page.invalid/a")!
        page.onEvent?(.started(url)); page.onEvent?(.committed(url, sameDocument: false))
        page.onEvent?(.finished(url, title: "Page", isReload: false))
        #expect(host.tabs.tree.scope(of: tab) == .device)

        #expect(sidebarHears(host, space: spaceID) { page.onEvent?(.committed(url, sameDocument: true)) } == .silent,
                "a same-document commit of the URL the tab has")
        #expect(sidebarHears(host, space: spaceID) {
            page.onEvent?(.started(url)); page.onEvent?(.committed(url, sameDocument: false))
        } == .silent, "a reload's commit")
        #expect(sidebarHears(host, space: spaceID) { page.onEvent?(.finished(url, title: "Page", isReload: true)) } == .silent,
                "a reload's finish")
        #expect(sidebarHears(host, space: spaceID) { host.tabs.pageTitleChanged(itemID: tab, title: "Page") } == .silent,
                "the title the tab has")

        let next = URL(string: "https://page.invalid/b")!
        #expect(sidebarHears(host, space: spaceID) { page.onEvent?(.committed(next, sameDocument: true)) } == .regrouped)
        #expect(host.tabs.tree.item(tab)?.url == next)
        #expect(sidebarHears(host, space: spaceID) { page.onEvent?(.titleChanged("Other")) } == .regrouped)
        #expect(host.tabs.tree.item(tab)?.pageTitle == "Other")
        #expect(host.tabs.rows(space: spaceID).first { $0.id == tab }?.item.url == next)
    }

    /// An edit that leaves the tree as it was, such as renaming a tab to the name it has.
    @Test func anEditThatChangesNothingLeavesTheRowsAlone() throws {
        let host = try Host(); defer { host.cleanup() }
        let spaceID = try #require(host.window.spaceID)
        let tab = try #require(host.window.selectedItemID)
        #expect(sidebarHears(host, space: spaceID) { host.tabs.rename(tab, nil) } == .silent)
        #expect(sidebarHears(host, space: spaceID) { host.tabs.rename(tab, "Named") } == .regrouped)
        #expect(host.tabs.title(for: try #require(host.tabs.item(tab))) == "Named")
    }

    @Test func closingATabStillDropsWhatThisMacKeptAboutIt() throws {
        let host = try Host(); defer { host.cleanup() }
        let spaceID = try #require(host.window.spaceID)
        let pinned = try #require(host.tabs.open(url: URL(string: "https://home.invalid")!, in: host.window,
                                                 placement: .background, parent: .pinned(spaceID: spaceID)))
        host.tabs.setOpenPage(pinned, OpenPage(url: URL(string: "https://home.invalid/away")!, title: "Away"))
        host.tabs.markSeen([pinned])
        #expect(host.tabs.device.openPages[pinned] != nil && host.tabs.device.lastSeen?[pinned] != nil)

        #expect(sidebarHears(host, space: spaceID) { host.tabs.remove(pinned) } == .regrouped)
        #expect(host.tabs.device.openPages[pinned] == nil)
        #expect(host.tabs.device.lastSeen?[pinned] == nil)
    }

    @Test func aClosedFolderShowsOnlyTheWindowsSelectedBookmark() throws {
        let host = try Host(); defer { host.cleanup() }
        let spaceID = try #require(host.window.spaceID)
        let outside = try #require(host.window.selectedItemID)
        let outer = try #require(host.tabs.createFolder(title: "Outer", in: .pinned(spaceID: spaceID), after: nil))
        let inner = try #require(host.tabs.createFolder(title: "Inner", in: .folder(itemID: outer), after: nil))
        let bookmark = try #require(host.tabs.open(url: URL(string: "https://selected.invalid")!, in: host.window,
                                                   placement: .background, parent: .folder(itemID: inner)))
        let sibling = try #require(host.tabs.open(url: URL(string: "https://sibling.invalid")!, in: host.window,
                                                  placement: .background, parent: .folder(itemID: inner)))
        let other = BrowserWindowState()
        host.registry.register(other)
        host.tabs.attach(window: other)
        host.tabs.select(outside, in: other)

        func pinned() -> [Row] { host.tabs.rows(space: spaceID, in: host.window).filter { $0.section == .pinned } }
        host.tabs.toggleFolder(inner)
        host.tabs.toggleFolder(outer)
        #expect(pinned().map(\.id) == [outer])

        let heard = Mutex(false)
        withObservationTracking { _ = pinned() } onChange: { heard.withLock { $0 = true } }
        host.tabs.select(bookmark, in: host.window)
        #expect(heard.withLock { $0 })
        #expect(pinned().map(\.id) == [outer, bookmark])
        #expect(pinned().map(\.depth) == [0, 1])
        #expect(pinned().last?.item.parent == .folder(itemID: inner))
        #expect(!host.tabs.isOpen(folder: outer))
        #expect(!host.tabs.isOpen(folder: inner))
        #expect(!host.tabs.rows(space: spaceID, in: other).contains { $0.id == bookmark })

        host.tabs.select(sibling, in: host.window)
        #expect(pinned().map(\.id) == [outer, sibling])
        host.tabs.toggleFolder(outer)
        #expect(pinned().map(\.id) == [outer, inner, sibling])
        #expect(pinned().map(\.depth) == [0, 1, 2])
        host.tabs.toggleFolder(inner)
        #expect(Set(pinned().map(\.id)) == [outer, inner, bookmark, sibling])
        #expect(pinned().filter { $0.id == sibling }.count == 1)
        host.tabs.toggleFolder(inner)
        host.tabs.select(outside, in: host.window)
        #expect(pinned().map(\.id) == [outer, inner])
    }
}

private enum SidebarHeard: Equatable { case silent, heardWithoutRegrouping, regrouped }

/// What a view showing a space's rows, their titles and URLs hears of `edit`, and whether asking
/// for the rows afterwards grouped the tree again.
@MainActor
private func sidebarHears(_ host: Host, space spaceID: UUID, _ edit: () -> Void) -> SidebarHeard {
    func read() {
        for row in host.tabs.rows(space: spaceID, in: host.window) {
            _ = host.tabs.title(for: row.item)
            _ = host.tabs.currentURL(for: row.item)
        }
    }
    read()
    let walks = host.tabs.treeWalks
    let heard = Mutex(false)
    withObservationTracking { read() } onChange: { heard.withLock { $0 = true } }
    edit()
    read()
    if host.tabs.treeWalks != walks { return .regrouped }
    return heard.withLock { $0 } ? .heardWithoutRegrouping : .silent
}
