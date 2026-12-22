import Foundation
import Observation
import os
import YTMusicKit

enum RepeatMode: String, Codable {
    case off, all, one

    var next: RepeatMode {
        switch self {
        case .off: return .all
        case .all: return .one
        case .one: return .off
        }
    }

    var symbol: String { self == .one ? "repeat.1" : "repeat" }

    var title: String {
        switch self {
        case .off: return String(localized: "Off")
        case .all: return String(localized: "All")
        case .one: return String(localized: "One")
        }
    }
}

enum LyricsState: Equatable {
    case idle, loading, loaded(Lyrics), unavailable, failed
}

/// A queue to start playing, as an album, playlist or radio gives it.
struct QueueStart {
    var items: [MediaItem]
    var index = 0
    /// Where a radio's next songs come from.
    var radio: RadioToken?

    struct RadioToken: Equatable {
        var token: String
        var playlistId: String?
    }

    init(items: [MediaItem], index: Int = 0, radio: RadioToken? = nil) {
        self.items = items
        self.index = index
        self.radio = radio
    }

    init(_ q: WatchQueue, playing videoId: String? = nil) {
        self.init(items: q.items, index: q.items.firstIndex { videoId != nil && $0.videoId == videoId } ?? 0, radio: RadioToken(q))
    }
}

private extension QueueStart.RadioToken {
    init?(_ q: WatchQueue) {
        guard let token = q.continuation else { return nil }
        self.init(token: token, playlistId: q.playlistId)
    }
}

/// Plays the queue. Owns shuffle/repeat, radio continuation and autoplay, and
/// drives the engine one song at a time.
///
/// Two kinds of loading go on beside playback, each at most once at a time: a
/// *request* for a new queue (the latest click wins), and an *extension* that
/// adds songs to the queue that is playing (dropped as soon as another queue
/// starts). Both are cancelled rather than ignored, so an answer that comes
/// late can't change a queue it wasn't meant for.
@MainActor
@Observable
final class PlaybackController {
    private(set) var queue = PlayQueue()
    private(set) var isPlaying = false {
        didSet { if isPlaying != oldValue { updateActivity() } }
    }
    private(set) var isBuffering = false
    /// A new queue is being fetched, or the next song at the end of this one.
    private(set) var isLoadingQueue = false
    /// Play was pressed but nothing is audible yet: the queue is still being
    /// fetched, or the song is buffering.
    var isStarting: Bool { isLoadingQueue || (isBuffering && isPlaying) }
    private(set) var isAd = false
    private(set) var duration: Double = 0
    private(set) var sourceTitle: String?
    private(set) var lyrics: LyricsState = .idle
    private(set) var relatedBrowseId: String?
    /// Whether what YouTube knows about the song (lyrics, related music) has
    /// been fetched.
    private(set) var trackInfo: LoadState = .idle
    private(set) var problem: PlaybackProblem?
    private(set) var shuffle = false { didSet { defaults.set(shuffle, forKey: "shuffle") } }
    var repeatMode: RepeatMode = .off { didSet { defaults.set(repeatMode.rawValue, forKey: "repeatMode") } }
    var volume: Double = 0.8 {
        didSet {
            guard volume != oldValue else { return }
            engine.setVolume(volume)
            defaults.set(volume, forKey: "volume")
        }
    }
    var autoplay: Bool = true { didSet { defaults.set(autoplay, forKey: "autoplay") } }

    /// Last reported position, plus the moment it was reported, so the UI can
    /// interpolate smoothly between engine polls.
    private(set) var timeAnchor: (time: Double, date: Date) = (0, .now)
    private(set) var likes: [String: LikeStatus] = [:]

    enum LoadState { case idle, loading, loaded, failed }

    @ObservationIgnored let engine: any PlaybackEngine
    @ObservationIgnored let wake: WakeGuard
    @ObservationIgnored private let service: any MusicService
    @ObservationIgnored private let nowPlaying: any NowPlayingReporting
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let savesSession: Bool

