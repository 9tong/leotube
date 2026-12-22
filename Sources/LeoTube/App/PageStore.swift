import Foundation
import Observation
import YTMusicKit

/// The pages that have been loaded, kept for a while so going back is
/// instant, and what makes the ones on screen load again: another account or
/// language, Refresh, and changes to the library.
@MainActor
@Observable
final class PageStore {
    @ObservationIgnored let service: any MusicService
    /// Changes with the account and the content language: nothing from the
    /// old session may be shown or kept.
    private(set) var session = UUID()
    /// Goes up when the user asks for fresh pages.
    private var refreshes = 0
    /// Goes up when the library changes, so an open library list reloads.
    private var libraryRevision = 0

    /// How long a page counts as fresh.
    nonisolated static let maxAge: TimeInterval = 600
    @ObservationIgnored private let limit: Int
    @ObservationIgnored private var pages: [BrowseTarget: Entry] = [:]
    /// Goes up whenever pages are dropped or marked out of date, so an answer
    /// that was already on its way isn't kept as if it were new.
    @ObservationIgnored private var revision = 0

    private struct Entry {
        var page: BrowsePage
        var date: Date
        var used: Date
    }

    init(service: any MusicService, limit: Int = 60) {
        self.service = service
        self.limit = limit
    }

    /// For `.task(id:)`: changes when the page has to be looked at again.
    func key(_ target: BrowseTarget) -> TaskKey {
        TaskKey(target: target, session: session, refreshes: refreshes,
                libraryRevision: Self.isLibrary(target) ? libraryRevision : 0)
    }

    struct TaskKey: Hashable {
        var target: BrowseTarget
        var session: UUID
        var refreshes: Int
        var libraryRevision: Int
    }

    // MARK: - Reading

    /// The page as last loaded, and how many seconds ago that was (infinite if
    /// it's known to be out of date).
    func cached(_ target: BrowseTarget) -> (page: BrowsePage, age: TimeInterval)? {
        guard let e = pages[target] else { return nil }
        pages[target]?.used = .now
        return (e.page, e.date == .distantPast ? .infinity : Date().timeIntervalSince(e.date))
    }

    func page(_ target: BrowseTarget) async throws -> BrowsePage {
        if let c = cached(target), c.age < Self.maxAge { return c.page }
        return try await fetch(target)
    }

    /// Loads the page from YouTube Music, whatever is kept.
    func fetch(_ target: BrowseTarget) async throws -> BrowsePage {
        let started = revision
        let page = try await service.browse(target)
        if started == revision {
            pages[target] = Entry(page: page, date: .now, used: .now)
            if pages.count > limit, let oldest = pages.min(by: { $0.value.used < $1.value.used })?.key { pages[oldest] = nil }
        }
        return page
    }

    // MARK: - Out of date

    /// Another account or language: forget everything.
    func startSession() {
        revision += 1
        pages = [:]
        session = UUID()
    }

    /// Loads the open pages again. What they show stays until then.
    func refresh() {
        expire { _ in true }
        refreshes += 1
    }

    /// An album or playlist changed.
    func changed(browseId: String) { expire { $0.browseId == browseId } }

    func remove(browseId: String) {
        revision += 1
        pages = pages.filter { $0.key.browseId != browseId }
    }

    func libraryChanged() {
        expire(where: Self.isLibrary)
        libraryRevision += 1
    }

    private func expire(where matches: (BrowseTarget) -> Bool) {
        revision += 1
        for target in pages.keys where matches(target) { pages[target]?.date = .distantPast }
    }

    private static func isLibrary(_ target: BrowseTarget) -> Bool {
        LibraryTab.allCases.contains { $0.browseId == target.browseId }
    }
}
