<p align="center">
  <img src="Resources/AppIcon.png" width="160" alt="LeoTube icon">
</p>

<h1 align="center">LeoTube</h1>

<p align="center">
  A native macOS client for YouTube Music, built with SwiftUI and Liquid Glass.
  <br><br>
  <a href="https://github.com/9tong/leotube/releases/latest"><b>Download</b></a> ·
  <a href="https://github.com/9tong/leotube/actions/workflows/build.yml"><img src="https://github.com/9tong/leotube/actions/workflows/build.yml/badge.svg" alt="Build" valign="middle"></a>
</p>

![Home](docs/screenshots/01-home.png)

## Why another YouTube Music app?

This is an easy time to build something. I tried a lot of the open-source YouTube Music apps for the Mac, and most of them either wrap the website in a window or still feel like the old YouTube Music interface. Others pack in so many features that they get complicated, and in everyday use I kept running into bugs. I wanted to keep everything simple: pure YouTube Music and nothing more, in an app that feels like it belongs on macOS 26 and is as pleasant to use as the best music players. So I made a new one.

LeoTube is native from the ground up. Every screen is built in SwiftUI with Liquid Glass. Signing in uses your own Google account, so your recommendations, library, likes and YouTube Premium benefits all carry over.

## Features

- **Home:** your personal recommendations ("Listen again", "Albums for you", "Mixed for you", Quick picks), with mood filters and a featured card.
- **Explore:** new releases, charts, moods and genres, and podcasts.
- **Library:** playlists, songs, albums, artists, podcasts and history. Liked Music and your playlists are in the sidebar.
- **Search:** suggestions as you type, a top result shown next to matching songs, results grouped by type, and filters.
- **Pages:** album and playlist pages tinted with the artwork's colours, and artist pages with a parallax banner.
- **Player:** a floating Liquid Glass player bar, a queue pop-up, lyrics, related tracks, and a full-screen Now Playing view that plays your music on a turntable or a portable cassette player, where every album is a tape (View › Now Playing Style). Shuffle, repeat, radio and autoplay are included.
- **Your account:** like songs, save albums and playlists, follow artists, and create or edit playlists.
- **Mac integration:** media keys, Control Center Now Playing, Space to play/pause, keyboard shortcuts, VoiceOver, and your queue is restored on relaunch.
- **Languages:** English and Simplified Chinese, following your Mac. Settings has the language and region of YouTube Music's own titles and recommendations.

## Install

