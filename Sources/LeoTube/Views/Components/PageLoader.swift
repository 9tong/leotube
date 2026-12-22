import Observation
import SwiftUI
import YTMusicKit

/// Loads a browse page and its continuations.
@MainActor
@Observable
final class PageLoader {
    private(set) var page: BrowsePage?
    private(set) var error: String?
    private(set) var isLoading = false
    private(set) var loadedTarget: BrowseTarget?
    /// The next part of a list couldn't be loaded. It's tried again when asked.
    private(set) var moreFailed = false

    @ObservationIgnored private var session: UUID?
    /// The latest request; answers to earlier ones are dropped.
    @ObservationIgnored private var request = 0
    @ObservationIgnored private var more: [String: Task<Void, Never>] = [:]

    /// Shows `target`. A page loaded before shows at once, and is brought up
    /// to date if that was more than `maxAge` seconds ago.
    func load(_ pages: PageStore, target: BrowseTarget, maxAge: TimeInterval = PageStore.maxAge) async {
        let current = pages.session
        if session != current {
            // Another account's page mustn't stay on screen.
            page = nil
            loadedTarget = nil
            session = current
        }
        request += 1
        let mine = request
        error = nil
        let cached = pages.cached(target)
        if let cached, loadedTarget != target || page == nil { show(cached.page, for: target) }
        let hasPage = page != nil && loadedTarget == target
        if hasPage, let cached, cached.age < maxAge { isLoading = false; return }

        isLoading = !hasPage
        do {
            let new = try await pages.fetch(target)
            guard mine == request, current == pages.session else { return }
            // Nothing new: keep the items loaded by scrolling.
            let isSame = hasPage && cached?.age.isFinite == true && page.map { Self.isUnchanged($0, new) } == true
            if !isSame { withAnimation(.easeOut(duration: 0.25)) { show(new, for: target) } }
        } catch {
            guard mine == request else { return }
            // An old page beats an error message, unless it's another page.
            if !Self.isCancellation(error), !hasPage {
                page = nil
                loadedTarget = target
                self.error = error.localizedDescription
            }
        }
        isLoading = false
    }

    private func show(_ new: BrowsePage, for target: BrowseTarget) {
        page = new
        loadedTarget = target
        moreFailed = false
    }

    private static func isUnchanged(_ old: BrowsePage, _ new: BrowsePage) -> Bool {
        func ids(_ s: Shelf) -> [String?] { s.items.map { $0.browse?.browseId ?? $0.videoId } }
        return old.header == new.header && old.shelves.count >= new.shelves.count && zip(old.shelves, new.shelves).allSatisfy {
            ids($0).starts(with: ids($1)) && ($1.continuation != nil || $0.items.count == $1.items.count)
        } && (old.shelves.count == new.shelves.count || new.continuation != nil)
    }

    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    // MARK: - More

    /// Where the next part of the page (more shelves), or of one shelf (more
    /// items), comes from.
    func continuation(shelfID: String?) -> String? {
        guard let shelfID else { return page?.continuation }
        return page?.shelves.first { $0.id == shelfID }?.continuation
    }

    /// Fetches it. Scrolling away doesn't stop it; the answer goes where its
    /// token came from, or nowhere if the page has changed meanwhile.
    func loadMore(_ service: any MusicService, shelfID: String? = nil) async {
        guard let token = continuation(shelfID: shelfID) else { return }
        if let running = more[token] { return await running.value }
        moreFailed = false
        let task = Task {
            defer { more[token] = nil }
            do {
                let r = try await service.continuation(token)
                guard continuation(shelfID: shelfID) == token else { return }
                append(r, token: token, shelfID: shelfID)
            } catch {
                if continuation(shelfID: shelfID) == token { moreFailed = true }
            }
        }
        more[token] = task
        await task.value
    }

    private func append(_ r: ContinuationResult, token: String, shelfID: String?) {
        let next = r.continuation == token ? nil : r.continuation
        guard let shelfID else {
            let existing = Set(page?.shelves.map(\.id) ?? [])
            page?.shelves += r.shelves.map { s in
                var s = s
                if existing.contains(s.id) { s.id += "-\(UUID().uuidString.prefix(6))" }
                return s
            }
            page?.continuation = next
            return
        }
        guard let i = page?.shelves.firstIndex(where: { $0.id == shelfID }) else { return }
        var seen = Set(page?.shelves[i].items.map(\.id) ?? [])
        let album = page?.header?.kind == .album ? page?.header : nil
        page?.shelves[i].items += r.allItems.map { item in
            var item = item
            if !seen.insert(item.id).inserted {
                item.id += "#\(UUID().uuidString.prefix(8))"
                seen.insert(item.id)
            }
            if let album, item.artwork.isEmpty { item.artwork = album.artwork }
            return item
        }
        page?.shelves[i].continuation = next
    }

    func removeItem(_ id: String, shelfID: String) {
        guard let i = page?.shelves.firstIndex(where: { $0.id == shelfID }) else { return }
        page?.shelves[i].items.removeAll { $0.id == id }
    }
}

/// The end of a page, or of one of its shelves, that isn't all loaded: loads
/// the next part when it scrolls into view. Nothing once everything is there.
struct LoadMoreRow: View {
    @Environment(AppModel.self) private var app
    let loader: PageLoader
    var shelfID: String?

    var body: some View {
        if let token = loader.continuation(shelfID: shelfID) {
            Group {
                if loader.moreFailed {
                    RetryRow { Task { await loader.loadMore(app.client, shelfID: shelfID) } }
                } else {
                    ProgressView()
                        .task(id: token) { await loader.loadMore(app.client, shelfID: shelfID) }
                }
            }
            .frame(maxWidth: .infinity)
            .padding()
        }
    }
}

struct RetryRow: View {
    var retry: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text("Couldn’t load more").foregroundStyle(.secondary)
            Button("Try Again", action: retry)
        }
        .font(.system(size: 13))
    }
}
