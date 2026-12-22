import AppKit
import SwiftUI
import YTMusicKit

enum Theme {
    static let accent = Color(red: 1.0, green: 0.16, blue: 0.32)
    static let accentSecondary = Color(red: 1.0, green: 0.42, blue: 0.27)
    static let accentGradient = LinearGradient(colors: [accent, accentSecondary], startPoint: .topLeading, endPoint: .bottomTrailing)
    static let pagePadding: CGFloat = 32
    static let playerBarHeight: CGFloat = 76
    /// The two-row player bar used in narrow windows.
    static let playerBarMiniHeight: CGFloat = 92
    /// Bottom padding that keeps page content clear of the floating player
    /// bar. Fixed at the tallest bar so pages don't re-lay out when the bar
    /// changes layout, e.g. halfway through the sidebar sliding in or out.
    static let playerInset: CGFloat = playerBarMiniHeight + 12
    static let cardWidth: CGFloat = 176
}

extension Color {
    init(argb: UInt32) {
        self.init(.sRGB,
                  red: Double((argb >> 16) & 0xFF) / 255,
                  green: Double((argb >> 8) & 0xFF) / 255,
                  blue: Double(argb & 0xFF) / 255,
                  opacity: 1)
    }
}

func formatTime(_ t: Double) -> String {
    guard t.isFinite, t >= 0 else { return "0:00" }
    let s = Int(t.rounded(.down))
    if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) }
    return String(format: "%d:%02d", s / 60, s % 60)
}

func greeting() -> String {
    switch Calendar.current.component(.hour, from: Date()) {
    case 5..<12: return String(localized: "Good morning")
    case 12..<18: return String(localized: "Good afternoon")
    default: return String(localized: "Good evening")
    }
}

extension MediaItem {
    var shareURL: URL? {
        if let v = videoId { return URL(string: "https://music.youtube.com/watch?v=\(v)") }
        if let b = browse?.browseId {
            if b.hasPrefix("VL") { return URL(string: "https://music.youtube.com/playlist?list=\(b.dropFirst(2))") }
            if b.hasPrefix("UC") { return URL(string: "https://music.youtube.com/channel/\(b)") }
            return URL(string: "https://music.youtube.com/browse/\(b)")
        }
        if let p = playlistId { return URL(string: "https://music.youtube.com/playlist?list=\(p)") }
        return nil
    }

    var kindLabel: String {
        switch kind {
        case .song: return String(localized: "Song")
        case .video: return String(localized: "Video")
        case .album: return String(localized: "Album")
        case .single: return String(localized: "Single")
        case .playlist: return String(localized: "Playlist")
        case .artist: return String(localized: "Artist")
        case .profile: return String(localized: "Profile")
        case .podcast: return String(localized: "Podcast")
        case .episode: return String(localized: "Episode")
        default: return ""
        }
    }

    var usesCircularArtwork: Bool { kind == .artist || kind == .profile }
}

extension View {
    /// Reports this view's width rounded down to the nearest breakpoint, for
    /// layouts that adapt to narrow windows. Compare the result only against
    /// those breakpoints (`<` or `>=`). Reporting the exact width would
    /// rebuild the view on every frame of a resize, such as while the sidebar
    /// slides in or out.
    func readWidth(_ width: Binding<CGFloat>, breakpoints: [CGFloat]) -> some View {
        onGeometryChange(for: CGFloat.self) { geo in
            breakpoints.last { $0 <= geo.size.width } ?? 0
        } action: { width.wrappedValue = $0 }
    }
}

// MARK: - Reusable styles

/// Adds a gentle highlight on hover, Spotify-style.
struct HoverHighlight: ViewModifier {
    var cornerRadius: CGFloat = 10
    var opacity: Double = 0.07
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color.primary.opacity(hovering ? opacity : 0))
            )
            .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hovering = h } }
    }
}

extension View {
    func hoverHighlight(cornerRadius: CGFloat = 10, opacity: Double = 0.07) -> some View {
        modifier(HoverHighlight(cornerRadius: cornerRadius, opacity: opacity))
    }
}

