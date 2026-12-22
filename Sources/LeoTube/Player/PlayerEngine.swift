import AppKit
import WebKit
import YTMusicKit

/// Audio engine backed by an invisible YouTube Music web player.
///
/// Streams from YouTube are signed, throttled and protected in ways that change
/// often; letting the official web player handle them is the only robust way
/// to get full-quality, Premium-aware playback. The UI never shows this view –
/// it is driven entirely through a small JavaScript bridge.
@MainActor
final class PlayerEngine: NSObject, PlaybackEngine, WKScriptMessageHandler, WKNavigationDelegate {
    let webView: WKWebView
    /// Holds the web view; never shown (see init).
    private let hostWindow: NSWindow
    var onState: ((EngineState) -> Void)?
    var onEvent: ((EngineEvent) -> Void)?

    /// Whether LeoTube wants music playing. Only our own play, load and pause
    /// commands change it. While it's false the web page may not start
    /// playback by itself: after the Mac woke from sleep, the web app restarted
    /// a song that had been paused for 45 minutes.
    private(set) var wantsPlayback = false
    private var volume: Double = 0.8
    private var volumeTask: Task<Void, Never>?
    private var lastState = EngineState()

    /// The song that should be on, and how putting it there is going.
    private var expectedVideoId: String?
    private var loadIssuedAt = Date.distantPast
    /// The song has shown up in the page, with a length.
    private var isInPlace = false
    private var reasserts = 0
    /// The song was retried with a full page load after an in-app load failed.
    private var pageLoadRetried = false
    /// Where the song has to go once it's in place, and how often that was tried.
    private var pendingSeek: (time: Double, tries: Int)?
    /// A page is on its way; what the old one says no longer counts.
    private var isNavigating = false
    /// Why the page couldn't be loaded.
    private var pageProblem: PlaybackProblem?
    /// The page went away while paused; it's loaded again on Play.
    private var isPageLost = false
    private var crashes: [Date] = []

    /// "Ended" was reported, so the song can only finish once however many
    /// signals (JS, polling, guard) notice it.
    private var endedReported = false
    /// The song was just sent back from its end; until the page gets there, a
    /// position near the end is old news.
    private var leavingEndUntil: Date?

    private var pollTask: Task<Void, Never>?
    /// Goes up with every command, so a poll that was under way meanwhile is
    /// known to be out of date.
    private var commands = 0

    static let debug = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG"] != nil
    /// For test runs that must not make a sound.
    private static let isMuted = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_MUTE"] != nil
    /// Test hook: disables both early-end mechanisms, so a track plays to its
    /// real end and the web app's autoplay (and the guard) can be exercised.
    #if LEOTUBE_TOOLS
    private static let debugNoEarlyEnd = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_NO_EARLY_END"] != nil
    #else
    private static let debugNoEarlyEnd = false
    #endif
    private static let home = URL(string: "https://music.youtube.com/")!

    /// Opens a page of YouTube Music; tests open one of their own instead.
    private let open: @MainActor (WKWebView, URL) -> Void