1. Download the latest `LeoTube-x.y.z.dmg` from [Releases](https://github.com/9tong/leotube/releases/latest).
2. Open it and drag **LeoTube** into **Applications**.

> [!NOTE]
> **Heads up:** LeoTube needs macOS 26 (Tahoe) or later. It isn't notarized because I don't have a paid Apple Developer account, so macOS blocks the first launch. To open it, go to **System Settings › Privacy & Security** and click **Open Anyway**, or run:
>
> ```bash
> xattr -dr com.apple.quarantine /Applications/LeoTube.app
> ```

## Build from source

You only need Xcode or the Command Line Tools with the macOS 26 SDK. The app builds with Swift Package Manager. Without Xcode, the build skips the app's accent color, so the sidebar uses the system's blue.

```bash
scripts/build-app.sh          # release build → build/LeoTube.app
open build/LeoTube.app
scripts/make-dmg.sh           # → build/LeoTube-<version>.dmg
```

`scripts/build-app.sh debug` makes a debug build. The version number comes from `CFBundleShortVersionString` in `Resources/Info.plist`.

```bash
swift test                    # queue, page loading, parser and player tests; no network or account needed
scripts/check-strings.sh      # every string has a translation
```

To add a language, copy `Resources/zh-Hans.lproj`, translate it, and add it to `CFBundleLocalizations` in `Resources/Info.plist`.

Every push to `main` runs the tests and builds the DMG on GitHub Actions, and you can download it from that run's artifacts. Pushing a `v*` tag publishes a GitHub Release with the DMG attached.

### App icon

| File | Purpose |
|---|---|
| `Resources/AppIcon.icon` | The icon, a red aluminium volume knob, in [Icon Composer](https://developer.apple.com/icon-composer/)'s format, so it follows the dark, clear and tinted looks. The build compiles it into the app. |
| `Resources/AppIcon.png` | Its default look on the macOS icon grid, for this page and the disk image. |
| `Resources/AppIcon.icns` | Generated from `AppIcon.png` during the build. |

`scripts/render-icon.swift` renders the knob with a small path tracer. After changing it, or anything in `AppIcon.icon`, run:

```bash
swiftc -O scripts/render-icon.swift -o /tmp/render-icon && /tmp/render-icon Resources/AppIcon.icon/Assets
swift scripts/prepare-icon.swift Resources/AppIcon.icon Resources/AppIcon.png
```

## How it works

| Layer | What it does |
|---|---|
| `Sources/YTMusicKit` | Client and parsers for YouTube Music's internal API (InnerTube, the `WEB_REMIX` client). Every card or row becomes a `MediaItem` and every section a `Shelf`, so Home, Explore, artists, moods, library and search all share one set of views. |
| `PlayerEngine` | A hidden `WKWebView` running the official YouTube Music web player, controlled through a small JavaScript bridge. YouTube handles stream signing, quality and Premium (no ads), and the native app owns the queue. It reloads the page if it crashes, and tells a network problem or a sign-in request from a song that can't be played. |
| `PlayQueue` | The songs in order, and which one is on. Every place in the queue has its own identity, so the same song can be in it twice. |
| `PlaybackController` | Plays the queue: shuffle and repeat, radio continuation, autoplay, lyrics, likes and session restore. Now Playing and media keys go through `NowPlayingCenter`. |
| `PageStore`, `PageLoader` | Loaded pages, kept for 10 minutes or until the account, the language or the library changes, and loading more as you scroll. |
| `LibraryModel` | Your playlists, and saving, subscribing and editing. |
| `AuthManager` | You sign in on Google's own sign-in page. The cookies stay in macOS's WebKit storage on your Mac, which the player also uses, and API calls are signed with `SAPISIDHASH`. |

## Developer tools

`LEOTUBE_DEBUG`, `LEOTUBE_EPHEMERAL` and `LEOTUBE_DEBUG_MUTE` work in every build. The other variables need a debug build (`scripts/build-app.sh debug`).

| Tool | What it does |
|---|---|
| `swift run ytm-probe [home\|explore\|search <q>\|browse <id>\|next <videoId>]` | Runs the parsers against the live API. |
| `LEOTUBE_DEBUG=1` | Logs the player engine's state. |
| `LEOTUBE_DEBUG_TOUR=<dir>` | Walks through the main screens and saves a real window capture of each, Liquid Glass included. If you're signed in, it runs a real search on your account unless you also set `LEOTUBE_EPHEMERAL`. |
| `LEOTUBE_DEBUG_TOUR_SIZE=<w>x<h>` | Window size for the tour, e.g. `730x900` to check Split View layouts. |
| `LEOTUBE_EPHEMERAL=1` | Uses a throwaway signed-out session, so development runs never touch your real account. |
| `LEOTUBE_DEBUG_PLAY=<videoId>` | Starts playback at launch. Add `LEOTUBE_DEBUG_SEEK=<seconds>` to jump near the end once any ad has finished, and `LEOTUBE_DEBUG_MUTE=1` to keep it silent (this also works without `LEOTUBE_DEBUG_PLAY`, e.g. when testing media keys on a restored queue). |
| `LEOTUBE_DEBUG_START_SHOTS=<dir>` | With `LEOTUBE_DEBUG_PLAY`, saves a capture of the window every half second for the first 6 seconds and logs the player's state, to check what the player shows while a song starts. `LEOTUBE_DEBUG_TOUR_SIZE` sets the window size. |
| `LEOTUBE_DEBUG_NOWPLAYING=<dir>` | Captures the Now Playing page at several window sizes without playing anything (`LEOTUBE_DEBUG_NOWPLAYING_PANEL=queue` or `=library` opens a panel, `LEOTUBE_DEBUG_NOWPLAYING_STYLE=cassette` or `=turntable` picks the player for this run). With `LEOTUBE_DEBUG_PLAY`, plays a song instead and captures the turntable starting, seeking, pausing, resuming and changing records, logging `[turntable]` lines with the arm and platter angles. |
| `LEOTUBE_DEBUG_TURNTABLE=<dir>` | Captures the turntable at rest, putting the arm on the record, seeking, changing records and stopping, logging `[turntable]` lines with the arm's angle, its picture and the platter's turn. The turntable is told a song is playing; nothing plays. |
| `LEOTUBE_DEBUG_CASSETTE=<dir>` | Captures the cassette player shut, opening, changing tapes and shutting again, with a key held down and the volume moved, logging `[cassette]` lines with the lid's angle and the tape's place. Nothing plays. |
| `LEOTUBE_DEBUG_WAKETEST=1` | Loads a queue without playing it, then sends the "play" that WebKit gives the web page's media session when the Mac wakes, as if the Mac had just woken, and the same from the system's media controls. It logs `[wake]` lines: the song must stay paused (`playing=0 held=1`), and later the same commands must reach `resume()` again (`[wake] resume() reached`, which only logs). It then sends macOS's "will sleep" and "did wake" notices, as when a dark wake turns into a full wake: the page's play must be held at `dark-wake` and `full-wake` and get through after. Nothing plays. |
| `LEOTUBE_DEBUG_HOLDTEST=1` | With `LEOTUBE_DEBUG_PLAY`, pauses the song and then has the hidden web page try to start playback by itself (playing the video, reloading the page, opening another video), as it did after the Mac woke from sleep. It logs `[hold]` lines: the song must stay paused through each step, then resume. |
| `LEOTUBE_DEBUG_OPEN_QUEUE=1` | With `LEOTUBE_DEBUG_PLAY`, opens the queue pop-up. Add `LEOTUBE_DEBUG_SCROLLTEST=1` to time scrolling it while playing and then while paused, `LEOTUBE_DEBUG_QUEUE_AT=<index>` to start from a later song so a Played section shows, and `LEOTUBE_DEBUG_QUEUE_SHOT=<file.png>` to save a capture of the pop-up before the scroll test. The scroll test reports the top (Played and Now Playing) and bottom (Up Next) of the list separately. |
| `LEOTUBE_DEBUG_SIDEBARTEST=1` | Hides and shows the sidebar eight times and logs the frames dropped during each slide. `LEOTUBE_DEBUG_SIDEBAR_PAGE` opens a page first (`explore`, `library`, `search` or a browse ID such as an album's), `LEOTUBE_DEBUG_TOUR_SIZE` sets the window size, and `LEOTUBE_DEBUG_SIDEBAR_SHOT=<file.png>` saves a capture. The window comes to the front during the test. Add `LEOTUBE_DEBUG_ACTIVATE=1` to capture it as the active window, which the sidebar's colors depend on; launch with `open -n --env …`, because macOS won't activate a copy started from a shell. |
| `LEOTUBE_DEBUG_NO_EARLY_END=1` | Lets songs play to their real end, to test how LeoTube handles the web player's own autoplay. |

## Notes

- If you're not signed in, YouTube may show "Sign in to confirm you're not a bot" and refuse to play. LeoTube retries once with a fresh anonymous session, then asks you to sign in.
- Your account stays on your Mac. LeoTube talks only to Google and YouTube, and has no server of its own.

## Thanks

LeoTube stands on the shoulders of these projects. Thank you to their authors and contributors:

- [Kaset](https://github.com/sozercan/kaset) by @sozercan, a native SwiftUI YouTube Music client for macOS. It shows how good a native client can feel.
- [YT Music](https://github.com/steve228uk/YouTube-Music) by @steve228uk, the original Mac wrapper for YouTube Music, with media keys and Now Playing.
- [ytmusicapi](https://github.com/sigma67/ytmusicapi) by @sigma67, the definitive unofficial YouTube Music API. Its documentation of the InnerTube format and the `SAPISIDHASH` authentication was invaluable.
- [YouTube Music Desktop](https://github.com/th-ch/youtube-music) by @th-ch, the popular cross-platform desktop app with plugins.
- [YTubic](https://github.com/NUber-dev/YTubic) by @NUber-dev, a fast, native-feeling YouTube Music desktop client.

## License

LeoTube is released under the [MIT License](LICENSE).

LeoTube is not affiliated with, endorsed by, or connected to Google or YouTube. YouTube Music is a trademark of Google LLC.