extension View {
    /// Makes a card or row that reacts to clicks one element for VoiceOver:
    /// a button, with the buttons inside it as its other actions.
    func actsAsButton(_ action: @escaping () -> Void) -> some View {
        accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, action)
    }
}

/// Circular icon button rendered on Liquid Glass.
struct GlassIconButton: View {
    var systemName: String
    var size: CGFloat = 36
    var iconScale: CGFloat = 0.42
    var tint: Color? = nil
    /// Its tooltip and its name for VoiceOver.
    var help: LocalizedStringKey
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: size * iconScale, weight: .semibold))
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(tint.map { .regular.tint($0).interactive() } ?? .regular.interactive(), in: Circle())
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Solid accent capsule for primary calls to action.
struct AccentCapsuleStyle: ButtonStyle {
    var height: CGFloat = 40
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 20)
            .frame(height: height)
            .background(Theme.accentGradient, in: Capsule())
            .shadow(color: Theme.accent.opacity(configuration.isPressed ? 0.2 : 0.4), radius: 10, y: 4)
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.spring(duration: 0.2), value: configuration.isPressed)
    }
}

/// The big accent play button used on headers and cards.
struct PlayCircleButton: View {
    var size: CGFloat = 56
    var isPlaying = false
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(Theme.accentGradient)
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: size * 0.38, weight: .bold))
                    .foregroundStyle(.white)
                    .offset(x: isPlaying ? 0 : size * 0.03)
                    .contentTransition(.symbolEffect(.replace))
            }
            .frame(width: size, height: size)
            .shadow(color: Theme.accent.opacity(0.45), radius: hovering ? 14 : 8, y: 4)
            .scaleEffect(hovering ? 1.06 : 1)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isPlaying ? "Pause" : "Play")
        .onHover { h in withAnimation(.spring(duration: 0.25)) { hovering = h } }
    }
}

/// Animated "now playing" indicator. A symbol effect is animated by Core
/// Animation, so it doesn't re-render the SwiftUI view graph every frame.
struct EqualizerBars: View {
    @Environment(AppModel.self) private var app
    var animating: Bool
    var color: Color = Theme.accent

    var body: some View {
        EqualizerBarsLayer(animating: animating && app.isWindowVisible, color: NSColor(color))
            .frame(width: 16, height: 14)
            .accessibilityHidden(true)
    }
}

/// A spinning arc. Drawn with Core Animation rather than `ProgressView`,
/// whose system spinner turns light in the dark player bar and disappears on
/// the white play button.
struct LoadingRing: NSViewRepresentable {
    var color: NSColor = .black
    var lineWidth: CGFloat = 2

    func makeNSView(context: Context) -> RingView { RingView() }

    func updateNSView(_ view: RingView, context: Context) {
        view.ring.strokeColor = color.cgColor
        view.ring.lineWidth = lineWidth
        view.needsLayout = true
    }

    final class RingView: NSView {
        let ring = CAShapeLayer()

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            ring.fillColor = nil
            ring.lineCap = .round
            ring.strokeStart = 0
            ring.strokeEnd = 0.72
            layer?.addSublayer(ring)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let inset = ring.lineWidth / 2
            ring.frame = bounds
            ring.path = CGPath(ellipseIn: bounds.insetBy(dx: inset, dy: inset), transform: nil)
            CATransaction.commit()
        }

        // Animations are dropped when the layer leaves the window; restart them.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            ring.removeAnimation(forKey: "spin")
            guard window != nil else { return }
            let a = CABasicAnimation(keyPath: "transform.rotation.z")
            a.fromValue = 0
            a.toValue = -2 * Double.pi
            a.duration = 0.9
            a.repeatCount = .infinity
            ring.add(a, forKey: "spin")
        }
    }
}