    /// Fetches a queue to replace this one.
    @ObservationIgnored private var requestTask: Task<Void, Never>?
    /// Fetches more songs for this queue.
    @ObservationIgnored private var extendTask: Task<Void, Never>?
    /// The current song is over (or was skipped) and the next one is still
    /// being fetched.
    @ObservationIgnored private var waitsForNext = false
    @ObservationIgnored private var radio: QueueStart.RadioToken?
    /// The rest of the playlist that is playing, still on the server.
    @ObservationIgnored private var listToken: String?
    /// The playlist was started shuffled, so its other songs are mixed in.
    @ObservationIgnored private var mixesList = false

    @ObservationIgnored private var lyricsBrowseId: String?
    @ObservationIgnored private var trackInfoTask: Task<Void, Never>?
    /// False until the current song was handed to the engine (a queue restored
    /// at launch), or when it has to be loaded again (after a problem).
    @ObservationIgnored private var isLoaded = false
    @ObservationIgnored private var skipTask: Task<Void, Never>?
    @ObservationIgnored private var problemsInARow = 0
    @ObservationIgnored private var likeTasks: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    /// How many views show lyrics: the side panel and Now Playing both can.
    @ObservationIgnored private var lyricsViewers = 0
    @ObservationIgnored var onToast: ((String) -> Void)?
    @ObservationIgnored var onSignInRequired: ((String) -> Void)?
    @ObservationIgnored var isSignedIn: () -> Bool = { false }

    private static let log = Logger(subsystem: "com.leo.LeoTube", category: "playback")

    init(engine: any PlaybackEngine, service: any MusicService, nowPlaying: any NowPlayingReporting, wake: WakeGuard,
         defaults: UserDefaults = .standard, savesSession: Bool = true) {
        self.engine = engine
        self.service = service
        self.nowPlaying = nowPlaying
        self.wake = wake
        self.defaults = defaults
        self.savesSession = savesSession
        if defaults.object(forKey: "volume") != nil { volume = defaults.double(forKey: "volume") }
        if let r = defaults.string(forKey: "repeatMode"), let m = RepeatMode(rawValue: r) { repeatMode = m }
        if defaults.object(forKey: "autoplay") != nil { autoplay = defaults.bool(forKey: "autoplay") }
        shuffle = defaults.bool(forKey: "shuffle")
        engine.setVolume(volume)
        engine.onState = { [weak self] s in self?.apply(s) }
        engine.onEvent = { [weak self] e in self?.handle(e) }
        nowPlaying.configureCommands(self)
        restoreSession()
    }

    // MARK: - Derived

    var current: MediaItem? { queue.current?.item }
    var index: Int { queue.index }

    func time(at date: Date) -> Double {
        guard isPlaying, !isBuffering else { return timeAnchor.time }
        let t = timeAnchor.time + date.timeIntervalSince(timeAnchor.date)
        return duration > 0 ? min(t, duration) : t
    }

    func likeStatus(for item: MediaItem) -> LikeStatus {
        guard let v = item.videoId else { return .indifferent }
        return likes[v] ?? item.likeStatus ?? .indifferent
    }

    // MARK: - Starting a queue

    /// Plays a single song and builds a radio queue around it, like YouTube Music.
    func playRadio(from item: MediaItem) {
        guard let vid = item.videoId else { return }
        start(QueueStart(items: [item]), source: String(localized: "Radio · \(item.title)"))
        extendQueue(.radio(vid))
    }

    /// Plays a list from the song at `startAt`. `continuation` is where the
    /// rest of the list is, when only part of it has been loaded.
    func play(items: [MediaItem], startAt: Int = 0, source: String? = nil, continuation: String? = nil) {
        let playable = items.indices.filter { items[$0].videoId != nil }
        guard !playable.isEmpty else { return }
        start(QueueStart(items: playable.map { items[$0] }, index: playable.firstIndex { $0 >= startAt } ?? 0), source: source,
              listToken: continuation)
    }

