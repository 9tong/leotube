import Foundation

/// What the app needs from YouTube Music. The app talks to this rather than to
/// `YTMusicClient` directly, so its queue and pages can be tested without a
/// network or an account.
public protocol MusicService: Sendable {
    // Pages
    func browse(_ target: BrowseTarget) async throws -> BrowsePage
    func continuation(_ token: String) async throws -> ContinuationResult
    // The play queue
    func next(_ target: WatchTarget) async throws -> WatchQueue
    func nextContinuation(_ token: String, playlistId: String?) async throws -> WatchQueue
    func lyrics(browseId: String) async throws -> Lyrics?
    // Library
    func rate(videoId: String, _ status: LikeStatus) async throws
    func setSaved(playlistId: String, _ saved: Bool) async throws
    func setSubscribed(channelId: String, _ subscribed: Bool) async throws
    func createPlaylist(title: String, description: String, privacy: String, videoIds: [String]) async throws -> String?
    func deletePlaylist(_ playlistId: String) async throws
    func addToPlaylist(_ playlistId: String, videoIds: [String]) async throws
    func removeFromPlaylist(_ playlistId: String, videoId: String, setVideoId: String) async throws
}

extension YTMusicClient: MusicService {}

public extension MusicService {
    /// The most songs taken from one playlist, in case a list never ends.
    static var longestList: Int { 5000 }

    /// All of a list: what is loaded, and the rest of it from the server.
    func items(_ loaded: [MediaItem], continuing token: String?) async throws -> [MediaItem] {
        var items = loaded, token = token, seen = Set<String>()
        while let t = token, items.count < Self.longestList, seen.insert(t).inserted {
            let r = try await continuation(t)
            items += r.allItems
            token = r.continuation
        }
        return items
    }

    /// All the songs of an album or playlist (or the song itself).
    func tracks(of item: MediaItem) async throws -> [MediaItem] {
        if item.videoId != nil { return [item] }
        if let target = item.browse, item.kind.isCollection {
            let page = try await browse(target)
            let tracks = try await items(page.tracks, continuing: page.shelves.first { $0.style == .list }?.continuation)
            if tracks.contains(where: { $0.videoId != nil }) { return tracks }
        }
        guard let pid = item.play?.playlistId ?? item.playlistId else { return [] }
        return try await next(WatchTarget(playlistId: pid)).items
    }
}
