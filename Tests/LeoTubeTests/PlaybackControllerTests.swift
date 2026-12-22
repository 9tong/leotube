import AppKit
import Testing
import YTMusicKit
@testable import LeoTube

@MainActor
struct PlaybackControllerTests {
    let engine = FakeEngine()
    let service = StubService()
    let defaults = freshDefaults()

    private func makePlayer() -> PlaybackController {
        PlaybackController(engine: engine, service: service, nowPlaying: FakeNowPlaying(),
                           wake: WakeGuard(center: NotificationCenter(), kernelWake: { nil }), defaults: defaults)
    }

    private func ids(_ p: PlaybackController) -> [String] { p.queue.entries.map(\.item.id) }

    // MARK: Repeat

    @Test func repeatOneRestartsEveryTime() {
        let p = makePlayer()
        p.repeatMode = .one
        p.play(items: songs("A", "B"))
        for n in 1...3 {
            engine.report(time: 199)
            engine.end()
            #expect(engine.seeks == Array(repeating: 0, count: n))
        }
        #expect(p.current?.id == "A" && engine.wantsPlayback)
    }

    @Test func repeatAllGoesAroundWithOneSong() {
        let p = makePlayer()
        p.repeatMode = .all
        p.play(items: songs("A"))
        engine.end(); engine.end()
        #expect(engine.loads.map(\.id) == ["A", "A", "A"])
    }

    // MARK: Late answers

    @Test func aRadioThatLoadsLateDoesntTouchTheNextQueue() async {
        let p = makePlayer(), gate = Gate()
        service.onNext = { t in
            guard t.playlistId != nil else { throw Failure() }
            await gate.wait()
            return WatchQueue(items: songs("R1", "R2"), continuation: "more")
        }
        p.playRadio(from: song("S"))
        await settle()
        p.play(items: songs("B1", "B2"), source: "Album")
        gate.open()
        await settle()
        #expect(ids(p) == ["B1", "B2"])
        #expect(p.sourceTitle == "Album")
    }

    @Test func theLatestClickWins() async {
        let p = makePlayer(), gate = Gate()
        service.onNext = { t in
            if t.playlistId == "SLOW" { await gate.wait() }
            guard let list = t.playlistId else { throw Failure() }
            return WatchQueue(items: [song(list)])
        }
        p.play(target: WatchTarget(playlistId: "SLOW"))
        await settle()
        p.play(target: WatchTarget(playlistId: "FAST"))
        await until("the second queue plays") { p.current?.id == "FAST" }
        gate.open()
        await settle()
        #expect(ids(p) == ["FAST"])
        #expect(!p.isLoadingQueue)
    }

    @Test func pickingASongWhileAutoplayLoadsPlaysThatSong() async {
        let p = makePlayer(), gate = Gate()
        service.onNext = { t in
            guard t.playlistId != nil else { throw Failure() }
            await gate.wait()
            return WatchQueue(items: songs("X", "Y"))
        }
        p.play(items: songs("A"))
        p.next()
        await settle()
        p.play(items: songs("B1", "B2"))
        gate.open()
        await settle()
        #expect(p.current?.id == "B1" && ids(p) == ["B1", "B2"])
    }

    @Test func songsQueuedWhileARadioLoadsStay() async {
        let p = makePlayer(), gate = Gate()
        service.onNext = { t in
            guard t.playlistId != nil else { throw Failure() }
            await gate.wait()
            return WatchQueue(items: songs("S", "R1"))
        }
        p.playRadio(from: song("S"))
        p.playNext(songs("mine"))
        gate.open()
        await until("the radio is added") { p.queue.entries.count == 3 }
        #expect(ids(p) == ["S", "mine", "R1"])
    }

    // MARK: Next

    @Test func nextWaitsForARadioThatIsLoading() async {
        let p = makePlayer(), gate = Gate()
        service.onNext = { t in
            guard t.playlistId != nil else { throw Failure() }
            await gate.wait()
            return WatchQueue(items: songs("S", "R1", "R2"))
        }
        p.playRadio(from: song("S"))
        await settle()
        p.next()
        #expect(p.isLoadingQueue)
        gate.open()
        await until("the radio's first song plays") { p.current?.id == "R1" }
        #expect(!p.isLoadingQueue)
    }

