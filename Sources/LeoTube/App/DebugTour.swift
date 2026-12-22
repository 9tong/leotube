#if LEOTUBE_TOOLS
import AppKit
import SwiftUI
import YTMusicKit

/// Development aid: `LEOTUBE_DEBUG_TOUR=/some/dir` walks through the main
/// screens and writes a window snapshot of each to that directory.
@MainActor
enum DebugTour {
    /// Runs the test or tour the environment asks for. True if it replaces the
    /// normal start.
    static func start(_ app: AppModel) -> Bool {
        let player = app.player
        if ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_WAKETEST"] != nil {
            app.showWelcome = false
            Task { await wakeTest(app) }
            return true
        }
        if let dir = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_TURNTABLE"] {
            app.showWelcome = false
            Task { await turntableShots(app, dir: URL(fileURLWithPath: dir)) }
            return true
        }
        if let dir = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_CASSETTE"] {
            app.showWelcome = false
            Task { await cassetteShots(app, dir: URL(fileURLWithPath: dir)) }
            return true
        }
        if let dir = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_NOWPLAYING"],
           ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_PLAY"] == nil {
            app.showWelcome = false
            Task { await nowPlayingLayout(app, dir: URL(fileURLWithPath: dir)) }
            return true
        }
        if let vid = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_PLAY"] {
            app.showWelcome = false
            player.playRadio(from: MediaItem(id: vid, kind: .song, title: "Debug track", videoId: vid))
            if let dir = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_START_SHOTS"] {
                // Captures how the player looks while a song starts.
                Task {
                    if let size = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_TOUR_SIZE"]?.split(separator: "x").compactMap({ Double($0) }),
                       size.count == 2, let w = app.mainWindow {
                        w.setFrame(NSRect(x: 40, y: 40, width: size[0], height: size[1]), display: true)
                    }
                    for i in 0..<12 {
                        NSLog("[start] %.1fs loadingQueue=%d playing=%d buffering=%d ad=%d current=%@", Double(i) * 0.5,
                              player.isLoadingQueue ? 1 : 0, player.isPlaying ? 1 : 0, player.isBuffering ? 1 : 0,
                              player.isAd ? 1 : 0, player.current?.title ?? "-")
                        snapshot(to: URL(fileURLWithPath: dir).appendingPathComponent(String(format: "start-%02d.png", i)))
                        try? await Task.sleep(for: .milliseconds(500))
                    }
                }
            }
            if ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_OPEN_QUEUE"] != nil {
                Task {
                    try? await Task.sleep(for: .seconds(8))
                    if let i = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_QUEUE_AT"].flatMap(Int.init) {
                        player.debugSetIndex(i)
                    }
                    app.showQueuePopover = true
                    // The popover sometimes doesn't attach on the first try at launch.
                    for _ in 0..<5 where !NSApp.windows.contains(where: { $0.isVisible && "\(type(of: $0))".contains("Popover") }) {
                        try? await Task.sleep(for: .seconds(1))
                        app.showQueuePopover = false
                        try? await Task.sleep(for: .milliseconds(300))
                        app.showQueuePopover = true
                    }
                    guard ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_SCROLLTEST"] != nil else { return }
                    try? await Task.sleep(for: .seconds(30))
                    // Test runs start behind other apps; animate as if the window were in view.
                    app.isWindowVisible = true
                    await scrollTest(label: "playing")
                    player.pause()
                    try? await Task.sleep(for: .seconds(3))
                    await scrollTest(label: "paused")
                }
            }
            if let dir = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_NOWPLAYING"] {
                Task { await nowPlayingShots(app, dir: URL(fileURLWithPath: dir)) }
            }
            if ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_HOLDTEST"] != nil {
                Task { await holdTest(app) }
            }
            if let seek = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_SEEK"].flatMap(Double.init) {
                Task {
                    // Wait for the song itself (not a pre-roll ad) before seeking.
                    repeat { try? await Task.sleep(for: .seconds(1)) } while player.isAd || player.duration < 60
                    try? await Task.sleep(for: .seconds(2))
                    player.seek(to: seek)
                }
            }
            return true
        }
        return false
    }

    /// Test for `LEOTUBE_DEBUG_WAKETEST`: with a song loaded but paused, sends
    /// the "play" WebKit gives the web page's media session when the Mac wakes,
    /// as if the Mac had just woken. The song has to stay paused; later, the same
    /// commands have to reach resume(). Nothing plays: resume() only logs.
    private static func wakeTest(_ app: AppModel) async {
        let player = app.player, engine = app.engine
        let id = "dQw4w9WgXcQ"
        guard let q = try? await app.client.next(WatchTarget(videoId: id, playlistId: "RDAMVM" + id, params: "wAEB")) else {
            NSLog("[wake] couldn't load a queue"); return
        }
        player.debugOnResume = { NSLog("[wake] resume() reached"); return true }
        player.debugShowQueue(q.items, source: "Radio")
        // Wait for the hidden web page and its media session hooks.
        for _ in 0..<60 {
            if (try? await engine.webView.evaluateJavaScript("!!window.__lt")) as? Bool == true { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
        func report(_ step: String) {
            let held = player.wake.hold() != nil
            NSLog("[wake] %@ playing=%d held=%d current=%@", step, player.isPlaying ? 1 : 0, held ? 1 : 0, player.current?.title ?? "-")
        }
        report("loaded")
        player.wake.kernelWake = { [t = Date().addingTimeInterval(-0.4)] in t }
        _ = try? await engine.webView.evaluateJavaScript("window.webkit.messageHandlers.lt.postMessage({ type: 'remote', action: 'play' }); 1")
        try? await Task.sleep(for: .seconds(1))
        report("page-play-after-wake")
        player.remotePlay(from: "the system")
        player.remoteTogglePlayPause(from: "the system")
        try? await Task.sleep(for: .seconds(1))
        report("system-play-after-wake")
        player.wake.kernelWake = { [t = Date().addingTimeInterval(-WakeGuard.holdTime - 1)] in t }
        report("later")
        // Long after waking, Play from outside has to get through again.
        _ = try? await engine.webView.evaluateJavaScript("window.webkit.messageHandlers.lt.postMessage({ type: 'remote', action: 'play' }); 1")
        try? await Task.sleep(for: .seconds(1))
        player.remotePlay(from: "the system")
        player.wake.kernelWake = WakeGuard.readKernelWake
        report("kernel")
        // A wake in steps, as macOS tells apps about it: back into a dark
        // wake, then a full wake. The page's play must be held through both.
        let center = NSWorkspace.shared.notificationCenter
        center.post(name: NSWorkspace.willSleepNotification, object: NSWorkspace.shared)
        _ = try? await engine.webView.evaluateJavaScript("window.webkit.messageHandlers.lt.postMessage({ type: 'remote', action: 'play' }); 1")
        try? await Task.sleep(for: .seconds(1))
        report("dark-wake")
        center.post(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared)
        _ = try? await engine.webView.evaluateJavaScript("window.webkit.messageHandlers.lt.postMessage({ type: 'remote', action: 'play' }); 1")
        try? await Task.sleep(for: .seconds(1))
        report("full-wake")
        try? await Task.sleep(for: .seconds(WakeGuard.holdTime))
        report("after-full-wake")
        _ = try? await engine.webView.evaluateJavaScript("window.webkit.messageHandlers.lt.postMessage({ type: 'remote', action: 'play' }); 1")
        try? await Task.sleep(for: .seconds(1))
        NSLog("[wake] done")
    }

    /// Test for `LEOTUBE_DEBUG_HOLDTEST`: pauses the song, then has the web
    /// page try to start playback by itself three ways, as it did after the
    /// Mac woke from sleep. A paused song has to stay paused through all of
    /// them, and Play has to work afterwards.
    private static func holdTest(_ app: AppModel) async {
        let player = app.player, engine = app.engine
        repeat { try? await Task.sleep(for: .seconds(1)) } while player.isAd || player.duration < 60
        try? await Task.sleep(for: .seconds(3))
        func report(_ step: String, seconds: Int = 6) async {
            for i in 0..<(seconds * 2) {
                let paused = (try? await engine.webView.evaluateJavaScript(
                    "(() => { const v = document.querySelector('video'); return v ? v.paused : true })()")) as? Bool ?? true
                if i == seconds * 2 - 1 || !paused {
                    NSLog("[hold] %@ %.1fs playing=%d videoPlaying=%d current=%@", step, Double(i) * 0.5,
                          player.isPlaying ? 1 : 0, paused ? 0 : 1, player.current?.title ?? "-")
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        await report("before-pause", seconds: 1)
        player.pause()
        await report("paused")
        _ = try? await engine.webView.evaluateJavaScript("document.querySelector('video').play(); 1")
        await report("page-play")
        engine.webView.reload()
        await report("page-reload", seconds: 12)
        _ = try? await engine.webView.evaluateJavaScript("""
            document.querySelector('ytmusic-app').dispatchEvent(new CustomEvent('yt-navigate', { bubbles: true, composed: true,
              detail: { endpoint: { watchEndpoint: { videoId: 'jNQXAC9IVRw' } } } })); 1
            """)
        await report("page-other-video", seconds: 12)
        player.resume()
        await report("resume", seconds: 8)
        NSLog("[hold] done")
    }

    static func runIfRequested(_ app: AppModel) {
        if ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_SIDEBARTEST"] != nil {
            app.showWelcome = false
            Task { await sidebarTest(app) }
            return
        }
        guard let dir = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_TOUR"] else { return }
        let out = URL(fileURLWithPath: dir)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        app.showWelcome = false
        Task { @MainActor in
            @MainActor func shot(_ name: String, wait: Double = 5) async {
                try? await Task.sleep(for: .seconds(wait))
                snapshot(to: out.appendingPathComponent("\(name).png"))
            }
            if ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_WELCOME"] != nil {
                app.showWelcome = true
                await shot("00-welcome", wait: 3)
                app.showWelcome = false
            }
            let size = (ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_TOUR_SIZE"] ?? "1480x920")
                .split(separator: "x").compactMap { Double($0) }
            if size.count == 2, let w = NSApp.windows.first(where: { $0.isVisible && $0.frame.width > 400 && $0.alphaValue > 0 }) {
                w.setFrame(NSRect(x: 40, y: 40, width: size[0], height: size[1]), display: true)
            }
            app.selection = .home
            await shot("01-home", wait: 7)
            app.selection = .explore
            await shot("02-explore")
            app.push(BrowseTarget(browseId: "MPREb_L64BnYDQpHZ"))
            await shot("03-album")
            app.path = []
            app.push(BrowseTarget(browseId: "UCPC0L1d253x-KuMNwa05TpA"))
            await shot("04-artist")
            app.push(BrowseTarget(browseId: "VLPLkpaQgbH2nStd0401Ul7-ffbGc-equxdB"))
            await shot("05-playlist")
            app.selection = .search
            await shot("06-search-browse")
            app.search("taylor swift")
            await shot("07-search-results")
            app.selection = .library
            await shot("08-library", wait: 3)
            if let i = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_QUEUE_AT"].flatMap(Int.init) {
                app.player.debugSetIndex(i)
            }
            app.showQueuePopover = true
            app.selection = .home
            await shot("09-home-queue", wait: 4)
            if let pop = NSApp.windows.first(where: { $0.isVisible && String(describing: type(of: $0)).contains("Popover") }) {
                snapshot(window: pop, to: out.appendingPathComponent("09b-queue-popover.png"))
            }
            app.showQueuePopover = false
            app.showNowPlaying = true
            await shot("10-now-playing", wait: 4)
            app.showNowPlaying = false
            app.showLogin = true
            try? await Task.sleep(for: .seconds(8))
            if let sheet = NSApp.windows.first(where: { $0.isVisible && $0.frame.width > 400 && $0.alphaValue > 0 })?.attachedSheet {
                snapshot(window: sheet, to: out.appendingPathComponent("11-login.png"))
            }
            app.showLogin = false
            NSLog("[tour] done")
        }
    }

    private typealias CreateImageFn = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

    static func snapshot(to url: URL) {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.frame.width > 400 && $0.alphaValue > 0 }) else { return }
        snapshot(window: window, to: url)
    }

    static func snapshot(window: NSWindow, to url: URL) {
        // Prefer the real composited window (includes Liquid Glass).
        if let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") {
            let fn = unsafeBitCast(sym, to: CreateImageFn.self)
            // kCGWindowListOptionIncludingWindow = 1 << 3, kCGWindowImageBoundsIgnoreFraming = 1 << 0
            if let img = fn(.null, 1 << 3, UInt32(window.windowNumber), 1 << 0)?.takeRetainedValue(), img.width > 10 {
                try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: url)
                NSLog("[tour] wrote %@ (composited)", url.path)
                return
            }
        }
        guard let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        NSLog("[tour] wrote %@", url.path)
    }

    /// Captures the Now Playing page at several window sizes with a real
    /// queue loaded, without playing anything.
    static func nowPlayingLayout(_ app: AppModel, dir: URL) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let id = "dQw4w9WgXcQ"
        guard let q = try? await app.client.next(WatchTarget(videoId: id, playlistId: "RDAMVM" + id, params: "wAEB")) else {
            NSLog("[turntable] couldn't load a queue"); return
        }
        app.player.debugShowQueue(q.items, source: "Radio · \(q.items.first?.title ?? "")")
        app.showWelcome = false
        if let home = try? await app.client.browse("FEmusic_explore") {
            app.library.debugShow(home.shelves.flatMap(\.items).filter { $0.browse != nil && ($0.kind == .playlist || $0.kind == .album) })
        }
        if app.library.playlists.isEmpty, let home = try? await app.client.home() {
            app.library.debugShow(home.shelves.flatMap(\.items).filter { $0.browse != nil && ($0.kind == .playlist || $0.kind == .album) })
        }
        for (w, h) in [(1480, 920), (899, 900), (1100, 700), (600, 500)] {
            app.showNowPlaying = false
            app.mainWindow?.setFrame(NSRect(x: 40, y: 40, width: w, height: h), display: true)
            try? await Task.sleep(for: .seconds(1))
            app.showNowPlaying = true
            try? await Task.sleep(for: .seconds(4))
            snapshot(to: dir.appendingPathComponent("layout-\(w)x\(h).png"))
        }
        NSLog("[turntable] layout done")
    }

    /// Opens Now Playing and captures the turntable while it starts, seeks,
    /// pauses, resumes and changes songs. Core Animation's current frame is
    /// drawn from the presentation layers (`*-frame.png`), because a window
    /// capture may show only where the animations end.
    static func nowPlayingShots(_ app: AppModel, dir: URL) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let p = app.player
        if let size = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_TOUR_SIZE"]?.split(separator: "x").compactMap({ Double($0) }),
           size.count == 2, let w = app.mainWindow {
            w.setFrame(NSRect(x: 40, y: 40, width: size[0], height: size[1]), display: true)
        }
        repeat { try? await Task.sleep(for: .seconds(1)) } while p.isAd || p.duration < 60 || !p.queue.hasNext
        app.mainWindow?.orderFrontRegardless()
        app.showNowPlaying = true
        // Test windows start behind other apps; animate as if in view.
        app.isWindowVisible = true
        func frames(_ name: String, count: Int, every ms: Int = 250) async {
            let t0 = CACurrentMediaTime()
            for i in 0..<count {
                guard let view = findTurntable(app.mainWindow?.contentView) else { NSLog("[turntable] no view"); return }
                NSLog("[turntable] %@ %.2fs playing=%d buffering=%d ad=%d t=%.1f/%.1f %@", name, CACurrentMediaTime() - t0, p.isPlaying ? 1 : 0,
                      p.isBuffering ? 1 : 0, p.isAd ? 1 : 0, p.time(at: .now), p.duration, view.debugDescriptionOfMotion)
                view.debugSnapshot(to: dir.appendingPathComponent(String(format: "%@-%02d-frame.png", name, i)))
                try? await Task.sleep(for: .milliseconds(ms))
            }
        }
        func window(_ name: String) { snapshot(to: dir.appendingPathComponent("\(name).png")) }
        await frames("start", count: 10)
        window("w1-playing")
        p.seek(to: p.duration * 0.6)
        await frames("seek", count: 6)
        p.pause()
        await frames("pause", count: 8)
        window("w2-paused")
        p.resume()
        await frames("resume", count: 8)
        p.next()
        await frames("next", count: 16, every: 150)
        window("w3-next")
        p.previous()
        await frames("previous", count: 16, every: 150)
        for _ in 0..<3 { p.next(); try? await Task.sleep(for: .milliseconds(250)) }
        await frames("skip", count: 10)
        NSLog("[turntable] done")
    }

    /// Captures the cassette player shut, opening, open, changing tapes,
    /// shutting, and with a key held, from the window as it's shown. Nothing plays.
    static func cassetteShots(_ app: AppModel, dir: URL) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let id = "dQw4w9WgXcQ"
        guard let q = try? await app.client.next(WatchTarget(videoId: id, playlistId: "RDAMVM" + id, params: "wAEB")) else {
            NSLog("[cassette] couldn't load a queue"); return
        }
        app.player.debugShowQueue(q.items, source: "Radio")
        app.showWelcome = false
        app.mainWindow?.setFrame(NSRect(x: 40, y: 40, width: 1480, height: 920), display: true)
        app.mainWindow?.orderFrontRegardless()
        app.isWindowVisible = true
        app.showNowPlaying = true
        try? await Task.sleep(for: .seconds(5))
        guard let view = find(CassetteNSView.self, in: app.mainWindow?.contentView) else { NSLog("[cassette] no view"); return }
        func shot(_ name: String) {
            NSLog("[cassette] %@ %@", name, view.debugDescriptionOfMotion)
            snapshot(to: dir.appendingPathComponent("\(name).png"))
        }
        func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
        NSLog("[cassette] hits %@", view.debugHitCheck)
        shot("01-shut")
        await view.debugPress("eject")
        await wait(0.12); shot("02-opening")
        await wait(1.2); shot("03-open")
        view.debugChangeTape()
        await wait(0.35); shot("04-leaving")
        await wait(0.45); shot("05-arriving")
        await wait(0.6); shot("06-arrived")
        await view.debugPress("eject")
        await wait(0.3); shot("07-shutting")
        await wait(1.2); shot("08-shut")
        // Only how a key looks held down: pressing one would change songs.
        view.debugShowKey("rewind", down: true)
        await wait(0.4); shot("09-key-down")
        view.debugShowKey("rewind", down: false)
        app.player.volume = 0.2
        await wait(1); shot("10-volume")
        app.player.volume = 1
        NSLog("[cassette] done")
    }

    /// Captures the turntable at rest, putting the arm on a record, seeking,
    /// changing records and stopping, from the window as it's shown. The
    /// turntable is told the player is playing; nothing plays.
    static func turntableShots(_ app: AppModel, dir: URL) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let id = "dQw4w9WgXcQ"
        guard let q = try? await app.client.next(WatchTarget(videoId: id, playlistId: "RDAMVM" + id, params: "wAEB")) else {
            NSLog("[turntable] couldn't load a queue"); return
        }
        app.player.debugShowQueue(q.items, source: "Radio")
        app.showWelcome = false
        app.mainWindow?.setFrame(NSRect(x: 40, y: 40, width: 1480, height: 920), display: true)
        app.mainWindow?.orderFrontRegardless()
        app.isWindowVisible = true
        app.showNowPlaying = true
        try? await Task.sleep(for: .seconds(5))
        guard let view = find(TurntableNSView.self, in: app.mainWindow?.contentView) else { NSLog("[turntable] no view"); return }
        func shot(_ name: String) {
            NSLog("[turntable] %@ %@", name, view.debugDescriptionOfMotion)
            snapshot(to: dir.appendingPathComponent("\(name).png"))
        }
        func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
        let p = app.player
        var s = view.debugState
        s.trackID = p.queue.current?.id.uuidString; s.artworkURL = p.current?.artwork.url(size: 544); s.order = p.index
        s.isPlaying = false; s.isBuffering = false; s.isAd = false; s.duration = 212; s.time = 0; s.date = .now; s.isVisible = true
        view.debugApply(s)
        await wait(1); shot("01-rest")
        s.isPlaying = true; s.time = 0; s.date = .now
        view.debugApply(s)
        await wait(0.3); shot("02-lifting")
        await wait(0.5); shot("03-swinging")
        await wait(1.5); shot("04-playing")
        s.time = 160; s.date = .now
        view.debugApply(s)
        await wait(0.45); shot("05-seeking")
        await wait(1.5); shot("06-near-end")
        let next = p.queue.next
        s.trackID = next?.id.uuidString ?? "debug-next"; s.artworkURL = next?.item.artwork.url(size: 544); s.order += 1; s.time = 0; s.date = .now
        view.debugApply(s)
        await wait(0.45); shot("07-arm-back")
        await wait(0.55); shot("08-record-leaving")
        await wait(0.45); shot("09-record-arriving")
        await wait(1.1); shot("10-new-record")
        await wait(2); shot("11-playing")
        s.time = view.debugState.position(at: .now); s.isPlaying = false; s.date = .now
        view.debugApply(s)
        await wait(0.6); shot("12-stopping")
        await wait(2); shot("13-rest")
        NSLog("[turntable] done")
    }

    private static func find<V: NSView>(_ type: V.Type, in view: NSView?) -> V? {
        guard let view else { return nil }
        if let v = view as? V { return v }
        for sub in view.subviews { if let v = find(type, in: sub) { return v } }
        return nil
    }

    private static func findTurntable(_ view: NSView?) -> TurntableNSView? {
        guard let view else { return nil }
        if let t = view as? TurntableNSView { return t }
        for sub in view.subviews { if let t = findTurntable(sub) { return t } }
        return nil
    }

    /// Scrolls the queue pop-up's list at 60 fps for 6 s and reports frames
    /// that took noticeably longer than one display frame (hitches).
    static func scrollTest(label: String) async {
        guard let pop = NSApp.windows.first(where: { $0.isVisible && String(describing: type(of: $0)).contains("Popover") }),
              let scroll = findScrollView(pop.contentView) else {
            NSLog("[scroll] no popover list; windows: %@", NSApp.windows.map { "\(type(of: $0)) visible=\($0.isVisible)" }.joined(separator: ", "))
            return
        }
        if let shot = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_QUEUE_SHOT"] {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: 150))
            scroll.reflectScrolledClipView(scroll.contentView)
            try? await Task.sleep(for: .seconds(1))
            snapshot(window: pop, to: URL(fileURLWithPath: shot))
            try? await Task.sleep(for: .milliseconds(200))
            snapshot(window: pop, to: URL(fileURLWithPath: shot.replacingOccurrences(of: ".png", with: "-b.png")))
        }
        NSLog("[scroll] start %@", label)
        let clip = scroll.contentView
        let maxY = max(0, (scroll.documentView?.frame.height ?? 0) - clip.bounds.height)
        let span = min(500, maxY / 3)
        // Top of the list (the Played section when there is one), then the bottom (Up Next).
        for (region, lo) in [("top", CGFloat(0)), ("bottom", maxY - span)] {
            var y = lo, dir: CGFloat = 1
            var last = CACurrentMediaTime(), hitches = 0, worst = 0.0, frames = 0, slow = 0, total = 0.0
            var work = 0.0, worstWork = 0.0
            let bodies = QueueRow.debugBodyCount
            let end = last + 4
            while CACurrentMediaTime() < end {
                y += dir * 6
                if y > lo + span || y < lo { dir = -dir; y = min(max(y, lo), lo + span) }
                let t0 = CACurrentMediaTime()
                clip.scroll(to: NSPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(clip)
                pop.contentView?.layoutSubtreeIfNeeded()
                pop.displayIfNeeded()
                CATransaction.flush()
                let w = (CACurrentMediaTime() - t0) * 1000
                work += w
                worstWork = max(worstWork, w)
                try? await Task.sleep(for: .milliseconds(16))
                let now = CACurrentMediaTime()
                let dt = (now - last) * 1000
                if dt > 33 { hitches += 1 }
                if dt > 20 { slow += 1 }
                total += dt
                worst = max(worst, dt)
                frames += 1
                last = now
            }
            NSLog("[scroll] %@ %@: %d frames, avg %.1f ms, %d slow, %d hitches, worst %.0f ms; scroll work avg %.2f ms, worst %.1f ms; %d row bodies",
                  label, region, frames, total / Double(max(frames, 1)), slow, hitches, worst,
                  work / Double(max(frames, 1)), worstWork, QueueRow.debugBodyCount - bodies)
        }
    }

    /// Opens a page (`LEOTUBE_DEBUG_SIDEBAR_PAGE=<browseId>`, Home by
    /// default), then hides and shows the sidebar a few times, the way the
    /// toolbar button does, and reports frames dropped during each animation.
    static func sidebarTest(_ app: AppModel) async {
        try? await Task.sleep(for: .seconds(10))
        switch ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_SIDEBAR_PAGE"] {
        case nil: break
        case "explore": app.selection = .explore
        case "library": app.selection = .library
        case "search": app.selection = .search
        case let id?: app.push(BrowseTarget(browseId: id))
        }
        try? await Task.sleep(for: .seconds(6))
        guard let window = app.mainWindow, let split = findSplitViewController(window.contentView) else {
            NSLog("[sidebar] no split view"); return
        }
        if let size = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_TOUR_SIZE"]?.split(separator: "x").compactMap({ Double($0) }),
           size.count == 2 {
            window.setFrame(NSRect(x: 40, y: 40, width: size[0], height: size[1]), display: true)
        }
        // A window hidden behind other apps isn't redrawn, so bring it forward
        // (without activating the app) or there's nothing to measure.
        window.orderFrontRegardless()
        if ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_ACTIVATE"] != nil {
            // Sidebar colors differ in the active window, so captures of them need focus.
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
        }
        try? await Task.sleep(for: .seconds(1))
        if let shot = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_SIDEBAR_SHOT"] {
            snapshot(window: window, to: URL(fileURLWithPath: shot))
        }
        let probe = FrameProbe()
        let link = window.displayLink(target: probe, selector: #selector(FrameProbe.tick(_:)))
        link.add(to: .main, forMode: .common)
        for _ in 0..<8 {
            probe.reset()
            split.toggleSidebar(nil)
            try? await Task.sleep(for: .milliseconds(900))
            NSLog("[sidebar] %@: %d frames, %d dropped, worst gap %.0f ms",
                  split.splitViewItems.first?.isCollapsed == true ? "hide" : "show",
                  probe.frames, probe.dropped, probe.worst * 1000)
        }
        link.invalidate()
        NSLog("[sidebar] done")
    }

    private final class FrameProbe: NSObject {
        var frames = 0, dropped = 0, worst = 0.0
        private var last: CFTimeInterval = 0

        func reset() { frames = 0; dropped = 0; worst = 0; last = 0 }

        @objc func tick(_ link: CADisplayLink) {
            let interval = max(link.targetTimestamp - link.timestamp, 1.0 / 120)
            if last > 0 {
                let gap = link.timestamp - last
                if gap > interval * 1.5 { dropped += Int((gap / interval).rounded()) - 1 }
                worst = max(worst, gap)
            }
            last = link.timestamp
            frames += 1
        }
    }

    private static func findSplitViewController(_ view: NSView?) -> NSSplitViewController? {
        guard let view else { return nil }
        if let split = view as? NSSplitView, let vc = split.delegate as? NSSplitViewController,
           vc.splitViewItems.contains(where: { $0.behavior == .sidebar }) { return vc }
        for sub in view.subviews { if let vc = findSplitViewController(sub) { return vc } }
        return nil
    }

    private static func findScrollView(_ view: NSView?) -> NSScrollView? {
        guard let view else { return nil }
        if let s = view as? NSScrollView, (s.documentView?.frame.height ?? 0) > s.contentView.bounds.height { return s }
        for sub in view.subviews { if let s = findScrollView(sub) { return s } }
        return nil
    }
}
#endif
