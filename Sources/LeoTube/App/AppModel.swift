import AppKit
import Observation
import SwiftUI
import WebKit
import YTMusicKit

enum SidebarItem: Hashable {
    case home, explore, library, search
    case collection(BrowseTarget, title: String)
}

enum Route: Hashable {
    case browse(BrowseTarget)
}

enum InspectorTab: String, CaseIterable, Identifiable {
    case queue = "Up Next", lyrics = "Lyrics", related = "Related"
    var id: String { rawValue }
}

enum AppearanceMode: String, CaseIterable, Identifiable {
    case dark, system, light
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var colorScheme: ColorScheme? {
        switch self {
        case .dark: return .dark
        case .light: return .light
        case .system: return nil
        }
    }
}

/// What the Now Playing page shows the music on.
enum NowPlayingStyle: String, CaseIterable, Identifiable {
    case turntable, cassette
    var id: String { rawValue }
    var title: String {
        switch self {
        case .turntable: return "Turntable"
        case .cassette: return "Cassette Player"
        }
    }
    var symbol: String {
        switch self {
        case .turntable: return "opticaldisc"
        case .cassette: return "recordingtape"
        }
    }
}

struct Toast: Identifiable, Equatable {
    let id = UUID()
    var message: String
}

@MainActor
@Observable
final class AppModel {
    let auth = AuthManager()
    let client: YTMusicClient
    let engine: PlayerEngine
    let player: PlaybackController

    var selection: SidebarItem? = .home {
        didSet { if oldValue != selection { path = [] } }
    }
    var path: [Route] = []
    var searchText = ""
    var submittedQuery = ""
    var showQueuePopover = false
    /// False while the window is hidden, minimised or fully covered, so
    /// periodic UI updates (progress, equalizer) can pause in the background.
    var isWindowVisible = true
    /// The window hosting the main UI; other windows (Settings, sheets, the
    /// hidden player host) must not affect `isWindowVisible`.
    @ObservationIgnored weak var mainWindow: NSWindow?
    var showInspector = false {
        didSet { updateSidebarForSpace() }
    }
    var columnVisibility: NavigationSplitViewVisibility = .all
    @ObservationIgnored var windowWidth: CGFloat = 1480 {
        didSet { updateSidebarForSpace() }
    }
    @ObservationIgnored private var sidebarAutoHidden = false
    @ObservationIgnored private var sidebarDidNotFit = false
    var inspectorTab: InspectorTab = .queue
    var showNowPlaying = false
    var showLogin = false
    var showWelcome = false
    var showNewPlaylist = false
    var pendingPlaylistItems: [MediaItem] = []
    var libraryPlaylists: [MediaItem] = []
    var playbackNeedsSignIn = false
    @ObservationIgnored private var visitorResetAttempted = false
    var toast: Toast?
    /// Bumped whenever account-dependent pages must reload.
    var sessionID = UUID()
    var nowPlayingStyle: NowPlayingStyle = .turntable {
        didSet { UserDefaults.standard.set(nowPlayingStyle.rawValue, forKey: "nowPlayingStyle") }
    }
    var appearance: AppearanceMode = .dark {
        didSet { UserDefaults.standard.set(appearance.rawValue, forKey: "appearance") }
    }
    var contentLanguage: String { didSet { applyLocale() } }
    var contentRegion: String { didSet { applyLocale() } }

    /// What was saved, removed, subscribed to or unsubscribed from here, by
    /// playlist or channel ID: pages loaded before that still say otherwise.
    private(set) var savedChanges: [String: Bool] = [:]
    /// Bumped when the library changes, so an open library list reloads.
    private(set) var libraryRevision = 0

    @ObservationIgnored private var pageCache: [BrowseTarget: (page: BrowsePage, date: Date)] = [:]
    @ObservationIgnored private var toastTask: Task<Void, Never>?

