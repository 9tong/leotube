import Foundation
import Testing
import YTMusicKit
@testable import LeoTube

@MainActor
struct PageTests {
    let service = StubService()
    let target = BrowseTarget(browseId: "VLP")

    private func list(_ items: [MediaItem], more: String? = nil, id: String = "list") -> BrowsePage {
        BrowsePage(shelves: [Shelf(id: id, title: "", style: .list, items: items, continuation: more)])
    }

    private func ids(_ l: PageLoader) -> [String] { l.page?.shelves.first?.items.compactMap(\.videoId) ?? [] }

    // MARK: Loading more

    @Test func aPageReplacedDuringLoadMoreIsLeftAlone() async {
        let pages = PageStore(service: service), loader = PageLoader(), gate = Gate()
        service.onBrowse = { [self] t in t == target ? list(songs("A"), more: "p2") : BrowsePage() }
        service.onContinuation = { _ in await gate.wait(); return ContinuationResult(items: songs("B")) }
        await loader.load(pages, target: target)
        let more = Task { await loader.loadMore(service, shelfID: "list") }
        await settle()
        await loader.load(pages, target: BrowseTarget(browseId: "other"))
        gate.open()
        await more.value
        #expect(loader.page?.shelves.isEmpty == true)
    }

    @Test func scrollingAwayDoesntCutTheListShort() async {
        let pages = PageStore(service: service), loader = PageLoader(), gate = Gate()
        service.onBrowse = { [self] _ in list(songs("A"), more: "p2") }
        service.onContinuation = { _ in await gate.wait(); try Task.checkCancellation(); return ContinuationResult(items: songs("B")) }
        await loader.load(pages, target: target)
        let view = Task { await loader.loadMore(service, shelfID: "list") }
        await settle()
        view.cancel()
        gate.open()
        await until("the rest arrives") { ids(loader) == ["A", "B"] }
    }

    @Test func aFailureOffersToTryAgain() async {
        let pages = PageStore(service: service), loader = PageLoader()
        service.onBrowse = { [self] _ in list(songs("A"), more: "p2") }
        await loader.load(pages, target: target)
        await loader.loadMore(service, shelfID: "list")
        #expect(loader.moreFailed && loader.continuation(shelfID: "list") == "p2")
        service.onContinuation = { _ in ContinuationResult(items: songs("A", "B")) }
        await loader.loadMore(service, shelfID: "list")
        #expect(!loader.moreFailed && ids(loader) == ["A", "A", "B"])
        // The song that is in the list twice is still two rows.
        #expect(Set(loader.page!.shelves[0].items.map(\.id)).count == 3)
        #expect(loader.continuation(shelfID: "list") == nil)
    }

    @Test func aListThatPointsAtItselfEnds() async throws {
        service.onContinuation = { ContinuationResult(items: songs("B"), continuation: $0) }
        let all = try await service.items(songs("A"), continuing: "p2")
        #expect(all.map(\.id) == ["A", "B"])
    }

    // MARK: Fresh and stale

    @Test func aPageIsKeptUntilTheAccountChanges() async {
        let pages = PageStore(service: service), loader = PageLoader()
        service.onBrowse = { [self] _ in list(songs("mine")) }
        await loader.load(pages, target: target)
        await loader.load(pages, target: target)
        #expect(service.browsed.count == 1)
        service.onBrowse = { [self] _ in list(songs("theirs")) }
        let key = pages.key(target)
        pages.startSession()
        #expect(pages.key(target) != key)
        await loader.load(pages, target: target)
        #expect(ids(loader) == ["theirs"])
    }

    @Test func anAnswerForTheOldAccountIsNotKept() async throws {
        let pages = PageStore(service: service), gate = Gate()
        service.onBrowse = { [self] _ in await gate.wait(); return list(songs("mine")) }
        let old = Task { try await pages.page(target) }
        await settle()
        pages.startSession()
        gate.open()
        _ = try await old.value
        #expect(pages.cached(target) == nil)
    }