    func shufflePlay(items: [MediaItem], source: String?, continuation: String? = nil) {
        let playable = items.filter { $0.videoId != nil }.shuffled()
        guard !playable.isEmpty else { return }
        start(QueueStart(items: playable), source: source, listToken: continuation, mixed: true)
    }

    func play(target: WatchTarget, source: String? = nil, shuffled: Bool = false) {
        let service = service
        play(source: source) {
            var s = QueueStart(try await service.next(target), playing: target.videoId)
            if shuffled, target.params == nil {
                s.items.shuffle()
                s.index = 0
            }
            return s
        }
    }

    /// Fetches a queue and plays it. If something else is started meanwhile,
    /// this is dropped: the latest click wins.
    func play(source: String?, _ fetch: @escaping () async throws -> QueueStart) {
        requestTask?.cancel()
        isLoadingQueue = true
        requestTask = Task {
            do {
                let s = try await fetch()
                guard !Task.isCancelled else { return }
                requestTask = nil
                isLoadingQueue = waitsForNext
                guard s.items.contains(where: { $0.videoId != nil }) else { onToast?(String(localized: "Nothing to play here")); return }
                start(s, source: source)
            } catch {
                guard !Task.isCancelled else { return }
                requestTask = nil
                isLoadingQueue = waitsForNext
                onToast?(error.localizedDescription)
            }
        }
    }

    private func start(_ s: QueueStart, source: String?, listToken: String? = nil, mixed: Bool = false) {
        dropRequest()
        dropExtension()
        radio = s.radio
        self.listToken = listToken
        mixesList = mixed
        queue = PlayQueue(s.items, index: s.index)
        sourceTitle = source
        if shuffle { queue.shuffle() }
        startCurrent()
        saveSession()
    }

    private func dropRequest() {
        requestTask?.cancel()
        requestTask = nil
        isLoadingQueue = waitsForNext
    }

    /// Nothing more is added to this queue.
    private func dropExtension() {
        extendTask?.cancel()
        extendTask = nil
        radio = nil
        listToken = nil
        stopWaiting()
    }

    private func stopWaiting() {
        waitsForNext = false
        isLoadingQueue = requestTask != nil
    }

    private func startCurrent(at time: Double = 0, reload: Bool = false) {
        guard let entry = queue.current, let vid = entry.item.videoId else { return }
        skipTask?.cancel()
        stopWaiting()
        problem = nil
        isAd = false
        duration = entry.item.durationSeconds ?? 0
        timeAnchor = (time, .now)
        isPlaying = true
        isBuffering = true
        isLoaded = true
        engine.load(videoId: vid, at: time, reload: reload)
        nowPlaying.update(self, onlyTime: false)
        resetTrackInfo()
        loadTrackInfo()
        extendIfNeeded()
    }

    // MARK: - Lyrics and related music

    private func resetTrackInfo() {
        trackInfoTask?.cancel()
        trackInfo = .idle
        lyrics = .idle
        lyricsBrowseId = nil
        relatedBrowseId = nil
    }

    /// Fetches what YouTube knows about the current song: its lyrics and
    /// related music, the user's rating, and details its card didn't have.
    func loadTrackInfo() {
        guard trackInfo == .idle || trackInfo == .failed, let entry = queue.current, let vid = entry.item.videoId else { return }
        trackInfo = .loading
        trackInfoTask = Task {
            do {
                let q = try await service.next(WatchTarget(videoId: vid))
                guard !Task.isCancelled else { return }
                lyricsBrowseId = q.lyricsBrowseId
                relatedBrowseId = q.relatedBrowseId
                trackInfo = .loaded
                if likes[vid] == nil, let s = q.likeStatus { likes[vid] = s }
                if let detailed = q.items.first(where: { $0.videoId == vid }) {
                    queue.update(entry.id) { $0.fillIn(from: detailed) }
                    nowPlaying.update(self, onlyTime: false)
                }
            } catch {
                guard !Task.isCancelled else { return }
                trackInfo = .failed
            }
            if lyricsViewers > 0 { loadLyricsIfNeeded() }
        }
    }