    @Test func pausingWhileNextWaitsStaysPaused() async {
        let p = makePlayer(), gate = Gate()
        service.onNext = { t in
            guard t.playlistId != nil else { throw Failure() }
            await gate.wait()
            return WatchQueue(items: songs("R1"))
        }
        p.playRadio(from: song("S"))
        p.next()
        p.pause()
        gate.open()
        await until("the radio is added") { p.queue.entries.count == 2 }
        #expect(p.current?.id == "S" && !p.isPlaying && !engine.wantsPlayback)
    }

    @Test func theEndWithoutAutoplayStops() {
        let p = makePlayer()
        p.autoplay = false
        p.play(items: songs("A"))
        engine.report(time: 199)
        engine.end()
        #expect(!p.isPlaying && !p.isLoadingQueue && !engine.wantsPlayback)
        // Play plays the last song again.
        p.resume()
        #expect(engine.seeks.last == 0 && engine.wantsPlayback)
    }

    @Test func autoplayFailingStopsInsteadOfSpinning() async {
        let p = makePlayer()
        p.play(items: songs("A"))
        engine.end()
        await until("it gives up") { !p.isLoadingQueue }
        #expect(!p.isPlaying)
    }

    // MARK: Whole lists

    @Test func theRestOfAPlaylistIsQueued() async {
        let p = makePlayer()
        service.onContinuation = { ContinuationResult(items: [song($0 + "-1"), song($0 + "-2")], continuation: $0 == "p2" ? "p3" : nil) }
        p.play(items: songs("A", "B"), continuation: "p2")
        await until("both pages are added") { p.queue.entries.count == 6 }
        #expect(ids(p) == ["A", "B", "p2-1", "p2-2", "p3-1", "p3-2"])
    }

    @Test func nextAtTheEndOfTheLoadedPartWaitsForTheRest() async {
        let p = makePlayer(), gate = Gate()
        p.repeatMode = .all
        service.onContinuation = { _ in await gate.wait(); return ContinuationResult(items: songs("B")) }
        p.play(items: songs("A"), continuation: "p2")
        p.next()
        #expect(p.current?.id == "A")
        gate.open()
        await until("the next page's song plays") { p.current?.id == "B" }
    }

    @Test func clearingUpNextStopsTheRestFromComing() async {
        let p = makePlayer(), gate = Gate()
        service.onContinuation = { _ in await gate.wait(); return ContinuationResult(items: songs("C")) }
        p.play(items: songs("A", "B"), continuation: "p2")
        await settle()
        p.clearUpNext()
        gate.open()
        await settle()
        #expect(ids(p) == ["A"])
    }

    // MARK: Restoring

    private func restored() -> PlaybackController {
        let old = makePlayer()
        old.play(items: songs("A", "B"))
        engine.report(time: 100)
        old.saveSession()
        return makePlayer()
    }

    @Test func aRestoredSongStartsWhereItWas() {
        let p = restored(), before = engine.loads.count
        #expect(p.current?.id == "A" && !p.isPlaying && engine.loads.count == before)
        p.resume()
        let load = engine.loads.last
        #expect(load?.id == "A" && load.map { abs($0.time - 100) < 2 } == true)
    }

    @Test func theRestoredPlaceIsNotForTheNextSong() {
        let p = restored()
        p.resume()
        p.next()
        #expect(engine.loads.last?.id == "B" && engine.loads.last?.time == 0)
        #expect(engine.seeks.isEmpty)
    }

    @Test func seekingBeforePlayingStartsThere() {
        let p = restored()
        p.seek(to: 30)
        p.resume()
        #expect(engine.loads.last?.time == 30)
    }

