import Foundation

/// Why a song can't play.
struct PlaybackProblem: Equatable {
    enum Kind {
        /// YouTube wants a signed-in session; other songs would fail too.
        case signIn
        /// YouTube Music can't be reached; other songs would fail too.
        case network
        /// This song can't be played (removed, blocked in this country…).
        case unplayable
    }
    var kind: Kind
    /// In the content language when it comes from YouTube.
    var message: String

    /// From the player's answer: a status code, which is the same in every
    /// language, and a reason, which isn't.
    init(status: String, reason: String?) {
        kind = status == "LOGIN_REQUIRED" ? .signIn : .unplayable
        message = reason ?? status
    }

    init(_ kind: Kind, _ message: String) {
        self.kind = kind
        self.message = message
    }
}

struct EngineState: Equatable {
    var ready = false
    var time: Double = 0
    var duration: Double = 0
    var paused = true
    var buffering = false
    var videoId: String?
    var isAd = false
    /// The song is on its way to the position it was asked to start at, which
    /// is what `time` says until it gets there.
    var isResuming = false
    var problem: PlaybackProblem?
}

enum EngineEvent {
    case ended, play
    /// A media key / Control Center command delivered through the web page.
    case remote(String, Double?)
}

/// What plays the audio, one song at a time. `PlayerEngine` in the app; tests
/// use one that makes no sound.
@MainActor
protocol PlaybackEngine: AnyObject {
    var onState: ((EngineState) -> Void)? { get set }
    var onEvent: ((EngineEvent) -> Void)? { get set }
    /// Whether LeoTube wants music playing.
    var wantsPlayback: Bool { get }

    /// Plays a song from `time`. `reload` starts over even if the song is
    /// already loaded.
    func load(videoId: String, at time: Double, reload: Bool)
    func play()
    func pause()
    func stop()
    func seek(to seconds: Double)
    func setVolume(_ volume: Double)
    func setNowPlaying(title: String, artist: String, album: String?, artworkURL: URL?)
}

/// What shows the song outside the app and brings commands from there.
@MainActor
protocol NowPlayingReporting: AnyObject {
    func configureCommands(_ player: PlaybackController)
    func claimMediaKeys(_ player: PlaybackController)
    func update(_ player: PlaybackController, onlyTime: Bool)
}