    /// Lyrics are fetched only while something shows them.
    func lyricsAppeared() {
        lyricsViewers += 1
        loadLyricsIfNeeded()
    }

    func lyricsDisappeared() { lyricsViewers -= 1 }

    private func loadLyricsIfNeeded() {
        guard lyrics == .idle, let id = queue.current?.id else { return }
        switch trackInfo {
        case .idle: loadTrackInfo() // comes back here when it's done
        case .loading: break
        case .failed: lyrics = .failed
        case .loaded:
            guard let browseId = lyricsBrowseId else { lyrics = .unavailable; return }
            lyrics = .loading
            Task {
                let result: LyricsState
                do { result = try await service.lyrics(browseId: browseId).map { .loaded($0) } ?? .unavailable }
                catch { result = .failed }
                if queue.current?.id == id { lyrics = result }
            }
        }
    }

    func retryLyrics() {
        guard lyrics == .failed else { return }
        lyrics = .idle
        if trackInfo == .failed { trackInfo = .idle }
        loadLyricsIfNeeded()
    }

    // MARK: - Transport

    /// Reloads the current song from scratch (after a session change).
    func retryCurrent() {
        guard current != nil else { return }
        startCurrent(at: timeAnchor.time, reload: true)
    }

    func togglePlayPause() {
        isPlaying ? pause() : resume()
    }

    /// Play from outside the app: media keys, Control Center, headphones, or
    /// the web page's media session (where macOS often sends the media keys).
    /// Ignored while the Mac sleeps and right after it wakes: see `WakeGuard`.
    func remotePlay(from source: String) {
        switch wake.hold() {
        case .asleep:
            Self.log.notice("Ignored a play command from \(source, privacy: .public) while the Mac was asleep")
        case .justWoke(let seconds):
            Self.log.notice("Ignored a play command from \(source, privacy: .public) \(seconds, format: .fixed(precision: 2))s after waking")
        case nil:
            resume()
        }
    }

    /// Play or pause from outside the app; see `remotePlay(from:)`.
    func remoteTogglePlayPause(from source: String) {
        isPlaying ? pause() : remotePlay(from: source)
    }

    func resume() {
        guard current != nil else { return }
        #if LEOTUBE_TOOLS
        if debugOnResume?() == true { return }
        #endif
        guard isLoaded else {
            startCurrent(at: timeAnchor.time > 5 ? timeAnchor.time : 0, reload: problem != nil)
            return
        }
        stopWaiting()
        // The queue stopped at the end of this song: play it again.
        if duration > 0, timeAnchor.time > duration - 1 { seek(to: 0) }
        engine.play()
        isPlaying = true
        timeAnchor = (timeAnchor.time, .now)
        nowPlaying.update(self, onlyTime: false)
    }

    func pause() {
        timeAnchor = (time(at: .now), .now)
        skipTask?.cancel()
        stopWaiting()
        engine.pause()
        isPlaying = false
        nowPlaying.update(self, onlyTime: false)
    }

    func next() { advance() }

    func previous() {
        if time(at: .now) > 4 || queue.index <= 0 {
            seek(to: 0)
            return
        }
        jump(to: queue.index - 1)
    }

    func jump(to i: Int) {
        guard queue.select(i) else { return }
        dropRequest()
        startCurrent()
        saveSession()
    }

    func seek(to t: Double) {
        let clamped = max(0, duration > 0 ? min(t, duration - 0.5) : t)
        if isLoaded { engine.seek(to: clamped) } // otherwise it starts there
        timeAnchor = (clamped, .now)
        nowPlaying.update(self, onlyTime: false)
    }

    func skip(by seconds: Double) { seek(to: time(at: .now) + seconds) }

    func toggleShuffle() {
        shuffle.toggle()
        if shuffle { queue.shuffle() } else { queue.unshuffle(); mixesList = false }
        saveSession()
    }

    /// Goes on to the next song. At the end of the queue: starts over
    /// (repeat), or waits for the songs still on the server or for autoplay.
    private func advance() {
        if queue.select(queue.index + 1) {
            startCurrent()
            saveSession()
        } else if repeatMode == .all, listToken == nil, queue.select(0) {
            startCurrent()
            saveSession()
        } else if !queue.isEmpty {
            waitForNext()
        }
    }