    @Test func sessionsFromEarlierVersionsStillLoad() throws {
        struct Old: Codable { var queue: [MediaItem]; var index: Int; var time: Double; var source: String? }
        defaults.set(try JSONEncoder().encode(Old(queue: songs("A", "B"), index: 1, time: 42, source: "Album")), forKey: "session")
        let p = makePlayer()
        #expect(p.current?.id == "B" && p.sourceTitle == "Album" && p.timeAnchor.time == 42)
    }

    // MARK: Problems

    @Test func signInIsRecognisedByItsCodeInAnyLanguage() {
        let p = makePlayer()
        var asked = 0
        p.onSignInRequired = { _ in asked += 1 }
        p.play(items: songs("A", "B"))
        engine.fail("LOGIN_REQUIRED")
        #expect(asked == 1 && p.current?.id == "A" && !p.isPlaying)
    }

    @Test func playAfterAProblemLoadsTheSongAgain() {
        let p = makePlayer()
        p.play(items: songs("A"))
        engine.onState?(EngineState(videoId: "A", problem: PlaybackProblem(.network, "offline")))
        #expect(!p.isPlaying)
        p.resume()
        #expect(engine.loads.last?.reload == true && p.problem == nil)
    }

    @Test func aBlockedSongIsSkipped() async {
        let p = makePlayer()
        p.play(items: songs("A", "B"))
        engine.fail("UNPLAYABLE")
        await until("the next song plays") { p.current?.id == "B" }
    }

    @Test func pausingCancelsTheSkip() async {
        let p = makePlayer()
        p.play(items: songs("A", "B"))
        engine.fail("UNPLAYABLE")
        p.pause()
        try? await Task.sleep(for: .seconds(2.3))
        #expect(p.current?.id == "A" && !p.isPlaying)
    }

    // MARK: Likes

    @Test func aFailedLikeIsTakenBack() async {
        let p = makePlayer()
        service.onRate = { _, _ in throw Failure() }
        p.toggleLike(song("A"))
        #expect(p.likeStatus(for: song("A")) == .like)
        await until("it's taken back") { p.likeStatus(for: song("A")) == .indifferent }
    }

    @Test func quickLikeClicksArriveInOrder() async {
        let p = makePlayer()
        var sent: [LikeStatus] = []
        service.onRate = { _, s in
            if s == .like { try? await Task.sleep(for: .milliseconds(50)) }
            sent.append(s)
        }
        p.toggleLike(song("A"))
        p.toggleLike(song("A"))
        await until("both arrive") { sent.count == 2 }
        #expect(sent == [.like, .indifferent])
    }

    @Test func anotherAccountHasItsOwnLikes() {
        let p = makePlayer()
        p.toggleLike(song("A"))
        p.accountChanged()
        #expect(p.likeStatus(for: song("A")) == .indifferent)
    }

    // MARK: Lyrics

    @Test func lyricsLoadOnlyWhileShownAndCanBeRetried() async {
        let p = makePlayer()
        service.onNext = { _ in WatchQueue(lyricsBrowseId: "L") }
        service.onLyrics = { _ in throw Failure() }
        p.play(items: songs("A"))
        await until("the song's details load") { p.trackInfo == .loaded }
        #expect(p.lyrics == .idle)
        p.lyricsAppeared()
        await until("they fail") { p.lyrics == .failed }
        service.onLyrics = { _ in Lyrics(text: "la") }
        p.retryLyrics()
        await until("they load") { p.lyrics == .loaded(Lyrics(text: "la")) }
    }
}

@MainActor
struct WakeGuardTests {
    @Test func playsAreHeldRightAfterWaking() {
        let center = NotificationCenter()
        var woke = Date().addingTimeInterval(-0.4)
        let g = WakeGuard(center: center, kernelWake: { woke })
        #expect(g.hold() != nil)
        woke = Date().addingTimeInterval(-60)
        #expect(g.hold() == nil)
        // A dark wake turning into a full one doesn't move the kernel's time.
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        #expect(g.hold() == .asleep)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        #expect(g.hold() != nil && !g.asleep)
        #expect(g.hold(at: Date().addingTimeInterval(WakeGuard.holdTime + 1)) == nil)
    }
}