    init() {
        let d = UserDefaults.standard
        let lang = d.string(forKey: "contentLanguage") ?? AppModel.systemLanguage
        let region = d.string(forKey: "contentRegion") ?? (Locale.current.region?.identifier ?? "US")
        contentLanguage = lang
        contentRegion = region
        client = YTMusicClient(language: lang, region: region,
                               cookieProvider: { await AppModel.sessionCookies() })
        engine = PlayerEngine(dataStore: AuthManager.sharedDataStore)
        player = PlaybackController(engine: engine, client: client)
        player.onToast = { [weak self] in self?.showToast($0) }
        player.onSignInRequired = { [weak self] reason in self?.handleSignInRequired(reason) }
        let style = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_NOWPLAYING_STYLE"] ?? d.string(forKey: "nowPlayingStyle")
        if let s = style.flatMap({ NowPlayingStyle(rawValue: $0) }) { _nowPlayingStyle = s }
        if let a = d.string(forKey: "appearance"), let m = AppearanceMode(rawValue: a) { appearance = m }
    }

    @MainActor static func sessionCookies() async -> [HTTPCookie] {
        await AuthManager.sharedDataStore.httpCookieStore.allCookies()
    }

    static var systemLanguage: String {
        let pref = Locale.preferredLanguages.first ?? "en"
        if pref.hasPrefix("zh-Hant") || pref.hasPrefix("zh-TW") || pref.hasPrefix("zh-HK") { return "zh-TW" }
        if pref.hasPrefix("zh") { return "zh-CN" }
        if pref.hasPrefix("pt-BR") { return "pt" }
        return String(pref.prefix { $0 != "-" })
    }

    private func applyLocale() {
        UserDefaults.standard.set(contentLanguage, forKey: "contentLanguage")
        UserDefaults.standard.set(contentRegion, forKey: "contentRegion")
        let lang = contentLanguage, region = contentRegion
        Task {
            await client.setLocale(language: lang, region: region)
            invalidateCaches()
        }
    }

    // MARK: - Lifecycle

