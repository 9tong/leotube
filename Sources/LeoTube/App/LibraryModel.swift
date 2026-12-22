import Foundation
import Observation
import YTMusicKit

/// The user's library: their playlists, and everything that changes it.
@MainActor
@Observable
final class LibraryModel {
    /// Playlists and saved albums, as the sidebar lists them.
    private(set) var playlists: [MediaItem] = []
    /// What was saved, removed, subscribed to or unsubscribed from here, by
    /// playlist or channel ID: pages loaded before that still say otherwise.
    private(set) var changes: [String: Bool] = [:]

    @ObservationIgnored private let service: any MusicService
    @ObservationIgnored private let pages: PageStore
    @ObservationIgnored var isSignedIn: () -> Bool = { false }
    @ObservationIgnored var onToast: (String) -> Void = { _ in }
    @ObservationIgnored var onCreated: (_ target: BrowseTarget, _ title: String) -> Void = { _, _ in }
    @ObservationIgnored var onDeleted: (_ browseId: String) -> Void = { _ in }

    init(service: any MusicService, pages: PageStore) {
        self.service = service
        self.pages = pages
    }

    /// Playlists songs can be added to.
    var editablePlaylists: [MediaItem] {
        playlists.filter { p in
            guard p.kind == .playlist, let id = p.browse?.browseId else { return false }
            return id != "VLLM" && id != "VLSE" && !id.hasPrefix("VLRD")
        }
    }

    /// Another account: forget the old one's library.
    func reset() {
        playlists = []
        changes = [:]
    }

    func refreshPlaylists() async {
        guard isSignedIn() else { return }
        let session = pages.session
        do {
            let page = try await service.browse(BrowseTarget(browseId: LibraryTab.playlists.browseId))
            var items = page.shelves.flatMap(\.items)
            for shelf in page.shelves where shelf.continuation != nil {
                items += try await service.items([], continuing: shelf.continuation)
            }
            guard session == pages.session else { return }
            playlists = items.filter { $0.browse != nil && ($0.kind == .playlist || $0.kind == .album) }.uniqued()
        } catch {} // keep showing the ones we have
    }

    #if LEOTUBE_TOOLS
    /// For screenshots.
    func debugShow(_ items: [MediaItem]) { playlists = items }
    #endif

    // MARK: - Saving and subscribing

    /// Whether an album or playlist is in the library, as far as its card (or
    /// page: `known`) and the sidebar can tell.
    func isSaved(_ item: MediaItem) -> Bool {
        if let change = item.savedID.flatMap({ changes[$0] }) { return change }
        return item.saved ?? playlists.contains { $0.browse != nil && $0.browse?.browseId == item.browse?.browseId }
    }

    func isSaved(id: String, known: Bool?) -> Bool { changes[id] ?? known ?? false }

    func setSaved(_ saved: Bool, playlistId: String, title: String) {
        change(playlistId, to: saved) { try await $0.setSaved(playlistId: playlistId, saved) } done: { [self] in
            onToast(saved ? String(localized: "Added “\(title)” to your library") : String(localized: "Removed “\(title)” from your library"))
        }
    }

    /// Saves an album or playlist known only by its card. Some cards (the top
    /// search result) don't carry the playlist ID; the album's page does.
    func setSaved(_ saved: Bool, item: MediaItem) {
        if let pid = item.savedID {
            setSaved(saved, playlistId: pid, title: item.title)
        } else if let target = item.browse {
            Task {
                do {
                    guard let pid = try await pages.page(target).header?.playlistId else { throw YTMusicError.invalidResponse }
                    setSaved(saved, playlistId: pid, title: item.title)
                } catch { onToast(error.localizedDescription) }
            }
        }
    }

    func setSubscribed(_ subscribed: Bool, channelId: String, name: String) {
        change(channelId, to: subscribed) { try await $0.setSubscribed(channelId: channelId, subscribed) } done: { [self] in
            onToast(subscribed ? String(localized: "Subscribed to \(name)") : String(localized: "Unsubscribed from \(name)"))
        }
    }

    private func change(_ id: String, to value: Bool, _ request: @escaping (any MusicService) async throws -> Void,
                        done: @escaping () -> Void) {
        let before = changes[id]
        changes[id] = value
        Task {
            do {
                try await request(service)
                done()
                await reload()
            } catch {
                if changes[id] == value { changes[id] = before }
                onToast(error.localizedDescription)
            }
        }
    }

    /// Loads the library's lists again. They can trail a change by a moment,
    /// so once more a little later.
    private func reload() async {
        pages.libraryChanged()
        await refreshPlaylists()
        try? await Task.sleep(for: .seconds(3))
        pages.libraryChanged()
        await refreshPlaylists()
    }

    // MARK: - Playlists

    /// Adds songs, or all the songs of albums and playlists.
    func add(_ items: [MediaItem], continuing token: String? = nil, to playlist: MediaItem) {
        guard let browseId = playlist.browse?.browseId else { return }
        let id = browseId.hasPrefix("VL") ? String(browseId.dropFirst(2)) : browseId
        Task {
            do {
                let songs = try await songIDs(items, continuing: token)
                guard !songs.isEmpty else { onToast(String(localized: "There are no songs to add")); return }
                try await service.addToPlaylist(id, videoIds: songs)
                onToast(String(localized: "Added to \(playlist.title)"))
            } catch { onToast(error.localizedDescription) }
            // Even after an error: part of a long list may have been added.
            pages.changed(browseId: browseId)
            await reload()
        }
    }

    func createPlaylist(title: String, description: String, privacy: String, items: [MediaItem], continuing token: String? = nil) {
        Task {
            do {
                let songs = try await songIDs(items, continuing: token)
                let id = try await service.createPlaylist(title: title, description: description, privacy: privacy, videoIds: songs)
                onToast(String(localized: "Created “\(title)”"))
                if let id { onCreated(BrowseTarget(browseId: "VL" + id), title) }
            } catch { onToast(error.localizedDescription) }
            await reload()
        }
    }

    func deletePlaylist(_ playlistId: String, title: String) {
        Task {
            do {
                try await service.deletePlaylist(playlistId)
                onToast(String(localized: "Deleted “\(title)”"))
                let browseId = "VL" + playlistId
                playlists.removeAll { $0.browse?.browseId == browseId }
                pages.remove(browseId: browseId)
                onDeleted(browseId)
                await reload()
            } catch { onToast(error.localizedDescription) }
        }
    }

    /// True if the song was removed.
    func remove(_ item: MediaItem, from playlistId: String) async -> Bool {
        guard let vid = item.videoId, let set = item.setVideoId else { return false }
        do {
            try await service.removeFromPlaylist(playlistId, videoId: vid, setVideoId: set)
            onToast(String(localized: "Removed “\(item.title)”"))
            pages.remove(browseId: "VL" + playlistId)
            pages.libraryChanged()
            return true
        } catch {
            onToast(error.localizedDescription)
            return false
        }
    }

    private func songIDs(_ items: [MediaItem], continuing token: String?) async throws -> [String] {
        var ids: [String] = []
        for item in try await service.items(items, continuing: token) {
            ids += try await service.tracks(of: item).compactMap(\.videoId)
        }
        return ids
    }
}

extension Array where Element == MediaItem {
    func uniqued() -> [MediaItem] {
        var seen = Set<String>()
        return filter { seen.insert($0.id).inserted }
    }
}