    @Test func refreshLoadsAgainButKeepsTheOldPageIfThatFails() async {
        let pages = PageStore(service: service), loader = PageLoader()
        service.onBrowse = { [self] _ in list(songs("A")) }
        await loader.load(pages, target: target)
        service.onBrowse = { _ in throw Failure() }
        pages.refresh()
        await loader.load(pages, target: target)
        #expect(service.browsed.count == 2 && ids(loader) == ["A"] && loader.error == nil)
        service.onBrowse = { [self] _ in list(songs("B")) }
        await loader.load(pages, target: target)
        #expect(ids(loader) == ["B"])
    }

    @Test func aRecheckedPageKeepsWhatScrollingLoaded() async {
        let pages = PageStore(service: service), loader = PageLoader()
        service.onBrowse = { [self] _ in list(songs("A"), more: "p2") }
        service.onContinuation = { _ in ContinuationResult(items: songs("B")) }
        await loader.load(pages, target: target)
        await loader.loadMore(service, shelfID: "list")
        await loader.load(pages, target: target, maxAge: 0)
        #expect(service.browsed.count == 2 && ids(loader) == ["A", "B"])
    }

    @Test func anotherPagesErrorIsShown() async {
        let pages = PageStore(service: service), loader = PageLoader()
        service.onBrowse = { [self] _ in list(songs("A")) }
        await loader.load(pages, target: target)
        service.onBrowse = { _ in throw Failure() }
        await loader.load(pages, target: BrowseTarget(browseId: "other"))
        #expect(loader.error == "It failed" && loader.page == nil && !loader.isLoading)
    }

    @Test func theCacheStaysSmall() async throws {
        let pages = PageStore(service: service, limit: 3)
        service.onBrowse = { _ in BrowsePage() }
        for i in 0..<5 { _ = try await pages.page(BrowseTarget(browseId: "\(i)")) }
        #expect(pages.cached(BrowseTarget(browseId: "0")) == nil)
        #expect(pages.cached(BrowseTarget(browseId: "4")) != nil)
    }

    // MARK: Library

    private func library(_ pages: PageStore) -> LibraryModel {
        let l = LibraryModel(service: service, pages: pages)
        l.isSignedIn = { true }
        return l
    }

    private var playlist: MediaItem {
        MediaItem(id: "P", kind: .playlist, title: "P", browse: BrowseTarget(browseId: "VLP", pageType: "MUSIC_PAGE_TYPE_PLAYLIST"))
    }

    @Test func addingALongListAddsAllOfItAndRefreshesThePlaylist() async throws {
        let pages = PageStore(service: service), l = library(pages)
        service.onBrowse = { [self] _ in list(songs("old")) }
        // Cached under a target that says more than the ID.
        _ = try await pages.page(playlist.browse!)
        service.onContinuation = { _ in ContinuationResult(items: songs("B", "C")) }
        l.add(songs("A"), continuing: "p2", to: playlist)
        await until("they're added") { service.added.first?.songs == ["A", "B", "C"] }
        #expect(service.added.first?.playlist == "P")
        await settle()
        #expect(pages.cached(playlist.browse!)?.age == .infinity)
    }

    @Test func aRefusedChangeIsTakenBack() async {
        let l = library(PageStore(service: service))
        var toast: String?
        l.onToast = { toast = $0 }
        service.onEdit = { throw Failure() }
        l.setSaved(true, item: playlist)
        #expect(l.isSaved(playlist))
        await until("it's taken back") { toast == "It failed" }
        #expect(!l.isSaved(playlist))
    }

    @Test func aNewPlaylistIsTheSameSidebarItemHoweverItIsKnown() {
        let created = SidebarItem.collection(BrowseTarget(browseId: "VLP"), title: "P")
        #expect(created == .collection(playlist.browse!, title: "Renamed"))
        #expect(created != .collection(BrowseTarget(browseId: "VLQ"), title: "P") && created != .home)
    }
}