    // MARK: - More songs

    private enum Extension {
        /// Songs like this one: a radio's first songs, or autoplay.
        case radio(String)
        case moreRadio(QueueStart.RadioToken)
        /// The next page of the playlist.
        case list(String)
    }

    private func waitForNext() {
        waitsForNext = true
        isLoadingQueue = true
        guard extendTask == nil else { return } // on their way already
        if let step = nextExtension { extendQueue(step) } else { startAutoplay() }
    }

    private var nextExtension: Extension? {
        if let listToken { return .list(listToken) }
        if let radio { return .moreRadio(radio) }
        return nil
    }

    private func startAutoplay() {
        if autoplay, let last = queue.entries.last?.item, let vid = last.videoId {
            extendQueue(.radio(vid), autoplayAfter: last)
        } else {
            stopAtEnd()
        }
    }

    private func stopAtEnd() {
        stopWaiting()
        engine.pause()
        isPlaying = false
        isBuffering = false
        timeAnchor = (duration, .now)
        nowPlaying.update(self, onlyTime: false)
    }

    /// Keeps songs coming: all of a playlist, so the queue shows it and
    /// shuffling covers it, and a radio's next songs when it runs low.
    private func extendIfNeeded() {
        guard extendTask == nil, let step = nextExtension else { return }
        if case .moreRadio = step, queue.upNextCount > 3 { return }
        extendQueue(step)
    }

    private func extendQueue(_ step: Extension, autoplayAfter last: MediaItem? = nil) {
        guard extendTask == nil else { return }
        extendTask = Task {
            let added = try? await fetch(step)
            guard !Task.isCancelled else { return }
            extendTask = nil
            if let added {
                if added > 0, let last, sourceTitle != nil { sourceTitle = String(localized: "Autoplay · similar to \(last.title)") }
                saveSession()
            }
            if waitsForNext {
                if queue.hasNext { advance(); return }
                switch step {
                case .radio: stopAtEnd()
                case .list where added != nil: waitForNext()
                case .list, .moreRadio: startAutoplay()
                }
            } else if case .list = step, added != nil {
                extendIfNeeded()
            }
        }
    }

    /// Fetches and adds songs; the number of new ones.
    private func fetch(_ step: Extension) async throws -> Int {
        switch step {
        case .radio(let vid):
            let q = try await service.next(WatchTarget(videoId: vid, playlistId: "RDAMVM" + vid, params: "wAEB"))
            guard !Task.isCancelled else { return 0 }
            radio = QueueStart.RadioToken(q)
            if let entry = queue.current, let detailed = q.items.first(where: { $0.videoId == entry.item.videoId }) {
                queue.update(entry.id) { $0.fillIn(from: detailed) }
                nowPlaying.update(self, onlyTime: false)
            }
            return queue.appendNew(q.items)
        case .moreRadio(let r):
            let q = try await service.nextContinuation(r.token, playlistId: r.playlistId)
            guard !Task.isCancelled else { return 0 }
            radio = q.continuation.map { .init(token: $0, playlistId: q.playlistId ?? r.playlistId) }
            return queue.appendNew(q.items)
        case .list(let token):
            let r = try await service.continuation(token)
            guard !Task.isCancelled else { return 0 }
            // A list that never ends stops somewhere.
            listToken = queue.entries.count < YTMusicClient.longestList && r.continuation != token ? r.continuation : nil
            let songs = r.allItems.filter { $0.videoId != nil }
            queue.append(songs, mixedIn: shuffle || mixesList)
            return songs.count
        }
    }

    // MARK: - Queue editing

    func playNext(_ items: [MediaItem]) {
        let playable = items.filter { $0.videoId != nil }
        guard !playable.isEmpty else { return }
        if current == nil { play(items: playable); return }
        queue.insertNext(playable)
        onToast?(playable.count == 1 ? String(localized: "Playing “\(playable[0].title)” next")
                    : String(localized: "\(playable.count) songs will play next"))
        saveSession()
    }

