import AppKit
import Observation
import SwiftUI
import WebKit
import YTMusicKit

enum SidebarItem: Hashable {
    case home, explore, library, search
    case collection(BrowseTarget, title: String)

    /// The same playlist is the same item, however much is known about it: a
    /// playlist just created here is known only by its ID.
    private var identity: String {
        switch self {
        case .home: return "home"
        case .explore: return "explore"
        case .library: return "library"
        case .search: return "search"
        case .collection(let target, _): return "collection " + target.browseId
        }
    }

    static func == (a: Self, b: Self) -> Bool { a.identity == b.identity }
    func hash(into hasher: inout Hasher) { hasher.combine(identity) }
}

enum Route: Hashable {
    case browse(BrowseTarget)
}

enum InspectorTab: String, CaseIterable, Identifiable {
    case queue, lyrics, related
    var id: String { rawValue }
    var title: String {
        switch self {
        case .queue: return String(localized: "Up Next")
        case .lyrics: return String(localized: "Lyrics")
        case .related: return String(localized: "Related")
        }
    }
}

enum AppearanceMode: String, CaseIterable, Identifiable {
    case dark, system, light
    var id: String { rawValue }
    var title: String {
        switch self {
        case .dark: return String(localized: "Dark")
        case .system: return String(localized: "System")
        case .light: return String(localized: "Light")
        }
    }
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
        case .turntable: return String(localized: "Turntable")
        case .cassette: return String(localized: "Cassette Player")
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

/// App-wide state: where the user is, what is open, and who is signed in.
/// Playback, the library and loaded pages have models of their own.
@MainActor
@Observable
final class AppModel {
    let auth = AuthManager()
    let client: YTMusicClient
    let engine: PlayerEngine
    let player: PlaybackController
    let pages: PageStore
    let library: LibraryModel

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
    /// The songs a new playlist starts with.
    private(set) var pendingPlaylist = PendingPlaylist()
    var playbackNeedsSignIn = false
    @ObservationIgnored private var visitorResetAttempted = false
    var toast: Toast?
    var nowPlayingStyle: NowPlayingStyle = .turntable {
        didSet { UserDefaults.standard.set(nowPlayingStyle.rawValue, forKey: "nowPlayingStyle") }
    }
    var appearance: AppearanceMode = .dark {
        didSet { UserDefaults.standard.set(appearance.rawValue, forKey: "appearance") }
    }
    var contentLanguage: String { didSet { if contentLanguage != oldValue { applyLocale() } } }
    var contentRegion: String { didSet { if contentRegion != oldValue { applyLocale() } } }

