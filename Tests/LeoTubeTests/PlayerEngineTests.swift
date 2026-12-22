import Foundation
import Testing
import WebKit
@testable import LeoTube

/// The real engine and its bridge, with a page that behaves like YouTube
/// Music's player but plays nothing and needs no network.
@MainActor
struct PlayerEngineTests {
    private static let page = """
    <html><body><ytmusic-app></ytmusic-app><div id="movie_player"></div><video></video><script>
      const app = document.querySelector('ytmusic-app'), p = document.getElementById('movie_player'), v = document.querySelector('video');
      const LENGTH = 100;
      let vid = null, base = 0, since = 0, playing = false, ready = false, error = null;
      window.log = { navigations: [], seeks: [] };
      // By the clock: timers run slowly in a page nobody sees.
      const now = () => playing ? Math.min(base + (performance.now() - since) / 1000, LENGTH) : base;
      const go = (x) => { base = x; since = performance.now(); };
      const fire = (n) => v.dispatchEvent(new Event(n));
      Object.defineProperty(v, 'currentTime', { get: now, set: go });
      Object.defineProperty(v, 'duration', { get: () => ready ? LENGTH : NaN });
      Object.defineProperty(v, 'paused', { get: () => !playing });
      Object.defineProperty(v, 'readyState', { get: () => ready ? 4 : 0 });
      v.play = () => { go(now()); playing = true; fire('play'); fire('playing'); return Promise.resolve(); };
      v.pause = () => { if (playing) { base = now(); playing = false; fire('pause'); } };
      p.loadVideoById = () => {}; p.setVolume = () => {};
      p.getVideoData = () => ({ video_id: vid });
      p.seekTo = (x) => { log.seeks.push(x); if (ready) go(x); };
      p.getPlayerResponse = () => ({ playabilityStatus: error || { status: 'OK' } });
      window.show = (id) => {
        ready = false; playing = false; base = 0; vid = id;
        error = id === 'PRIVATE' ? { status: 'LOGIN_REQUIRED', reason: '请登录' } : null;
        if (error) return;
        setTimeout(() => { if (vid !== id) return; ready = true; fire('loadeddata'); v.play(); }, 150);
      };
      app.addEventListener('yt-navigate', (e) => {
        const id = e.detail.endpoint.watchEndpoint.videoId;
        log.navigations.push(id);
        if (id !== vid) show(id); // as the web app does
      });
      setInterval(() => { if (playing) { fire('timeupdate'); if (now() >= LENGTH) v.pause(); } }, 50);
      const q = new URLSearchParams(location.search).get('v');
      if (q) show(q);
    </script></body></html>
    """

    @MainActor
    private final class Rig {
        var state = EngineState()
        var ends = 0
        var opened: [URL] = []
        /// Where pages come from instead, when they can't be loaded.
        var failingURL: URL?
        var onEnd: (() -> Void)?
        private(set) var engine: PlayerEngine!

        init() {
            engine = PlayerEngine(dataStore: .nonPersistent()) { [weak self] web, url in
                guard let self else { return }
                opened.append(url)
                if let failingURL { web.load(URLRequest(url: failingURL)) }
                else { web.loadHTMLString(PlayerEngineTests.page, baseURL: url) }
            }
            engine.onState = { [weak self] in self?.state = $0 }
            engine.onEvent = { [weak self] e in
                if case .ended = e { self?.ends += 1; self?.onEnd?() }
            }
        }

        func js(_ code: String) async -> Any? { try? await engine.webView.evaluateJavaScript(code) }

        func start(_ id: String, at time: Double = 0) async {
            engine.warmUp()
            for _ in 0..<200 {
                if await js("!!window.show && !!window.__lt") as? Bool == true { break }
                try? await Task.sleep(for: .milliseconds(20))
            }
            engine.load(videoId: id, at: time, reload: false)
            await until("\(id) plays", timeout: 15) { state.videoId == id && !state.paused && state.duration > 0 && !state.isResuming }
        }
    }

    @Test func aSongStartsWhereItShould() async {
        let r = Rig()
        await r.start("A", at: 60)
        #expect(r.state.time >= 59 && r.state.time < 65)
    }

    @Test func theStartingPlaceIsForgottenWithItsSong() async {
        let r = Rig()
        await r.start("A")
        r.engine.load(videoId: "B", at: 70, reload: false)
        r.engine.load(videoId: "C", at: 0, reload: false)
        await until("C plays", timeout: 15) { r.state.videoId == "C" && r.state.duration > 0 && !r.state.paused }
        try? await Task.sleep(for: .seconds(1))
        #expect(r.state.time < 10)
        #expect((await r.js("log.seeks.length") as? Int) == 0)
    }