    init(dataStore: WKWebsiteDataStore, open: @escaping @MainActor (WKWebView, URL) -> Void = { $0.load(URLRequest(url: $1)) }) {
        self.open = open
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsAirPlayForMediaPlayback = true
        config.preferences.isElementFullscreenEnabled = false
        let ucc = WKUserContentController()
        ucc.addUserScript(WKUserScript(source: Self.bridgeScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        ucc.addUserScript(WKUserScript(source: Self.quietPageScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        if Self.debugNoEarlyEnd {
            ucc.addUserScript(WKUserScript(source: "window.__ltNoEarlyEnd = true;", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        config.userContentController = ucc

        webView = WKWebView(frame: NSRect(origin: .zero, size: Self.hostSize), configuration: config)
        webView.customUserAgent = YTMusicClient.userAgent

        // WebKit only plays media for a web view that belongs to a window, but
        // the window never has to be on screen; playback and the system Now
        // Playing controls (media keys, Control Center) both work without it.
        // Earlier versions ordered an invisible window in, which made the
        // window server composite the music video every frame and caused
        // scrolling to stutter while music played.
        hostWindow = NSWindow(contentRect: NSRect(origin: .zero, size: Self.hostSize),
                              styleMask: [.borderless], backing: .buffered, defer: true)
        hostWindow.isReleasedWhenClosed = false
        hostWindow.isExcludedFromWindowsMenu = true
        hostWindow.contentView = webView

        super.init()
        ucc.add(WeakMessageHandler(self), name: "lt")
        webView.navigationDelegate = self
    }

    // MARK: - Commands

    func warmUp() {
        guard webView.url == nil else { return }
        open(webView, Self.home)
    }

    /// Starts the page over (another account, or a fresh visitor). The song
    /// that was on carries on, or waits for Play if it was paused.
    func reloadPage() {
        commands += 1
        recover()
    }

    func load(videoId: String, at time: Double, reload: Bool) {
        commands += 1
        let isSame = videoId == expectedVideoId && isInPlace && lastState.problem == nil
        wantsPlayback = true
        endedReported = false
        guard reload || !isSame || isPageLost else {
            // The song is there already (it repeats): the web app would ignore
            // a request for the video it's showing.
            seek(to: time)
            play()
            return
        }
        expectedVideoId = videoId
        isInPlace = false
        reasserts = 0
        pageLoadRetried = false
        pageProblem = nil
        isPageLost = false
        leavingEndUntil = nil
        pendingSeek = time > 0 ? (time, 0) : nil
        lastState = EngineState()
        if reload { loadPage(videoId) } else { issueLoad(videoId) }
        startPolling()
    }

    func play() {
        commands += 1
        wantsPlayback = true
        if isPageLost, let expected = expectedVideoId {
            isPageLost = false
            loadPage(expected)
        } else {
            run("window.__lt && window.__lt.play()")
        }
        startPolling()
    }

    func pause() {
        commands += 1
        wantsPlayback = false
        run("window.__lt && window.__lt.pause()")
    }

    func stop() {
        expectedVideoId = nil
        isInPlace = false
        pendingSeek = nil
        isPageLost = false
        pause()
    }

    func seek(to seconds: Double) {
        commands += 1
        let duration = lastState.duration
        if duration <= 0 || seconds < duration - 1 {
            endedReported = false
            leavingEndUntil = Date().addingTimeInterval(3)
        }
        lastState.time = seconds
        // Until the song is there, this would move the previous one.
        guard isInPlace, !isPageLost else { pendingSeek = (seconds, 0); return }
        pendingSeek = nil
        sendSeek(seconds)
        startPolling()
    }

    private func sendSeek(_ seconds: Double) {
        run("window.__lt && window.__lt.seek(t)", ["t": seconds])
    }

    /// A drag sends dozens of these a second; the page gets the latest one now
    /// and then.
    func setVolume(_ v: Double) {
        volume = Self.isMuted ? 0 : v
        guard volumeTask == nil else { return }
        volumeTask = Task {
            try? await Task.sleep(for: .milliseconds(50))
            volumeTask = nil
            run("window.__lt && window.__lt.volume(v)", ["v": volume])
        }
    }

    private func run(_ js: String, _ arguments: [String: Any] = [:]) {
        Task { _ = try? await webView.callAsyncJavaScript(js, arguments: arguments, in: nil, contentWorld: .page) }
    }

    // MARK: - Loading songs

    /// Puts our song on inside the web app, without starting it if it's paused.
    private func issueLoad(_ videoId: String) {
        loadIssuedAt = Date()
        let hold = !wantsPlayback
        Task {
            let ok = (try? await webView.callAsyncJavaScript(
                "return window.__lt ? window.__lt.load(id, vol, hold) : false",
                arguments: ["id": videoId, "vol": volume, "hold": hold], in: nil, contentWorld: .page)) as? Bool ?? false
            if !ok, expectedVideoId == videoId, !isInPlace { loadPage(videoId) }
        }
    }

    private func loadPage(_ videoId: String) {
        loadIssuedAt = Date()
        isInPlace = false
        isNavigating = true
        pageProblem = nil
        var c = URLComponents(string: "https://music.youtube.com/watch")!
        c.queryItems = [URLQueryItem(name: "v", value: videoId)]
        open(webView, c.url!)
    }

    /// Brings the page back, with our song where it was.
    private func recover() {
        guard let expected = expectedVideoId else {
            open(webView, Self.home)
            return
        }
        if pendingSeek == nil, lastState.time > 1 { pendingSeek = (lastState.time, 0) }
        isInPlace = false
        pageLoadRetried = false
        reasserts = 0
        if wantsPlayback {
            loadPage(expected)
            startPolling()
        } else {
            isPageLost = true
            stopPolling()
            open(webView, Self.home)
        }
    }

    // MARK: - Now Playing

    /// Metadata shown by the system Now Playing UI when WebKit owns it.
    private var nowPlayingMetadata: [String: Any]?

    func setNowPlaying(title: String, artist: String, album: String?, artworkURL: URL?) {
        var m: [String: Any] = ["title": title, "artist": artist, "album": album ?? ""]
        if let url = artworkURL { m["artwork"] = [["src": url.absoluteString, "sizes": "544x544"]] }
        nowPlayingMetadata = m
        applyNowPlayingMetadata()
    }

    private func applyNowPlayingMetadata() {
        guard let m = nowPlayingMetadata else { return }
        run("window.__lt && window.__lt.setMetadata && window.__lt.setMetadata(m)", ["m": m])
    }

    // MARK: - State polling

    /// Asks the page how it's doing twice a second while something should be
    /// playing, one question at a time. Once a pause has settled it stops, so
    /// a paused LeoTube uses no energy; commands, and the page trying to play
    /// by itself, start it again.
    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            var quiet = 0
            while !Task.isCancelled, quiet < 10 {
                await self?.poll()
                try? await Task.sleep(for: .milliseconds(500))
                guard let self else { return }
                let settled = !self.wantsPlayback && self.lastState.paused
                quiet = settled ? quiet + 1 : 0
            }
            if !Task.isCancelled { self?.pollTask = nil }
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    private func poll() async {
        let command = commands
        let dict = (try? await webView.callAsyncJavaScript(
            "return window.__lt ? window.__lt.state() : null", arguments: [:], in: nil, contentWorld: .page)) as? [String: Any]
        guard !Task.isCancelled, command == commands else { return }
        var s = EngineState()
        if let dict, !isNavigating {
            s.ready = dict["ready"] as? Bool ?? false
            s.time = (dict["t"] as? NSNumber)?.doubleValue ?? 0
            s.duration = (dict["d"] as? NSNumber)?.doubleValue ?? 0
            s.paused = dict["paused"] as? Bool ?? true
            s.buffering = dict["buffering"] as? Bool ?? false
            s.videoId = dict["vid"] as? String
            s.isAd = dict["ad"] as? Bool ?? false
            if let status = dict["status"] as? String { s.problem = PlaybackProblem(status: status, reason: dict["reason"] as? String) }
        }
        s.problem = pageProblem ?? s.problem

        // Music the user paused stays paused, whatever started it (the web app
        // recovering after sleep, a page reload). The page's own guard
        // normally stops it first; this catches anything that slips past.
        if !wantsPlayback, !s.paused {
            if Self.debug { NSLog("[engine] page started playback by itself; pausing") }
            pause()
            s.paused = true
            s.buffering = false
        }
        if let expected = expectedVideoId {
            guard follow(expected, &s) else { return }
        }
        if Self.debug { NSLog("[engine] ready=%d t=%.1f d=%.1f paused=%d buf=%d vid=%@ expected=%@ ad=%d problem=%@ url=%@", s.ready ? 1 : 0, s.time, s.duration, s.paused ? 1 : 0, s.buffering ? 1 : 0, s.videoId ?? "-", expectedVideoId ?? "-", s.isAd ? 1 : 0, s.problem?.message ?? "-", webView.url?.absoluteString ?? "-") }
        if s != lastState {
            lastState = s
            onState?(s)
        }
    }

    /// Our queue is the source of truth: makes sure the page plays the song it
    /// should, from where it should. False if the state isn't worth reporting.
    private func follow(_ expected: String, _ s: inout EngineState) -> Bool {
        // The song gets its full time to load after an ad.
        if s.isAd { loadIssuedAt = Date() }
        let waited = Date().timeIntervalSince(loadIssuedAt)
        let isOurs = s.videoId == expected
        if isOurs, !s.isAd, s.duration > 0, s.problem == nil {
            isInPlace = true
            reasserts = 0
        }

        if pageProblem == nil, !s.isAd {
            // The web app is still (or again) showing something else.
            if s.videoId != nil, !isOurs, waited > 4, reasserts == 0 {
                reasserts += 1
                issueLoad(expected)
                return false
            }
            // In-app loads can be rejected (e.g. bot checks for signed-out
            // sessions) or stall where a full page load succeeds: retry once
            // that way, and report it if that doesn't help either.
            let stalled = !isOurs || (s.time < 0.5 && (s.buffering || s.duration == 0))
            if wantsPlayback, (isOurs && s.problem != nil) || (stalled && waited > 8) {
                if !pageLoadRetried {
                    if Self.debug { NSLog("[engine] retrying %@ with a page load (%@)", expected, s.problem?.message ?? "stalled") }
                    pageLoadRetried = true
                    loadPage(expected)
                    return false
                }
                if s.problem == nil, waited > 15 {
                    s.problem = PlaybackProblem(.unplayable, String(localized: "The song didn’t start"))
                }
            }
        }
        if s.problem != nil {
            s.videoId = expected
            return true
        }

        if isOurs, !s.isAd {
            // Go to where the song should start, checking that it got there:
            // the player ignores a seek that comes too early.
            if let p = pendingSeek {
                if !isInPlace || abs(s.time - p.time) > 3 {
                    if p.tries >= 8 {
                        pendingSeek = nil
                    } else {
                        if isInPlace { sendSeek(p.time); pendingSeek?.tries += 1 }
                        s.time = p.time
                        s.isResuming = true
                    }
                } else {
                    pendingSeek = nil
                }
            }
            // Backup for the bridge's early pause (its timeupdate events can be
            // throttled in the background): finish the track ourselves in its
            // last second, before the web app's own autoplay can start
            // something else.
            let atEnd = s.duration > 2 && s.duration - s.time < 0.9
            if !atEnd { leavingEndUntil = nil }
            if !Self.debugNoEarlyEnd, atEnd, !s.isResuming, reportEnded(pausing: true) { return false }
        } else if !isOurs, !s.isAd {
            // Never report a foreign video's progress.
            s.time = pendingSeek?.time ?? 0
            s.duration = 0
            s.isResuming = pendingSeek != nil
        }
        return true
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        if Self.debug { NSLog("[engine-msg] %@", String(describing: body)) }
        switch type {
        case "ended":
            if let vid = body["vid"] as? String, let expected = expectedVideoId, vid != expected { return }
            reportEnded(pausing: false)
        case "foreign":
            // The web app started a video we didn't ask for (its autoplay); the
            // bridge has already paused and muted it. If our track was at its
            // end, that's a missed "ended"; otherwise put our track back.
            guard let expected = expectedVideoId else { return }
            let nearEnd = isInPlace && lastState.duration > 0 && lastState.duration - lastState.time < 6
            if nearEnd {
                reportEnded(pausing: false)
            } else if Date().timeIntervalSince(loadIssuedAt) > 1.5 {
                issueLoad(expected)
            }
            if pollTask == nil { startPolling() }
        case "remote":
            guard let action = body["action"] as? String else { return }
            onEvent?(.remote(action, (body["t"] as? NSNumber)?.doubleValue))
        case "play":
            onEvent?(.play)
            if pollTask == nil { startPolling() }
        default: break
        }
    }

    @discardableResult
    private func reportEnded(pausing: Bool) -> Bool {
        // A paused song can't finish; a stray signal mustn't start the next one.
        guard wantsPlayback, let expected = expectedVideoId, !endedReported else { return false }
        if let until = leavingEndUntil, Date() < until { return false }
        endedReported = true
        if pausing { pause() }
        if Self.debug { NSLog("[engine] ended %@ (native=%d)", expected, pausing ? 1 : 0) }
        onEvent?(.ended)
        return true
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { isNavigating = false }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let expected = expectedVideoId, !isPageLost {
            // A full page load starts a fresh bridge: tell it which video is ours.
            // If we're paused, keep the reloaded page from playing.
            run("if (window.__lt) { window.__lt.expected = id; window.__lt.volume(vol); if (hold) window.__lt.pause(); }",
                ["id": expected, "vol": volume, "hold": !wantsPlayback])
            applyNowPlayingMetadata()
        } else {
            run("if (window.__lt) { window.__lt.volume(vol); window.__lt.pause(); }", ["vol": volume])
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        pageFailed(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        pageFailed(error)
    }

    private func pageFailed(_ error: Error) {
        let e = error as NSError
        // Replaced by a newer load.
        if e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled || e.domain == "WebKitErrorDomain" && e.code == 102 { return }
        isNavigating = false
        if Self.debug { NSLog("[engine] page failed: %@", error.localizedDescription) }
        // Nothing to say if nobody is waiting; the next song loads the page again.
        if expectedVideoId != nil, wantsPlayback { pageProblem = PlaybackProblem(.network, error.localizedDescription) }
    }

    /// The page's process crashed or was ended by the system, taking the song
    /// with it.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        commands += 1
        crashes = crashes.filter { $0.timeIntervalSinceNow > -60 } + [Date()]
        if Self.debug { NSLog("[engine] the web page's process ended (%d)", crashes.count) }
        if crashes.count > 3, wantsPlayback {
            pageProblem = PlaybackProblem(.network, String(localized: "The player keeps stopping. Try again in a moment."))
            startPolling()
        } else {
            recover()
        }
    }

    // MARK: - Bridge

    /// Kept small on purpose: YouTube sizes the *video* stream to the player,
    /// so a small invisible player decodes far fewer pixels. Audio quality is
    /// chosen independently and is unaffected.
    private static let hostSize = NSSize(width: 480, height: 270)

    /// Nobody ever sees the web app, so stop it from drawing: hide its UI and
    /// disable its animations. Otherwise its progress bar, spinners and video
    /// frames keep WebKit and the window server busy while music plays, which
    /// made scrolling elsewhere in LeoTube stutter.
    private static let quietPageScript = #"""
    (function () {
      const style = document.createElement('style');
      style.textContent = `
        *, *::before, *::after { animation: none !important; transition: none !important; }
        html, body, ytmusic-app { visibility: hidden !important; }
      `;
      (document.head || document.documentElement).appendChild(style);
    })();
    """#

    private static let bridgeScript = #"""
    (function () {
      if (window.__lt) return;
      const post = (m) => { try { window.webkit.messageHandlers.lt.postMessage(m); } catch (e) {} };
      const lt = window.__lt = {
        expected: null, endSent: false, vol: 0.8,
        // Set while LeoTube is paused: the page may not start playback by itself.
        hold: false,
        player() { return document.getElementById('movie_player'); },
        video() { return document.querySelector('video'); },
        isAd() { const p = this.player(); return !!(p && p.classList && p.classList.contains('ad-showing')); },
        currentVid() { try { const p = this.player(); return p && p.getVideoData ? p.getVideoData().video_id : null; } catch (e) { return null; } },
        load(id, vol, hold) {
          const p = this.player();
          this.hold = !!hold;
          this.expected = id; this.endSent = false; this.lastForeign = null;
          if (typeof vol === 'number') this.vol = vol;
          const app = document.querySelector('ytmusic-app');
          if (app && p) {
            // Navigate inside the web app so it performs its own (attested) player request.
            app.dispatchEvent(new CustomEvent('yt-navigate', { bubbles: true, composed: true,
              detail: { endpoint: { watchEndpoint: { videoId: id } } } }));
            setTimeout(() => this.volume(this.vol), 600);
            setTimeout(() => this.volume(this.vol), 1800);
            return true;
          }
          if (p && typeof p.loadVideoById === 'function') {
            p.loadVideoById(id);
            setTimeout(() => this.volume(this.vol), 400);
            setTimeout(() => this.volume(this.vol), 1500);
            return true;
          }
          return false;
        },
        play() { this.hold = false; const v = this.video(); if (v) { v.play().catch(() => {}); } else { const p = this.player(); p && p.playVideo && p.playVideo(); } },
        pause() { this.hold = true; const v = this.video(); if (v) v.pause(); },
        seek(t) { const p = this.player(); this.endSent = false; if (p && p.seekTo) p.seekTo(t, true); else { const v = this.video(); if (v) v.currentTime = t; } },
        volume(x) {
          this.vol = x;
          const p = this.player();
          if (p && p.setVolume) { p.setVolume(Math.round(x * 100)); if (p.unMute) p.unMute(); }
          const v = this.video(); if (v) { v.volume = x; v.muted = false; }
        },
        // "Are you still listening?"
        dismissPrompt() {
          const d = document.querySelector('ytmusic-you-there-renderer');
          const b = d && d.querySelector('button, yt-button-renderer, .yt-spec-button-shape-next');
          if (b) b.click();
        },
        state() {
          const v = this.video(), p = this.player();
          let status = null, reason = null;
          try {
            const r = p && p.getPlayerResponse ? p.getPlayerResponse() : null;
            const st = r && r.playabilityStatus;
            if (st && st.status && st.status !== 'OK' && st.status !== 'LIVE_STREAM_OFFLINE') { status = st.status; reason = st.reason || null; }
          } catch (e) {}
          this.dismissPrompt();
          return {
            ready: !!(p && typeof p.loadVideoById === 'function'),
            t: v ? v.currentTime : 0,
            d: v && isFinite(v.duration) ? v.duration : 0,
            paused: v ? v.paused : true,
            buffering: v ? (v.readyState < 3 && !v.paused) : false,
            vid: this.currentVid(),
            ad: this.isAd(),
            status: status, reason: reason
          };
        }
      };

      // Finish a track slightly early and pause, so the web app's own autoplay
      // never kicks in; the native queue decides what plays next.
      // Ads swap media under the same element; ignore end signals around them.
      lt.adSeenAt = 0;
      const noteAd = () => { if (lt.isAd()) { lt.adSeenAt = Date.now(); lt.endSent = false; } };
      ['play', 'playing', 'loadeddata', 'timeupdate'].forEach((t) => document.addEventListener(t, noteAd, true));
      const nearAd = () => lt.isAd() || Date.now() - lt.adSeenAt < 2500;
      document.addEventListener('timeupdate', (e) => {
        const v = e.target;
        if (!(v instanceof HTMLMediaElement) || lt.endSent || nearAd() || !lt.expected || window.__ltNoEarlyEnd) return;
        if (isFinite(v.duration) && v.duration > 2 && v.duration - v.currentTime < 0.6) {
          lt.endSent = true; v.pause();
          post({ type: 'ended', vid: lt.currentVid() });
        }
      }, true);
      document.addEventListener('ended', (e) => {
        if (!(e.target instanceof HTMLMediaElement) || lt.endSent || nearAd() || window.__ltNoEarlyEnd) return;
        lt.endSent = true; post({ type: 'ended', vid: lt.currentVid() });
      }, true);
      // Guard: if the web app starts a video we didn't ask for (its own
      // autoplay / queue), silence it at once and let the native queue decide.
      const guardForeign = (e) => {
        const v = e.target;
        if (!(v instanceof HTMLMediaElement) || !lt.expected || lt.isAd()) return;
        const vid = lt.currentVid();
        if (vid && vid !== lt.expected) {
          v.muted = true; v.pause(); lt.mutedForeign = true;
          if (lt.lastForeign !== vid) { lt.lastForeign = vid; post({ type: 'foreign', vid: vid }); }
        } else if (vid === lt.expected && lt.mutedForeign) {
          lt.mutedForeign = false; lt.lastForeign = null; v.muted = false;
        }
      };
      ['play', 'playing', 'loadeddata', 'timeupdate'].forEach((t) => document.addEventListener(t, guardForeign, true));
      // While held, stop anything that starts playing (the web app resuming on
      // its own, e.g. after the Mac wakes); only our play and load lift it.
      const holdPaused = (e) => {
        if (!(e.target instanceof HTMLMediaElement) || !lt.hold) return false;
        e.target.pause();
        post({ type: 'play' });
        return true;
      };
      document.addEventListener('playing', holdPaused, true);
      document.addEventListener('play', (e) => {
        if (holdPaused(e)) return;
        if (e.target instanceof HTMLMediaElement) post({ type: 'play' });
      }, true);

      // macOS usually makes WebKit's media process the system "Now Playing"
      // app, so media keys and Control Center commands arrive here. Forward
      // them to the native queue, and stop the web app from taking them over
      // (left unhandled, "next track" just restarted the current song).
      try {
        const ms = navigator.mediaSession;
        if (ms) {
          const setHandler = ms.setActionHandler.bind(ms);
          const metaDesc = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(ms), 'metadata');
          [['play', 'play'], ['pause', 'pause'], ['nexttrack', 'next'], ['previoustrack', 'previous']].forEach(([action, name]) => {
            try { setHandler(action, () => post({ type: 'remote', action: name })); } catch (e) {}
          });
          try { setHandler('seekto', (d) => post({ type: 'remote', action: 'seek', t: d.seekTime })); } catch (e) {}
          ms.setActionHandler = function () {};
          // The web app can't set metadata; the native side does, via setMetadata.
          Object.defineProperty(ms, 'metadata', {
            configurable: true, set() {}, get() { return metaDesc ? metaDesc.get.call(ms) : null; }
          });
          lt.setMetadata = (m) => {
            try { if (metaDesc) metaDesc.set.call(ms, m ? new MediaMetadata(m) : null); } catch (e) {}
          };
        }
      } catch (e) {}
    })();
    """#
}

/// Breaks the retain cycle between WKUserContentController and its handler.
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(ucc, didReceive: message)
    }
}
