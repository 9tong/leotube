import Foundation
import Testing
import YTMusicKit
@testable import LeoTube

struct Failure: Error, LocalizedError {
    var errorDescription: String? { "It failed" }
}

/// YouTube Music for tests: answers come from closures, and can be held back
/// until the test lets them go.
@MainActor
final class StubService: MusicService {
    var onBrowse: (BrowseTarget) async throws -> BrowsePage = { _ in throw Failure() }
    var onContinuation: (String) async throws -> ContinuationResult = { _ in throw Failure() }
    var onNext: (WatchTarget) async throws -> WatchQueue = { _ in throw Failure() }
    var onNextContinuation: (String) async throws -> WatchQueue = { _ in throw Failure() }
    var onLyrics: (String) async throws -> Lyrics? = { _ in nil }
    var onRate: (String, LikeStatus) async throws -> Void = { _, _ in }
    var onEdit: () async throws -> Void = {}
    private(set) var browsed: [BrowseTarget] = []
    private(set) var continued: [String] = []
    private(set) var added: [(playlist: String, songs: [String])] = []
    private(set) var created: [[String]] = []

    func browse(_ target: BrowseTarget) async throws -> BrowsePage { browsed.append(target); return try await onBrowse(target) }
    func continuation(_ token: String) async throws -> ContinuationResult { continued.append(token); return try await onContinuation(token) }
    func next(_ target: WatchTarget) async throws -> WatchQueue { try await onNext(target) }
    func nextContinuation(_ token: String, playlistId: String?) async throws -> WatchQueue { try await onNextContinuation(token) }
    func lyrics(browseId: String) async throws -> Lyrics? { try await onLyrics(browseId) }
    func rate(videoId: String, _ status: LikeStatus) async throws { try await onRate(videoId, status) }
    func setSaved(playlistId: String, _ saved: Bool) async throws { try await onEdit() }
    func setSubscribed(channelId: String, _ subscribed: Bool) async throws { try await onEdit() }
    func createPlaylist(title: String, description: String, privacy: String, videoIds: [String]) async throws -> String? {
        try await onEdit(); created.append(videoIds); return "NEW"
    }
    func deletePlaylist(_ playlistId: String) async throws { try await onEdit() }
    func addToPlaylist(_ playlistId: String, videoIds: [String]) async throws { try await onEdit(); added.append((playlistId, videoIds)) }
    func removeFromPlaylist(_ playlistId: String, videoId: String, setVideoId: String) async throws { try await onEdit() }
}

/// Holds an answer back until `open()`.
@MainActor
final class Gate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if !isOpen { await withCheckedContinuation { waiting.append($0) } }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

/// An engine that only remembers what it was told.
@MainActor
final class FakeEngine: PlaybackEngine {
    var onState: ((EngineState) -> Void)?
    var onEvent: ((EngineEvent) -> Void)?
    private(set) var wantsPlayback = false
    private(set) var loads: [(id: String, time: Double, reload: Bool)] = []
    private(set) var seeks: [Double] = []

    func load(videoId: String, at time: Double, reload: Bool) { wantsPlayback = true; loads.append((videoId, time, reload)) }
    func play() { wantsPlayback = true }
    func pause() { wantsPlayback = false }
    func stop() { wantsPlayback = false }
    func seek(to seconds: Double) { seeks.append(seconds) }
    func setVolume(_ volume: Double) {}
    func setNowPlaying(title: String, artist: String, album: String?, artworkURL: URL?) {}

    /// The page reports the last song loaded, playing.
    func report(time: Double, duration: Double = 200) {
        onState?(EngineState(ready: true, time: time, duration: duration, paused: false, videoId: loads.last?.id))
    }

    func fail(_ status: String) {
        onState?(EngineState(videoId: loads.last?.id, problem: PlaybackProblem(status: status, reason: "说明")))
    }

    func end() { onEvent?(.ended) }
}

@MainActor
final class FakeNowPlaying: NowPlayingReporting {
    func configureCommands(_ player: PlaybackController) {}
    func claimMediaKeys(_ player: PlaybackController) {}
    func update(_ player: PlaybackController, onlyTime: Bool) {}
}

/// Settings of their own for each test.
func freshDefaults() -> UserDefaults {
    let name = "LeoTubeTests." + UUID().uuidString
    let d = UserDefaults(suiteName: name)!
    d.removePersistentDomain(forName: name)
    return d
}

func song(_ id: String) -> MediaItem { MediaItem(id: id, kind: .song, title: id, videoId: id) }
func songs(_ ids: String...) -> [MediaItem] { ids.map(song) }

/// Waits for something that happens in a task, up to a few seconds.
@MainActor
func until(_ what: Comment, timeout: Double = 5, _ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
    let end = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > end { Issue.record(what, sourceLocation: sourceLocation); return }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

/// Long enough for tasks that are ready to run to have run.
func settle() async { try? await Task.sleep(for: .milliseconds(60)) }