    func bootstrap() async {
        let signedIn = await auth.refresh()
        engine.warmUp()
        TurntableArt.prewarm()
        CassetteArt.prewarm()
        defer { DebugTour.runIfRequested(self) }
        if ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_MUTE"] != nil { engine.setVolume(0) }
        if ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_WAKETEST"] != nil {
            showWelcome = false
            Task { await runWakeTest() }
            return
        }
        if let dir = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_TURNTABLE"] {
            showWelcome = false
            Task { await DebugTour.turntableShots(self, dir: URL(fileURLWithPath: dir)) }
            return
        }
        if let dir = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_CASSETTE"] {
            showWelcome = false
            Task { await DebugTour.cassetteShots(self, dir: URL(fileURLWithPath: dir)) }
            return
        }
        if let dir = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_NOWPLAYING"],
           ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_PLAY"] == nil {
            showWelcome = false
            Task { await DebugTour.nowPlayingLayout(self, dir: URL(fileURLWithPath: dir)) }
            return
        }
        if let vid = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_PLAY"] {
            showWelcome = false
            player.playRadio(from: MediaItem(id: vid, kind: .song, title: "Debug track", videoId: vid))
            if let dir = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_START_SHOTS"] {
                // Captures how the player looks while a song starts.
                Task {
                    if let size = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_TOUR_SIZE"]?.split(separator: "x").compactMap({ Double($0) }),
                       size.count == 2, let w = mainWindow {
                        w.setFrame(NSRect(x: 40, y: 40, width: size[0], height: size[1]), display: true)
                    }
                    for i in 0..<12 {
                        NSLog("[start] %.1fs loadingQueue=%d playing=%d buffering=%d ad=%d current=%@", Double(i) * 0.5,
                              player.isLoadingQueue ? 1 : 0, player.isPlaying ? 1 : 0, player.isBuffering ? 1 : 0,
                              player.isAd ? 1 : 0, player.current?.title ?? "-")
                        DebugTour.snapshot(to: URL(fileURLWithPath: dir).appendingPathComponent(String(format: "start-%02d.png", i)))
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
                    showQueuePopover = true
                    // The popover sometimes doesn't attach on the first try at launch.
                    for _ in 0..<5 where !NSApp.windows.contains(where: { $0.isVisible && "\(type(of: $0))".contains("Popover") }) {
                        try? await Task.sleep(for: .seconds(1))
                        showQueuePopover = false
                        try? await Task.sleep(for: .milliseconds(300))
                        showQueuePopover = true
                    }
                    guard ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_SCROLLTEST"] != nil else { return }
                    try? await Task.sleep(for: .seconds(30))
                    // Test runs start behind other apps; animate as if the window were in view.
                    isWindowVisible = true
                    await DebugTour.scrollTest(label: "playing")
                    player.pause()
                    try? await Task.sleep(for: .seconds(3))
                    await DebugTour.scrollTest(label: "paused")
                }
            }
            if let dir = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_NOWPLAYING"] {
                Task { await DebugTour.nowPlayingShots(self, dir: URL(fileURLWithPath: dir)) }
            }
            if ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_HOLDTEST"] != nil {
                Task { await runHoldTest() }
            }
            if let seek = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_SEEK"].flatMap(Double.init) {
                Task {
                    // Wait for the song itself (not a pre-roll ad) before seeking.
                    repeat { try? await Task.sleep(for: .seconds(1)) } while player.isAd || player.duration < 60
                    try? await Task.sleep(for: .seconds(2))
                    player.seek(to: seek)
                }
            }
            return
        }
        if signedIn {
            await loadAccount()
        } else if !UserDefaults.standard.bool(forKey: "guestMode") {
            showWelcome = true
        }
    }

    /// Test for `LEOTUBE_DEBUG_WAKETEST`: with a song loaded but paused, sends
    /// the "play" WebKit gives the web page's media session when the Mac wakes,
    /// as if the Mac had just woken. The song has to stay paused; later, the same
    /// commands have to reach resume(). Nothing plays: resume() only logs.
    private func runWakeTest() async {
        let id = "dQw4w9WgXcQ"
        guard let q = try? await client.next(WatchTarget(videoId: id, playlistId: "RDAMVM" + id, params: "wAEB")) else {
            NSLog("[wake] couldn't load a queue"); return
        }
        PlaybackController.debugNoResume = true
        player.debugShowQueue(q.items, source: "Radio")
        // Wait for the hidden web page and its media session hooks.
        for _ in 0..<60 {
            if (try? await engine.webView.evaluateJavaScript("!!window.__lt")) as? Bool == true { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
        func report(_ step: String) {
            let held = PlaybackController.lastWake.map { Date().timeIntervalSince($0) < PlaybackController.wakeHold } ?? false
            NSLog("[wake] %@ playing=%d held=%d current=%@", step, player.isPlaying ? 1 : 0, held ? 1 : 0, player.current?.title ?? "-")
        }
        report("loaded")
        PlaybackController.debugWake = Date().addingTimeInterval(-0.4)
        _ = try? await engine.webView.evaluateJavaScript("window.webkit.messageHandlers.lt.postMessage({ type: 'remote', action: 'play' }); 1")
        try? await Task.sleep(for: .seconds(1))
        report("page-play-after-wake")
        player.remotePlay(from: "the system")
        player.remoteTogglePlayPause(from: "the system")
        try? await Task.sleep(for: .seconds(1))
        report("system-play-after-wake")
        PlaybackController.debugWake = Date().addingTimeInterval(-PlaybackController.wakeHold - 1)
        report("later")
        // Long after waking, Play from outside has to get through again.
        _ = try? await engine.webView.evaluateJavaScript("window.webkit.messageHandlers.lt.postMessage({ type: 'remote', action: 'play' }); 1")
        try? await Task.sleep(for: .seconds(1))
        player.remotePlay(from: "the system")
        PlaybackController.debugWake = nil
        report("kernel")
        NSLog("[wake] done")
    }

    /// Test for `LEOTUBE_DEBUG_HOLDTEST`: pauses the song, then has the web
    /// page try to start playback by itself three ways, as it did after the
    /// Mac woke from sleep. A paused song has to stay paused through all of
    /// them, and Play has to work afterwards.
    private func runHoldTest() async {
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

    func didSignIn() async {
        showLogin = false
        playbackNeedsSignIn = false
        showWelcome = false
        await auth.refresh()
        await client.resetVisitor()
        invalidateCaches()
        engine.webView.reload()
        await loadAccount()
        showToast(auth.account.map { "Signed in as \($0.name)" } ?? "Signed in")
        if player.errorMessage != nil {
            try? await Task.sleep(for: .seconds(2))
            player.retryCurrent()
        }
    }

    func signOut() async {
        await auth.signOut()
        await client.resetVisitor()
        libraryPlaylists = []
        invalidateCaches()
        engine.webView.reload()
        selection = .home
        showToast("Signed out")
    }

    /// YouTube refused playback for the anonymous session. Start a fresh
    /// visitor session once; if that fails too, ask the user to sign in.
    private func handleSignInRequired(_ reason: String) {
        if auth.isSignedIn || visitorResetAttempted {
            playbackNeedsSignIn = true
            showToast(auth.isSignedIn ? "YouTube couldn’t play this: \(reason)" : "Sign in to keep listening — YouTube is asking to verify you")
            return
        }
        visitorResetAttempted = true
        Task {
            await auth.signOut()
            await client.resetVisitor()
            engine.webView.load(URLRequest(url: URL(string: "https://music.youtube.com/")!))
            try? await Task.sleep(for: .seconds(3))
            player.retryCurrent()
        }
    }

    func continueAsGuest() {
        UserDefaults.standard.set(true, forKey: "guestMode")
        showWelcome = false
    }

    private func loadAccount() async {
        auth.account = try? await client.accountInfo()
        await refreshLibraryPlaylists()
    }

    func refreshLibraryPlaylists() async {
        guard auth.isSignedIn else { return }
        guard let page = try? await client.browse("FEmusic_liked_playlists") else { return }
        libraryPlaylists = page.shelves.flatMap(\.items).filter {
            $0.browse != nil && ($0.kind == .playlist || $0.kind == .album)
        }
    }

    var editablePlaylists: [MediaItem] {
        libraryPlaylists.filter { p in
            guard let id = p.browse?.browseId else { return false }
            return id != "VLLM" && id != "VLSE" && !id.hasPrefix("VLRD")
        }
    }

    func invalidateCaches() {
        pageCache.removeAll()
        savedChanges = [:]
        sessionID = UUID()
    }

    // MARK: - Data

    func page(_ target: BrowseTarget, force: Bool = false) async throws -> BrowsePage {
        if !force, let c = pageCache[target], Date().timeIntervalSince(c.date) < 600 { return c.page }
        let page = try await client.browse(target)
        pageCache[target] = (page, .now)
        return page
    }

    func cachedPage(_ target: BrowseTarget) -> BrowsePage? { pageCache[target]?.page }

    /// Seconds since the page was fetched; infinite when it is known to be out of date.
    func cachedPageAge(_ target: BrowseTarget) -> TimeInterval {
        guard let c = pageCache[target], c.date != .distantPast else { return .infinity }
        return Date().timeIntervalSince(c.date)
    }

    /// Makes the library lists load again. Their old contents stay on screen
    /// until the new ones arrive.
    private func libraryChanged() {
        for target in pageCache.keys where LibraryTab.allCases.contains(where: { $0.browseId == target.browseId }) {
            pageCache[target]?.date = .distantPast
        }
        libraryRevision += 1
    }

    // MARK: - Navigation

    func push(_ target: BrowseTarget) {
        if selection == .search, path.isEmpty, submittedQuery.isEmpty { submittedQuery = searchText }
        path.append(.browse(target))
    }

    /// Primary action for an item (click on a card / row).
    func open(_ item: MediaItem) {
        switch item.kind {
        case .song, .video:
            player.playRadio(from: item)
        case .episode:
            if item.videoId != nil { player.playRadio(from: item) } else if let b = item.browse { push(b) }
        default:
            if let b = item.browse { push(b) }
            else if let p = item.play { player.play(target: p, source: item.title) }
        }
    }

    /// Play button on a card: plays songs directly and collections in full.
    func play(_ item: MediaItem) {
        if item.kind.isPlayable, item.videoId != nil {
            player.playRadio(from: item)
        } else if let p = item.play {
            player.play(target: p, source: item.title)
        } else if let b = item.browse {
            Task {
                guard let page = try? await page(b) else { return }
                if let p = page.header?.play { player.play(target: p, source: page.header?.title) }
                else if let s = page.header?.shuffle { player.play(target: s, source: page.header?.title) }
                else { player.play(items: page.tracks, source: page.header?.title) }
            }
        }
    }

    func startRadio(_ item: MediaItem) {
        if let vid = item.videoId {
            player.play(target: WatchTarget(videoId: vid, playlistId: "RDAMVM" + vid, params: "wAEB"), source: "Radio · \(item.title)")
        } else if let pid = item.play?.playlistId ?? item.playlistId {
            player.play(target: WatchTarget(playlistId: "RDAMPL" + pid, params: "wAEB"), source: "Radio · \(item.title)")
        }
    }

    func handle(_ endpoint: Endpoint, title: String? = nil) {
        switch endpoint {
        case .browse(let b): push(b)
        case .watch(let w): player.play(target: w, source: title)
        case .search(let q, _): search(q)
        case .url(let u): if let url = URL(string: u) { NSWorkspace.shared.open(url) }
        }
    }

    func openArtist(_ link: EntityLink) {
        guard let id = link.browseId else { return }
        push(BrowseTarget(browseId: id, pageType: "MUSIC_PAGE_TYPE_ARTIST"))
    }

    func openAlbum(_ link: EntityLink) {
        guard let id = link.browseId else { return }
        push(BrowseTarget(browseId: id, pageType: "MUSIC_PAGE_TYPE_ALBUM"))
    }

    func search(_ query: String) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        searchText = q
        submittedQuery = q
        selection = .search
        path = []
    }

    // MARK: - Library actions

    func requireSignIn() -> Bool {
        if auth.isSignedIn { return true }
        showLogin = true
        return false
    }

    func setSaved(_ saved: Bool, playlistId: String, title: String) {
        guard requireSignIn() else { return }
        let before = savedChanges[playlistId]
        savedChanges[playlistId] = saved
        Task {
            do {
                try await client.setSaved(playlistId: playlistId, saved)
                showToast(saved ? "Added “\(title)” to your library" : "Removed “\(title)” from your library")
                libraryChanged()
                await refreshLibraryPlaylists()
                // The lists can trail the change by a moment.
                try? await Task.sleep(for: .seconds(3))
                libraryChanged()
                await refreshLibraryPlaylists()
            } catch {
                savedChanges[playlistId] = before
                showToast(error.localizedDescription)
            }
        }
    }

    /// Saves an album or playlist known only by its card. Some cards (the top
    /// search result) don't carry the playlist ID; the album's page does.
    func setSaved(_ saved: Bool, item: MediaItem) {
        guard requireSignIn() else { return }
        if let pid = item.savedID {
            setSaved(saved, playlistId: pid, title: item.title)
        } else if let target = item.browse {
            Task {
                do {
                    guard let pid = try await page(target).header?.playlistId else { throw YTMusicError.invalidResponse }
                    setSaved(saved, playlistId: pid, title: item.title)
                } catch { showToast(error.localizedDescription) }
            }
        }
    }

    func setSubscribed(_ subscribed: Bool, channelId: String, name: String) {
        guard requireSignIn() else { return }
        let before = savedChanges[channelId]
        savedChanges[channelId] = subscribed
        Task {
            do {
                try await client.setSubscribed(channelId: channelId, subscribed)
                showToast(subscribed ? "Subscribed to \(name)" : "Unsubscribed from \(name)")
                libraryChanged()
            } catch {
                savedChanges[channelId] = before
                showToast(error.localizedDescription)
            }
        }
    }

    func add(_ items: [MediaItem], toPlaylist playlist: MediaItem) {
        guard requireSignIn(), let bid = playlist.browse?.browseId else { return }
        let pid = bid.hasPrefix("VL") ? String(bid.dropFirst(2)) : bid
        Task {
            var tracks: [MediaItem] = []
            for i in items { tracks += await player.tracks(for: i) }
            let ids = tracks.compactMap(\.videoId)
            guard !ids.isEmpty else { return }
            do {
                try await client.addToPlaylist(pid, videoIds: ids)
                pageCache[BrowseTarget(browseId: bid)] = nil
                showToast("Added to \(playlist.title)")
            } catch { showToast(error.localizedDescription) }
        }
    }

    func beginNewPlaylist(with items: [MediaItem] = []) {
        guard requireSignIn() else { return }
        pendingPlaylistItems = items
        showNewPlaylist = true
    }

    func createPlaylist(title: String, description: String, privacy: String) {
        let items = pendingPlaylistItems
        pendingPlaylistItems = []
        Task {
            var ids: [String] = []
            for i in items { ids += await player.tracks(for: i).compactMap(\.videoId) }
            do {
                let pid = try await client.createPlaylist(title: title, description: description, privacy: privacy, videoIds: ids)
                showToast("Created “\(title)”")
                await refreshLibraryPlaylists()
                if let pid { selection = .collection(BrowseTarget(browseId: "VL" + pid), title: title) }
            } catch { showToast(error.localizedDescription) }
        }
    }

    func deletePlaylist(_ playlistId: String, title: String) {
        Task {
            do {
                try await client.deletePlaylist(playlistId)
                showToast("Deleted “\(title)”")
                await refreshLibraryPlaylists()
                selection = .library
            } catch { showToast(error.localizedDescription) }
        }
    }

    func remove(_ item: MediaItem, fromPlaylist playlistId: String, target: BrowseTarget) async -> Bool {
        guard let vid = item.videoId, let set = item.setVideoId else { return false }
        do {
            try await client.removeFromPlaylist(playlistId, videoId: vid, setVideoId: set)
            pageCache[target] = nil
            showToast("Removed “\(item.title)”")
            return true
        } catch {
            showToast(error.localizedDescription)
            return false
        }
    }

    // MARK: - UI helpers

    func showToast(_ message: String) {
        toastTask?.cancel()
        withAnimation(.spring(duration: 0.35)) { toast = Toast(message: message) }
        toastTask = Task {
            try? await Task.sleep(for: .seconds(2.6))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.3)) { toast = nil }
        }
    }

    /// Hides the sidebar while there isn't room for it: narrow windows (e.g.
    /// Split View) or the side panel open on a window under ~1500pt. Acts
    /// only when crossing the threshold, so a sidebar the user re-opens stays.
    private func updateSidebarForSpace() {
        let doesNotFit = windowWidth < 820 || (showInspector && windowWidth < 1500)
        guard doesNotFit != sidebarDidNotFit else { return }
        sidebarDidNotFit = doesNotFit
        if doesNotFit, columnVisibility != .detailOnly {
            sidebarAutoHidden = true
            withAnimation(.spring(duration: 0.35)) { columnVisibility = .detailOnly }
        } else if !doesNotFit, sidebarAutoHidden {
            sidebarAutoHidden = false
            withAnimation(.spring(duration: 0.35)) { columnVisibility = .all }
        }
    }

    func toggleInspector(_ tab: InspectorTab) {
        if showInspector, inspectorTab == tab {
            showInspector = false
        } else {
            inspectorTab = tab
            showInspector = true
        }
    }

    func copyLink(_ item: MediaItem) {
        guard let url = item.shareURL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        showToast("Link copied")
    }
}