    func addToQueue(_ items: [MediaItem]) {
        let playable = items.filter { $0.videoId != nil }
        guard !playable.isEmpty else { return }
        if current == nil { play(items: playable); return }
        queue.append(playable)
        onToast?(playable.count == 1 ? String(localized: "Added “\(playable[0].title)” to queue")
                    : String(localized: "Added \(playable.count) songs to queue"))
        saveSession()
    }

    func remove(at offsets: IndexSet) {
        if queue.remove(at: offsets) {
            if queue.isEmpty { clear() } else if isPlaying { startCurrent() } else { cueCurrent() }
        }
        saveSession()
    }

    /// Moves items within "up next" (offsets relative to the full queue).
    func move(from source: IndexSet, to destination: Int) {
        queue.move(from: source, to: destination)
        saveSession()
    }

    func clearUpNext() {
        dropExtension()
        queue.clearUpNext()
        saveSession()
    }

    func clear() {
        dropRequest()
        dropExtension()
        skipTask?.cancel()
        engine.stop()
        queue = PlayQueue()
        isPlaying = false
        isBuffering = false
        isLoaded = false
        timeAnchor = (0, .now)
        duration = 0
        sourceTitle = nil
        problem = nil
        resetTrackInfo()
        nowPlaying.update(self, onlyTime: false)
        saveSession()
    }

    /// Shows the current song, ready to play from the start, without playing it.
    private func cueCurrent() {
        engine.stop()
        isLoaded = false
        isBuffering = false
        timeAnchor = (0, .now)
        duration = current?.durationSeconds ?? 0
        problem = nil
        resetTrackInfo()
        if lyricsViewers > 0 { loadLyricsIfNeeded() }
        nowPlaying.update(self, onlyTime: false)
    }

    // MARK: - Likes

    func setLike(_ status: LikeStatus, for item: MediaItem) {
        guard let vid = item.videoId else { return }
        let before = likes[vid], earlier = likeTasks[vid]?.task, id = UUID()
        likes[vid] = status
        // One at a time, or quick clicks could arrive in the wrong order.
        let task = Task {
            await earlier?.value
            guard !Task.isCancelled else { return }
            do { try await service.rate(videoId: vid, status) }
            catch {
                // A newer click has its own answer coming.
                if likeTasks[vid]?.id == id { likes[vid] = before }
                onToast?(String(localized: "Couldn’t update rating: \(error.localizedDescription)"))
            }
            if likeTasks[vid]?.id == id { likeTasks[vid] = nil }
        }
        likeTasks[vid] = (id, task)
    }

    func toggleLike(_ item: MediaItem) {
        setLike(likeStatus(for: item) == .like ? .indifferent : .like, for: item)
    }

    /// Another account (or none) is signed in: forget what was the old one's.
    func accountChanged() {
        likeTasks.values.forEach { $0.task.cancel() }
        likeTasks = [:]
        likes = [:]
        guard current != nil else { return }
        resetTrackInfo()
        if isLoaded || lyricsViewers > 0 { loadTrackInfo() }
    }

    // MARK: - Engine callbacks

    private func apply(_ s: EngineState) {
        guard isLoaded else { return }
        isAd = s.isAd
        if s.isAd {
            isBuffering = false
            isPlaying = !s.paused
            return
        }
        if s.videoId != nil, s.videoId != current?.videoId { return }
        if let p = s.problem {
            if problem == nil { handle(p) }
            return
        }
        if s.duration > 0 { duration = s.duration }
        // While a freshly loaded track hasn't started yet, keep showing the
        // intended "playing" state with a buffering indicator.
        let starting = isBuffering && s.paused && (s.time < 0.5 || s.isResuming)
        if !starting { isPlaying = !s.paused }
        isBuffering = s.buffering || starting
        let drift = abs(time(at: .now) - s.time)
        if drift > 0.35 || !isPlaying || s.paused { timeAnchor = (s.time, .now) }
        if s.time > 1, !s.isResuming { problemsInARow = 0 }
        nowPlaying.update(self, onlyTime: true)
    }