    struct PendingPlaylist {
        var items: [MediaItem] = []
        var continuation: String?
    }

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
        player = PlaybackController(engine: engine, service: client, nowPlaying: NowPlayingCenter(), wake: WakeGuard(),
                                    savesSession: !AuthManager.isEphemeral)
        pages = PageStore(service: client)
        library = LibraryModel(service: client, pages: pages)
        player.onToast = { [weak self] in self?.showToast($0) }
        player.isSignedIn = { [weak self] in self?.auth.isSignedIn ?? false }
        player.onSignInRequired = { [weak self] _ in self?.handleSignInRequired() }
        library.onToast = { [weak self] in self?.showToast($0) }
        library.isSignedIn = { [weak self] in self?.auth.isSignedIn ?? false }
        library.onCreated = { [weak self] in self?.selection = .collection($0, title: $1) }
        library.onDeleted = { [weak self] in self?.leave(browseId: $0) }
        var style = d.string(forKey: "nowPlayingStyle")
        #if LEOTUBE_TOOLS
        style = ProcessInfo.processInfo.environment["LEOTUBE_DEBUG_NOWPLAYING_STYLE"] ?? style
        #endif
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
            pages.startSession()
            await library.refreshPlaylists()
        }
    }

    // MARK: - Lifecycle

    func bootstrap() async {
        let signedIn = await auth.refresh()
        engine.warmUp()
        TurntableArt.prewarm()
        CassetteArt.prewarm()
        #if LEOTUBE_TOOLS
        defer { DebugTour.runIfRequested(self) }
        if DebugTour.start(self) { return }
        #endif
        if signedIn {
            await loadAccount()
        } else if !UserDefaults.standard.bool(forKey: "guestMode") {
            showWelcome = true
        }
    }

    func didSignIn() async {
        showLogin = false
        playbackNeedsSignIn = false
        showWelcome = false
        await auth.refresh()
        await startSession()
        await loadAccount()
        showToast(auth.account.map { String(localized: "Signed in as \($0.name)") } ?? String(localized: "Signed in"))
        if player.problem != nil {
            try? await Task.sleep(for: .seconds(2))
            if player.problem != nil { player.retryCurrent() }
        }
    }

    func signOut() async {
        await auth.signOut()
        await startSession()
        selection = .home
        showToast(String(localized: "Signed out"))
    }

    /// Another account, or none: nothing of the old one may stay.
    private func startSession() async {
        await client.resetVisitor()
        library.reset()
        pages.startSession()
        player.accountChanged()
        engine.reloadPage()
    }

    /// YouTube refused playback for the anonymous session. Start a fresh
    /// visitor session once; if that fails too, ask the user to sign in.
    private func handleSignInRequired() {
        if visitorResetAttempted {
            playbackNeedsSignIn = true
            showToast(String(localized: "Sign in to keep listening — YouTube is asking to verify you"))
            return
        }
        visitorResetAttempted = true
        Task {
            await auth.signOut()
            await client.resetVisitor()
            engine.reloadPage()
            try? await Task.sleep(for: .seconds(3))
            // Unless something else was picked meanwhile.
            if player.problem != nil { player.retryCurrent() }
        }
    }

    func continueAsGuest() {
        UserDefaults.standard.set(true, forKey: "guestMode")
        showWelcome = false
    }

    private func loadAccount() async {
        auth.account = try? await client.accountInfo()
        await library.refreshPlaylists()
    }

    /// Loads what is on screen again.
    func refresh() {
        pages.refresh()
        Task {
            if auth.isSignedIn, auth.account == nil { await loadAccount() } else { await library.refreshPlaylists() }
        }
    }

    // MARK: - Navigation

    func push(_ target: BrowseTarget) {
        if selection == .search, path.isEmpty, submittedQuery.isEmpty { submittedQuery = searchText }
        path.append(.browse(target))
    }

    /// Closes a playlist that was deleted.
    private func leave(browseId: String) {
        path.removeAll { if case .browse(let target) = $0 { target.browseId == browseId } else { false } }
        if case .collection(let target, _)? = selection, target.browseId == browseId { selection = .library }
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
            playPage(b, title: item.title)
        }
    }

    /// Plays an album, playlist or artist known only by its page.
    func playPage(_ target: BrowseTarget, title: String) {
        let pages = pages, service = client
        player.play(source: title) {
            let page = try await pages.page(target)
            guard let watch = page.header?.play ?? page.header?.shuffle ?? page.header?.radio else {
                return QueueStart(items: page.tracks)
            }
            return QueueStart(try await service.next(watch), playing: watch.videoId)
        }
    }

    // MARK: - Queueing

    /// Puts an item in the queue: a song, or all of an album or playlist.
    func playNext(_ item: MediaItem) { withTracks(of: item) { $0.playNext($1) } }
    func addToQueue(_ item: MediaItem) { withTracks(of: item) { $0.addToQueue($1) } }

    private func withTracks(of item: MediaItem, _ action: @escaping (PlaybackController, [MediaItem]) -> Void) {
        let service = client
        enqueue(action) { try await service.tracks(of: item) }
    }

    /// The same for a list of which only part may have been loaded.
    func playNext(_ items: [MediaItem], continuing token: String?) {
        let service = client
        enqueue({ $0.playNext($1) }) { try await service.items(items, continuing: token) }
    }

    func addToQueue(_ items: [MediaItem], continuing token: String?) {
        let service = client
        enqueue({ $0.addToQueue($1) }) { try await service.items(items, continuing: token) }
    }

    private func enqueue(_ action: @escaping (PlaybackController, [MediaItem]) -> Void, _ load: @escaping () async throws -> [MediaItem]) {
        Task {
            do {
                let tracks = try await load()
                if tracks.contains(where: { $0.videoId != nil }) { action(player, tracks) }
                else { showToast(String(localized: "Nothing to play here")) }
            } catch { showToast(error.localizedDescription) }
        }
    }

    func startRadio(_ item: MediaItem) {
        if let vid = item.videoId {
            player.play(target: WatchTarget(videoId: vid, playlistId: "RDAMVM" + vid, params: "wAEB"), source: String(localized: "Radio · \(item.title)"))
        } else if let pid = item.play?.playlistId ?? item.playlistId {
            player.play(target: WatchTarget(playlistId: "RDAMPL" + pid, params: "wAEB"), source: String(localized: "Radio · \(item.title)"))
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

    func beginNewPlaylist(with items: [MediaItem] = [], continuing token: String? = nil) {
        guard requireSignIn() else { return }
        pendingPlaylist = PendingPlaylist(items: items, continuation: token)
        showNewPlaylist = true
    }

    func createPlaylist(title: String, description: String, privacy: String) {
        library.createPlaylist(title: title, description: description, privacy: privacy,
                               items: pendingPlaylist.items, continuing: pendingPlaylist.continuation)
        pendingPlaylist = PendingPlaylist()
    }

    // MARK: - UI helpers

    func showToast(_ message: String) {
        toastTask?.cancel()
        withAnimation(.spring(duration: 0.35)) { toast = Toast(message: message) }
        toastTask = Task {
            AccessibilityNotification.Announcement(message).post()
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
        if let url = item.shareURL { copyLink(url) }
    }

    func copyLink(_ url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        showToast(String(localized: "Link copied"))
    }
}
