import AppKit
import SwiftUI
import WebKit

@main
struct LeoTubeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var app = AppModel()

    var body: some Scene {
        Window("LeoTube", id: "main") {
            RootView()
                .environment(app)
                .task {
                    delegate.app = app
                    await app.bootstrap()
                }
        }
        .defaultSize(width: 1480, height: 920)
        .windowToolbarStyle(.unified)
        .commands { PlaybackCommands(app: app) }

        Settings {
            SettingsView()
                .environment(app)
                .preferredColorScheme(app.appearance.colorScheme)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var app: AppModel?
    private var keyMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) == true } ? nil : event
        }
    }

    /// True if the key press was used here.
    @MainActor private func handle(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        // ⌘ and an arrow moves the cursor in text; the menu would take it to
        // change songs or the volume.
        if modifiers == .command, (123...126).contains(event.keyCode), let text = event.window?.firstResponder as? NSText {
            text.keyDown(with: event)
            return true
        }
        guard event.keyCode == 49, modifiers.isEmpty, let app, Self.spaceControlsPlayback(in: event.window, mainWindow: app.mainWindow) else {
            return false
        }
        if !event.isARepeat { app.player.togglePlayPause() }
        return true
    }

    /// Space plays and pauses in the main window and its pop-ups, except where
    /// it types, scrolls a web page (signing in), or presses a button chosen
    /// with the keyboard.
    @MainActor static func spaceControlsPlayback(in window: NSWindow?, mainWindow: NSWindow?) -> Bool {
        guard let window, let mainWindow, window === mainWindow || window.parent === mainWindow,
              !window.isSheet, mainWindow.attachedSheet == nil else { return false }
        guard let responder = window.firstResponder, responder !== window else { return true }
        if responder is NSText { return false }
        var view = responder as? NSView
        while let v = view {
            if v is WKWebView { return false }
            view = v.superview
        }
        return !NSApp.isFullKeyboardAccessEnabled || responder is NSTableView
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { app?.player.saveSession() }
    }
}

struct PlaybackCommands: Commands {
    let app: AppModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Playlist…") { app.beginNewPlaylist() }
                .keyboardShortcut("n")
        }
        CommandMenu("Controls") {
            Button(app.player.isPlaying ? "Pause" : "Play") { app.player.togglePlayPause() }
            Button("Next") { app.player.next() }
                .keyboardShortcut(.rightArrow, modifiers: .command)
            Button("Previous") { app.player.previous() }
                .keyboardShortcut(.leftArrow, modifiers: .command)
            Divider()
            Button("Skip Forward 10s") { app.player.skip(by: 10) }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            Button("Skip Back 10s") { app.player.skip(by: -10) }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            Divider()
            Button("Volume Up") { app.player.volume = min(1, app.player.volume + 0.1) }
                .keyboardShortcut(.upArrow, modifiers: .command)
            Button("Volume Down") { app.player.volume = max(0, app.player.volume - 0.1) }
                .keyboardShortcut(.downArrow, modifiers: .command)
            Divider()
            Toggle("Shuffle", isOn: Binding(get: { app.player.shuffle }, set: { _ in app.player.toggleShuffle() }))
                .keyboardShortcut("s", modifiers: [.command, .option])
            Button("Repeat: \(app.player.repeatMode.title)") { app.player.repeatMode = app.player.repeatMode.next }
                .keyboardShortcut("r", modifiers: [.command, .option])
            Divider()
            Button("Like Current Song") { if let c = app.player.current { app.player.toggleLike(c) } }
                .keyboardShortcut("l", modifiers: [.command, .shift])
        }
        CommandGroup(after: .sidebar) {
            Button("Home") { app.selection = .home }.keyboardShortcut("1")
            Button("Explore") { app.selection = .explore }.keyboardShortcut("2")
            Button("Library") { app.selection = .library }.keyboardShortcut("3")
            Button("Search") { app.selection = .search }.keyboardShortcut("f")
            Button("Refresh") { app.refresh() }.keyboardShortcut("r")
            Divider()
            Button("Show Queue") { app.showQueuePopover.toggle() }.keyboardShortcut("u", modifiers: [.command, .option])
            Button("Show Lyrics") { app.toggleInspector(.lyrics) }.keyboardShortcut("l", modifiers: [.command, .option])
            Button(app.showNowPlaying ? "Close Now Playing" : "Now Playing") {
                withAnimation(.spring(duration: 0.5)) { app.showNowPlaying.toggle() }
            }
            .keyboardShortcut("p", modifiers: [.command, .shift])
            Picker("Now Playing Style", selection: Binding(get: { app.nowPlayingStyle }, set: { app.nowPlayingStyle = $0 })) {
                ForEach(NowPlayingStyle.allCases) { Label($0.title, systemImage: $0.symbol).tag($0) }
            }
            Divider()
        }
    }
}