/// Bouncing bars driven by Core Animation, so they cost nothing on the main
/// thread. An animated SF Symbol here (`symbolEffect(.variableColor)`) made
/// SwiftUI redraw the surrounding list every frame, and scrolling any list
/// that showed the playing song stalled for seconds at a time.
private struct EqualizerBarsLayer: NSViewRepresentable {
    var animating: Bool
    var color: NSColor

    func makeNSView(context: Context) -> BarsView { BarsView() }

    func updateNSView(_ view: BarsView, context: Context) {
        view.color = color
        view.animating = animating
    }

    final class BarsView: NSView {
        private static let rest: [CGFloat] = [0.45, 0.85, 0.6, 0.35]
        private static let periods: [CFTimeInterval] = [0.47, 0.39, 0.53, 0.43]
        private let bars = (0..<4).map { _ in CALayer() }

        var color: NSColor = .white { didSet { if color != oldValue { applyColor() } } }
        var animating = false { didSet { if animating != oldValue { applyAnimation() } } }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            for bar in bars {
                bar.anchorPoint = CGPoint(x: 0.5, y: 0)
                bar.cornerRadius = 1
                layer?.addSublayer(bar)
            }
            applyColor()
            applyAnimation()
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let width: CGFloat = 2.5
            let gap = (bounds.width - width * CGFloat(bars.count)) / CGFloat(bars.count - 1)
            for (i, bar) in bars.enumerated() {
                bar.bounds = CGRect(x: 0, y: 0, width: width, height: bounds.height)
                bar.position = CGPoint(x: width / 2 + CGFloat(i) * (width + gap), y: 0)
            }
            CATransaction.commit()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            applyColor()
        }

        // Core Animation drops animations from layers that leave the window
        // (e.g. a list row being reused), so restart them when we come back.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyAnimation()
        }

        private func applyColor() {
            var cg = color.cgColor
            effectiveAppearance.performAsCurrentDrawingAppearance { cg = color.cgColor }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for bar in bars { bar.backgroundColor = cg }
            CATransaction.commit()
        }

        private func applyAnimation() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (i, bar) in bars.enumerated() {
                bar.removeAnimation(forKey: "bounce")
                bar.transform = CATransform3DMakeScale(1, Self.rest[i], 1)
                guard animating, window != nil else { continue }
                let a = CABasicAnimation(keyPath: "transform.scale.y")
                a.fromValue = 0.2
                a.toValue = 1.0
                a.duration = Self.periods[i]
                a.autoreverses = true
                a.repeatCount = .infinity
                a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                a.timeOffset = Self.periods[i] * Double(i) * 0.37
                bar.add(a, forKey: "bounce")
            }
            CATransaction.commit()
        }
    }
}

struct SectionHeader: View {
    var title: String
    var strapline: String?
    var artwork: Artwork?
    var onMore: (() -> Void)?

    var body: some View {
        HStack(alignment: .bottom, spacing: 12) {
            if let artwork {
                ArtworkView(artwork: artwork, size: 96, circle: true).frame(width: 40, height: 40)
            }
            VStack(alignment: .leading, spacing: 2) {
                if let strapline, !strapline.isEmpty {
                    Text(strapline.uppercased())
                        .font(.system(size: 11, weight: .semibold))
                        .tracking(0.8)
                        .foregroundStyle(.secondary)
                }
                Text(title)
                    .font(.system(size: 22, weight: .bold))
                    .lineLimit(1)
            }
            Spacer()
            if let onMore {
                Button("Show all", action: onMore)
                    .buttonStyle(.plain)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .hoverHighlight(cornerRadius: 6)
            }
        }
    }
}

struct LoadingView: View {
    var body: some View {
        VStack(spacing: 14) {
            ProgressView().controlSize(.large)
            Text("Loading…").font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 320)
    }
}

struct ErrorView: View {
    var title: LocalizedStringKey = "Couldn’t load this page"
    var message: String?
    var retry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: "wifi.exclamationmark")
        } description: {
            if let message { Text(message) }
        } actions: {
            Button("Try Again", action: retry).buttonStyle(.glassProminent)
        }
        .frame(maxWidth: .infinity, minHeight: 360)
    }
}