    private func handle(_ p: PlaybackProblem) {
        problem = p
        problemsInARow += 1
        // Signed in, YouTube asks for that only for single songs (private ones).
        switch p.kind == .signIn && isSignedIn() ? .unplayable : p.kind {
        case .signIn:
            // Skipping would just fail again.
            stopForProblem()
            onSignInRequired?(p.message)
        case .network:
            stopForProblem()
            onToast?(p.message)
        case .unplayable where problemsInARow < 3:
            onToast?(String(localized: "Can’t play “\(current?.title ?? "")”: \(p.message)"))
            skipTask = Task {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                advance()
            }
        case .unplayable:
            stopForProblem()
            onToast?(String(localized: "Playback stopped: \(p.message)"))
        }
    }

    /// Stops here; Play tries this song again, from where it was.
    private func stopForProblem() {
        engine.pause()
        isLoaded = false
        isPlaying = false
        isBuffering = false
        nowPlaying.update(self, onlyTime: false)
    }

    private func handle(_ e: EngineEvent) {
        switch e {
        case .ended:
            guard isLoaded else { return }
            if repeatMode == .one {
                seek(to: 0)
                engine.play()
            } else {
                advance()
            }
        case .play:
            // Only our own commands start playback (see PlayerEngine.wantsPlayback).
            if engine.wantsPlayback, isLoaded { isPlaying = true }
        case .remote(let action, let t):
            switch action {
            case "next": next()
            case "previous": previous()
            case "play": remotePlay(from: "the web page")
            case "pause": pause()
            case "seek": if let t { seek(to: t) }
            default: break
            }
        }
    }

    // MARK: - Session

    /// Keeps App Nap from throttling the timers that drive track changes
    /// while music is playing in the background.
    @ObservationIgnored private var activity: NSObjectProtocol?

    private func updateActivity() {
        if isPlaying, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                             reason: "Playing music")
        } else if !isPlaying, let a = activity {
            ProcessInfo.processInfo.endActivity(a)
            activity = nil
        }
    }

    private struct Session: Codable {
        var queue: [MediaItem]
        var index: Int
        var order: [Int]?
        var time: Double
        var source: String?
    }

    func saveSession() {
        guard savesSession else { return }
        let q = queue.saved()
        let s = Session(queue: q.queue, index: q.index, order: q.order, time: time(at: .now), source: sourceTitle)
        if let data = try? JSONEncoder().encode(s) { defaults.set(data, forKey: "session") }
    }

    private func restoreSession() {
        guard let data = defaults.data(forKey: "session"),
              let s = try? JSONDecoder().decode(Session.self, from: data),
              let q = PlayQueue(PlayQueue.Saved(queue: s.queue, index: s.index, order: s.order)) else { return }
        queue = q
        sourceTitle = s.source
        duration = current?.durationSeconds ?? 0
        timeAnchor = (s.time, .now)
        nowPlaying.update(self, onlyTime: false)
        nowPlaying.claimMediaKeys(self)
    }

    // MARK: - Development aids

    #if LEOTUBE_TOOLS
    /// Set by a test: called by resume(), which does nothing if it says true.
    @ObservationIgnored var debugOnResume: (() -> Bool)?

    /// For screenshots: moves the queue position without starting playback.
    func debugSetIndex(_ i: Int) { queue.select(i) }

    /// For screenshots: fills the queue without playing it.
    func debugShowQueue(_ items: [MediaItem], source: String) {
        queue = PlayQueue(items)
        sourceTitle = source
        duration = items.first?.durationSeconds ?? 0
    }
    #endif
}

private extension MediaItem {
    /// Takes what this item doesn't know from the same song in another response.
    mutating func fillIn(from other: MediaItem) {
        if duration == nil { duration = other.duration }
        if artists.isEmpty { artists = other.artists }
        if album == nil { album = other.album }
        if artwork.isEmpty { artwork = other.artwork }
    }
}