    @Test func aSongCanEndAgainAndAgain() async {
        let r = Rig()
        r.onEnd = { r.engine.seek(to: 0); r.engine.play() } // Repeat One
        await r.start("A")
        for n in 1...3 {
            await until("it's playing", timeout: 10) { r.state.time < 50 && !r.state.paused && r.state.duration > 0 }
            r.engine.seek(to: 98.5)
            await until("end \(n)", timeout: 10) { r.ends == n }
        }
        try? await Task.sleep(for: .seconds(1))
        #expect(r.ends == 3 && !r.state.paused && r.state.time < 5)
    }

    @Test func loadingTheSameSongAgainStartsItOver() async {
        let r = Rig()
        r.onEnd = { r.engine.load(videoId: "A", at: 0, reload: false) } // Repeat All, one song
        await r.start("A")
        r.engine.seek(to: 98.5)
        await until("it ends", timeout: 10) { r.ends == 1 }
        await until("it starts over", timeout: 10) { r.state.time < 5 && !r.state.paused }
    }

    @Test func aPausedSongStaysPausedAndPollingStarts() async {
        let r = Rig()
        await r.start("A")
        r.engine.pause()
        await until("it pauses", timeout: 10) { r.state.paused }
        // Long enough for the polling to have stopped.
        try? await Task.sleep(for: .seconds(6))
        _ = await r.js("document.querySelector('video').play(); 1")
        try? await Task.sleep(for: .seconds(1))
        #expect(await r.js("document.querySelector('video').paused") as? Bool == true)
        #expect(r.state.paused && !r.engine.wantsPlayback)
        r.engine.play()
        await until("it plays again", timeout: 10) { !r.state.paused }
    }

    @Test func theWebAppsOwnChoiceIsPutRight() async {
        let r = Rig()
        await r.start("A")
        try? await Task.sleep(for: .seconds(2)) // past the time a load may take
        _ = await r.js("show('OTHER'); 1")
        await until("our song is back", timeout: 15) { r.state.videoId == "A" && r.state.time > 0 && !r.state.paused }
        #expect(r.ends == 0)
    }

    @Test func aSongThatNeedsSigningInSaysSo() async {
        let r = Rig()
        r.engine.warmUp()
        r.engine.load(videoId: "PRIVATE", at: 0, reload: false)
        await until("it's reported", timeout: 20) { r.state.problem?.kind == .signIn }
        #expect(r.state.problem?.message == "请登录")
        // After trying once with a full page load.
        #expect(r.opened.contains { $0.absoluteString.contains("watch?v=PRIVATE") })
    }

    enum Failure: CaseIterable { case refused, blocked }

    @Test(arguments: Failure.allCases)
    func aPageThatCantLoadIsReportedAndPlayTriesAgain(_ failure: Failure) async throws {
        let r = Rig()
        switch failure {
        case .refused: r.failingURL = URL(string: "https://127.0.0.1:\(try unusedPort())/")
        case .blocked: r.failingURL = URL(string: "http://127.0.0.1:9/") // a port WebKit never opens
        }
        r.engine.load(videoId: "A", at: 40, reload: false)
        switch failure {
        case .refused: await until("it's reported", timeout: 15) { r.state.problem?.kind == .network }
        // macOS 26 doesn't say that it blocked the page (27 does), so this is
        // also a page that never answers: tried again after 8 seconds, and
        // reported 15 seconds after that.
        case .blocked: await until("it's reported", timeout: 40) { r.state.problem != nil }
        }
        r.failingURL = nil
        r.engine.load(videoId: "A", at: 40, reload: true)
        await until("it plays", timeout: 15) { r.state.problem == nil && r.state.time > 39 && !r.state.paused && !r.state.isResuming }
    }

    @Test func aCrashedPageComesBackWhereItWas() async {
        let r = Rig()
        await r.start("A", at: 60)
        kill(r)
        await until("it plays on", timeout: 20) {
            r.opened.last?.absoluteString.contains("watch?v=A") == true && r.state.time > 59 && !r.state.paused && !r.state.isResuming
        }
    }

    @Test func aPageThatCrashedWhilePausedComesBackOnPlay() async {
        let r = Rig()
        await r.start("A", at: 60)
        r.engine.pause()
        await until("it pauses", timeout: 10) { r.state.paused }
        kill(r)
        try? await Task.sleep(for: .seconds(1))
        #expect(r.state.paused)
        r.engine.play()
        await until("it plays on", timeout: 20) { r.state.time > 59 && !r.state.paused && !r.state.isResuming }
    }

    /// A port nothing listens on: the system picks a free one, and it's closed again.
    private func unusedPort() throws -> UInt16 {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(s) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, size) == 0 && getsockname(s, $0, &size) == 0 }
        }
        try #require(ok)
        return UInt16(bigEndian: address.sin_port)
    }

    private func kill(_ r: Rig) {
        r.engine.webView.perform(NSSelectorFromString("_killWebContentProcessAndResetState"))
    }
}
