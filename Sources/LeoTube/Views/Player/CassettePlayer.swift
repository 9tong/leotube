import AppKit
import SwiftUI
import YTMusicKit

/// A portable cassette player that follows playback. Every album is a tape: its
/// reels turn while music plays, a song's place on the album is its place on
/// the tape, and changing albums opens the lid and changes the tape. The keys
/// and the volume slider work.
struct CassettePlayer: View {
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Insert the first tape instead of showing it already in the player.
    var insertsFirstTape = false
    /// The lid was opened (true) or closed with the eject button.
    var onEject: (Bool) -> Void = { _ in }

    static let aspectRatio = CassetteGeometry.size.width / CassetteGeometry.size.height

    var body: some View {
        let p = app.player
        let tape = Tape(queue: p.queue.entries, index: p.index, duration: p.duration)
        CassetteRepresentable(
            state: CassetteState(
                trackID: p.current.map { $0.videoId ?? $0.id },
                tapeID: tape?.id,
                title: tape?.title ?? "",
                artist: tape?.artist ?? "",
                artworkURL: p.current?.artwork.url(size: 544),
                nextArtworkURL: p.queue.next?.item.artwork.url(size: 544),
                order: p.index,
                isPlaying: p.isPlaying,
                isBuffering: p.isBuffering,
                isAd: p.isAd,
                time: p.timeAnchor.time,
                date: p.timeAnchor.date,
                duration: p.duration,
                tapeStart: tape?.start ?? 0,
                tapeLength: tape?.length ?? 0,
                volume: p.volume,
                isVisible: app.isWindowVisible,
                reduceMotion: reduceMotion),
            insertsFirstTape: insertsFirstTape,
            perform: perform)
            .aspectRatio(Self.aspectRatio, contentMode: .fit)
            .accessibilityHidden(true) // the controls below do the same
    }

    private func perform(_ action: CassetteAction) {
        let p = app.player
        switch action {
        case .play: if !p.isPlaying { p.resume() }
        case .stop: if p.isPlaying { p.pause() }
        case .previous: p.previous()
        case .next: p.next()
        case .wind(let seconds): p.skip(by: seconds)
        case .volume(let v): p.volume = v
        case .eject(let open):
            if open, p.isPlaying { p.pause() }
            onEject(open)
        }
    }

    /// The run of neighbouring songs from one album around the current one.
    private struct Tape {
        var id: String, title: String, artist: String
        var start: Double, length: Double

        init?(queue: [PlayQueue.Entry], index: Int, duration: Double) {
            guard queue.indices.contains(index) else { return nil }
            let item = queue[index].item
            let key = Self.key(item)
            (id, title, artist) = (key, item.album?.name ?? item.title, item.artistLine)
            var lo = index, hi = index
            while lo > 0, Self.key(queue[lo - 1].item) == key { lo -= 1 }
            while hi + 1 < queue.count, Self.key(queue[hi + 1].item) == key { hi += 1 }
            let seconds = { (i: Int) in i == index && duration > 0 ? duration : queue[i].item.durationSeconds ?? 210 }
            start = (lo..<index).reduce(0) { $0 + seconds($1) }
            length = (lo...hi).reduce(0) { $0 + seconds($1) }
        }

        private static func key(_ item: MediaItem) -> String {
            if let album = item.album { return "album:" + (album.browseId ?? "\(album.name)|\(item.artistLine)") }
            return "art:" + (item.artwork.url(size: 60)?.absoluteString ?? item.videoId ?? item.id)
        }
    }
}

enum CassetteAction {
    case play, stop, previous, next
    case wind(Double)
    case volume(Double)
    case eject(Bool)
}

struct CassetteState {
    var trackID: String?
    var tapeID: String?
    var title = "", artist = ""
    var artworkURL: URL?
    var nextArtworkURL: URL?
    /// Position in the queue; tells a step back from a step forward.
    var order = -1
    var isPlaying = false
    var isBuffering = false
    var isAd = false
    var time: Double = 0
    var date = Date.distantPast
    var duration: Double = 0
    /// Where the song starts on the tape, and the tape's length, in seconds.
    var tapeStart: Double = 0
    var tapeLength: Double = 0
    var volume: Double = 1
    var isVisible = true
    var reduceMotion = false

    func position(at now: Date) -> Double {
        let t = isPlaying && !isBuffering && !isAd ? time + now.timeIntervalSince(date) : time
        return duration > 0 ? min(max(t, 0), duration) : max(t, 0)
    }

    /// How much of the tape has been played, 0...1.
    func tapePosition(at now: Date) -> Double {
        tapeLength > 0 ? min(max((tapeStart + position(at: now)) / tapeLength, 0), 1) : 0
    }
}

private struct CassetteRepresentable: NSViewRepresentable {
    var state: CassetteState
    var insertsFirstTape: Bool
    var perform: (CassetteAction) -> Void

    func makeNSView(context: Context) -> CassetteNSView {
        let view = CassetteNSView()
        view.insertsFirstTape = insertsFirstTape
        return view
    }

    func updateNSView(_ view: CassetteNSView, context: Context) {
        view.perform = perform
        view.apply(state)
    }
}

/// Like the turntable, all the motion is Core Animation on prerendered bitmaps.
/// What stays put is one picture of the stage; the lid and the tape are planes
/// in 3D, seen through the same camera as the rendered player.
final class CassetteNSView: NSView {
    private typealias G = CassetteGeometry
    private typealias A = CassetteArt

    var perform: (CassetteAction) -> Void = { _ in }
    var insertsFirstTape = false
    /// Lets the animation harness draw the layers without a window.
    var isDetached = false

    /// The player as rendered, then its face, its controls, and the space the
    /// lid and tapes move in, drawn in that order. Separate, or Core Animation
    /// would sort the tape behind the player.
    private let stage = CALayer()
    private let face = CALayer()
    private let controls = CALayer()
    private let space = CALayer()
    private let led = CALayer()
    private let eject = CALayer()
    private let knob = CALayer()
    private var keys: [CALayer] = []
    private let lidShadow = CALayer()
    private let lid = CATransformLayer()
    private let lidShade = CALayer()
    /// The lid's edges: down in the player while it's shut.
    private var lidEdges: [CALayer] = []
    private let sheen = CALayer()
    /// The slot behind the lid that holds the tape.
    private let pocket = CATransformLayer()
    private let reels = Reels()
    private var cassette: Cassette?

    private var state = CassetteState()
    private var tapeID: String?
    private var tapeTrack: String?
    private var tapeOrder = -1
    private var lidOpen = false
    private var ejected = false
    /// When the lid's and the tape's current movements end.
    private var lidSettles: CFTimeInterval = 0
    private var tapeSettles: CFTimeInterval = 0
    /// -1 or 1 while rewind or fast forward is held down.
    private var winding = 0
    private var goal: Goal?
    private var choreography: Task<Void, Never>?
    private var pressed: Control?
    private var holdTimer: Timer?
    private var held = false
    private var flashes: [Control: Task<Void, Never>] = [:]

    private struct Goal: Equatable {
        var tape: String?
        var running: Bool
        var playing: Bool
        var active: Bool
        var ejected: Bool
        var winding: Int
    }

    private enum Control: Int { case play, stop, rewind, forward, eject, volume }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        build()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // MARK: - Layers

    private func build() {
        func image(_ l: CALayer, _ cg: CGImage, _ size: CGSize, at p: CGPoint) {
            l.contents = cg
            l.bounds.size = size
            l.position = p
            l.minificationFilter = .trilinear
        }
        func middle(_ r: CGRect) -> CGPoint { CGPoint(x: r.midX, y: r.midY) }
        for l in [stage, face, controls, space] {
            l.bounds.size = G.size
            l.isGeometryFlipped = true
            layer?.addSublayer(l)
        }
        for l in [face, space] { l.sublayerTransform = G.camera }

        let body = CALayer()
        image(body, A.body, A.bodyFrame.size, at: middle(A.bodyFrame))
        stage.addSublayer(body)

        led.bounds.size = CGSize(width: 12, height: 12)
        led.cornerRadius = 6
        led.position = G.led
        led.zPosition = 1.5
        led.backgroundColor = NSColor(Theme.accent).cgColor
        led.shadowColor = NSColor(Theme.accent).cgColor
        led.shadowRadius = 7
        led.shadowOffset = .zero
        led.shadowOpacity = 0
        led.opacity = 0.3
        face.addSublayer(led)

        image(eject, A.eject, G.ejectFrame.size, at: middle(G.ejectFrame))
        controls.addSublayer(eject)
        image(knob, A.knob, G.knobFrame.size, at: knobPosition(state.volume))
        controls.addSublayer(knob)
        for i in 0..<4 {
            let key = CALayer(), frame = G.keyFrame(i)
            image(key, A.keys[i], frame.size, at: middle(frame))
            keys.append(key)
            controls.addSublayer(key)
        }

        image(lidShadow, A.lidShadow, A.lidShadowSize, at: CGPoint(x: G.lidFrame.midX, y: G.lidFrame.midY))
        lidShadow.opacity = 0
        let clip = CALayer()
        clip.frame = CGRect(x: 268, y: 30, width: 464, height: 700)
        clip.cornerRadius = 30
        clip.masksToBounds = true
        clip.bounds.origin = clip.frame.origin
        clip.addSublayer(lidShadow)
        face.addSublayer(clip)

        lid.bounds.size = A.lidFrame.size
        lid.anchorPoint = CGPoint(x: (G.hingeX - A.lidFrame.minX) / A.lidFrame.width, y: 0.5)
        lid.position = CGPoint(x: G.hingeX, y: A.lidFrame.midY)
        space.addSublayer(lid)
        let o = A.lidFrame.origin
        func inLid(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x - o.x, y: p.y - o.y) }

        pocket.bounds.size = .zero
        pocket.position = inLid(G.tape)
        pocket.zPosition = -G.tapeDepth
        pocket.transform = CATransform3DMakeScale(G.tapeScale, G.tapeScale, G.tapeScale)
        lid.addSublayer(pocket)

        let glass = CALayer()
        glass.frame = A.glassFrame.offsetBy(dx: -o.x, dy: -o.y)
        glass.cornerRadius = A.glassCornerRadius
        glass.masksToBounds = true
        glass.backgroundColor = CGColor(gray: 0, alpha: 0.2) // smoked
        glass.zPosition = -1
        image(sheen, A.sheen, A.sheenSize, at: Self.sheenPosition(open: false))
        glass.addSublayer(sheen)
        lid.addSublayer(glass)

        // Its free edge and its near edge, turned down from its top.
        let edge = CALayer()
        image(edge, A.lidEdge, CGSize(width: 15, height: 540), at: inLid(CGPoint(x: G.lidFrame.maxX - 0.5, y: G.lidFrame.midY)))
        edge.anchorPoint = CGPoint(x: 0, y: 0.5)
        edge.transform = CATransform3DMakeRotation(.pi / 2, 0, 1, 0)
        let near = CALayer()
        image(near, A.lidNearEdge, CGSize(width: 15, height: 372), at: inLid(CGPoint(x: G.lidFrame.midX, y: G.lidFrame.maxY - 0.5)))
        near.anchorPoint = CGPoint(x: 0, y: 0.5)
        near.transform = CATransform3DConcat(CATransform3DMakeRotation(.pi / 2, 0, 0, 1), CATransform3DMakeRotation(-.pi / 2, 1, 0, 0))
        for l in [edge, near] {
            l.opacity = 0
            lid.addSublayer(l)
            lidEdges.append(l)
        }

        let front = CALayer()
        image(front, A.lid, A.lidFrame.size, at: CGPoint(x: A.lidFrame.width / 2, y: A.lidFrame.height / 2))
        lid.addSublayer(front)
        image(lidShade, A.lidShade, A.lidFrame.size, at: front.position)
        lidShade.zPosition = 0.5
        lidShade.opacity = 0
        lid.addSublayer(lidShade)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for l in [stage, face, controls, space] {
            l.position = CGPoint(x: bounds.midX, y: bounds.midY)
            l.transform = CATransform3DMakeScale(fit, fit, 1)
        }
        CATransaction.commit()
        removeAllToolTips()
        for (control, rect) in hitAreas {
            addToolTip(viewRect(rect), owner: Self.help[control]! as NSString, userData: nil)
        }
    }

    private var fit: CGFloat { max(min(bounds.width / G.size.width, bounds.height / G.size.height), 0.001) }

    // Core Animation drops animations from layers that leave the window.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            choreography?.cancel()
            endPress()
            goal = nil
        } else {
            apply(state)
        }
    }

    // MARK: - State

    func apply(_ new: CassetteState) {
        let old = state
        state = new
        guard window != nil || isDetached else { return }
        prefetch(new.nextArtworkURL)
        if old.volume != new.volume || knob.position != knobPosition(new.volume) { moveKnob() }

        if tapeID == nil, let id = new.tapeID, !insertsFirstTape {
            // The first tape is simply there.
            install(id)
        } else if new.tapeID != tapeID, new.trackID == tapeTrack {
            // The same song: its album became known, so it's still the same tape.
            tapeID = new.tapeID
            cassette?.print(title: new.title, artist: new.artist, artworkURL: new.artworkURL)
        } else if new.tapeID == tapeID {
            tapeTrack = new.trackID
            tapeOrder = new.order
            cassette?.print(title: new.title, artist: new.artist, artworkURL: new.artworkURL)
        }

        // Putting music on closes the lid.
        if ejected, (new.isPlaying && !old.isPlaying) || (new.isPlaying && new.tapeID != old.tapeID) { ejected = false }
        refresh(moved: abs(old.position(at: .now) - new.position(at: .now)) > 3 || old.tapeStart != new.tapeStart
                    || abs(old.tapeLength - new.tapeLength) > 1 || old.date != new.date)
    }

    private func refresh(moved: Bool = false) {
        // A short rebuffer in the middle of a song doesn't stop the reels.
        let wasRunning = goal?.running == true && goal?.tape == state.tapeID
        let running = state.isPlaying && !state.isAd && state.duration > 0 && (!state.isBuffering || wasRunning)
        let next = Goal(tape: state.tapeID, running: running, playing: state.isPlaying, active: state.isVisible, ejected: ejected, winding: winding)
        if next != goal {
            let wasActive = goal?.active ?? true
            goal = next
            choreograph(snap: next.active != wasActive)
        } else if moved, choreography == nil {
            roll()
        }
    }

    private func prefetch(_ url: URL?) {
        guard let url, ImagePipeline.shared.cached(url) == nil else { return }
        Task { _ = await ImagePipeline.shared.image(for: url) }
    }

    /// Brings the player to the current goal, one physical step at a time.
    /// Every step starts from where things are on screen, so a newer call can
    /// take over at any point without a jump.
    private func choreograph(snap: Bool = false) {
        choreography?.cancel()
        guard let goal else { return }
        guard goal.active else {
            // Nobody can see it: stop spending energy.
            reels.freeze()
            choreography = nil
            return
        }
        setLED(goal.playing)
        setKey(.play, down: goal.playing && !goal.ejected && goal.winding == 0)
        choreography = Task { @MainActor [weak self] in
            func pause(_ s: Double) async -> Bool {
                if s > 0 { try? await Task.sleep(for: .seconds(s)) }
                return !Task.isCancelled
            }
            func wait(until t: CFTimeInterval) async -> Bool { await pause(t - CACurrentMediaTime()) }
            guard let self else { return }

            let swaps = goal.tape != self.tapeID && goal.tape != nil
            if self.state.reduceMotion {
                if swaps, let id = goal.tape { self.crossfade(to: id) }
                if self.lidOpen != goal.ejected { self.setLid(open: goal.ejected) }
            } else {
                if swaps || goal.ejected, !self.lidOpen {
                    self.reels.run(to: nil, rate: 0, remaining: 0, quick: snap)
                    guard await pause(0.16) else { return }
                    if swaps { self.flash(.eject) }
                    guard await pause(0.1) else { return }
                    self.setLid(open: true)
                    guard await pause(0.34) else { return }
                }
                if swaps, let id = goal.tape {
                    self.reels.freeze()
                    self.swap(to: id)
                } else if goal.ejected {
                    self.cassette?.slide(to: CGPoint(x: 74, y: 0), duration: 0.45)
                }
                guard await wait(until: self.tapeSettles) else { return }
                if !goal.ejected, self.lidOpen {
                    guard await wait(until: self.lidSettles) else { return }
                    self.cassette?.slide(to: .zero, duration: 0.3)
                    guard await pause(0.06) else { return }
                    self.setLid(open: false)
                }
                if !goal.ejected, goal.running || goal.winding != 0 { guard await wait(until: self.lidSettles) else { return } }
            }
            self.choreography = nil
            self.roll(snap: snap)
        }
    }

    /// Turns the reels, or stops them, for the current goal.
    private func roll(snap: Bool = false) {
        guard let goal, goal.active, !goal.ejected, !state.reduceMotion else {
            reels.run(to: state.tapePosition(at: .now), rate: 0, remaining: 0, quick: snap)
            return
        }
        let p = state.tapePosition(at: .now)
        if goal.winding != 0 {
            reels.wind(goal.winding, from: p)
            return
        }
        // A different place on the tape: wind to it first.
        let seconds = (p - reels.position) * state.tapeLength
        if !snap, abs(seconds) > 3, abs(p - reels.position) > 0.002 { flash(seconds > 0 ? .forward : .rewind, for: 0.5) }
        let moving = goal.running && !state.isBuffering && state.tapeLength > 0
        reels.run(to: p, rate: goal.running && state.tapeLength > 0 ? 1 / state.tapeLength : 0,
                  remaining: moving ? max(state.duration - state.position(at: .now), 0) + 6 : 60,
                  quick: snap, winds: !snap && abs(seconds) > 3)
    }

    // MARK: - Lid and tape

    private static func sheenPosition(open: Bool) -> CGPoint { open ? CGPoint(x: 330, y: 250) : CGPoint(x: 250, y: 300) }

    private func setLid(open: Bool) {
        guard open != lidOpen else { return }
        lidOpen = open
        let now = CACurrentMediaTime()
        let from = ((lid.presentation() ?? lid).value(forKeyPath: "transform.rotation.y") as? NSNumber)?.doubleValue ?? 0
        let to = open ? -Double(G.openAngle) : 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        lid.transform = CATransform3DMakeRotation(CGFloat(to), 0, 1, 0)
        let duration: Double
        if open {
            // Sprung: it pops open and swings a little.
            let a = CASpringAnimation(keyPath: "transform.rotation.y")
            a.mass = 1; a.stiffness = 110; a.damping = 11.5
            a.fromValue = from; a.toValue = to
            a.duration = a.settlingDuration
            lid.add(a, forKey: "swing")
            duration = 0.5
        } else {
            // Pushed shut, with a small bounce at the latch.
            let a = CAKeyframeAnimation(keyPath: "transform.rotation.y")
            a.values = [from, 0, -0.035, 0]
            a.keyTimes = [0, 0.66, 0.82, 1]
            a.timingFunctions = [CAMediaTimingFunction(controlPoints: 0.5, 0, 0.9, 0.6), CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeIn)]
            a.duration = 0.54
            lid.add(a, forKey: "swing")
            duration = 0.54
        }
        CATransaction.commit()
        lidSettles = now + duration
        CATransaction.begin()
        CATransaction.setAnimationDuration(open ? 0.5 : 0.38)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: open ? .easeOut : .easeIn))
        lidShade.opacity = open ? 0.12 : 0
        lidShadow.opacity = open ? 0.6 : 0
        lidShadow.position = CGPoint(x: G.lidFrame.midX + (open ? 30 : 0), y: G.lidFrame.midY + (open ? 14 : 0))
        sheen.position = Self.sheenPosition(open: open)
        CATransaction.commit()
        // The edges go down into the player as it shuts.
        showEdges(open, duration: open ? 0.12 : 0.2, delay: open ? 0 : duration - 0.24)
    }

    private func showEdges(_ shown: Bool, duration: Double, delay: Double = 0) {
        let layers = lidEdges + (pocket.sublayers ?? []).flatMap { Cassette.edges(of: $0) }
        for l in layers {
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = (l.presentation() ?? l).opacity
            a.toValue = shown ? 1 : 0
            a.beginTime = l.convertTime(CACurrentMediaTime(), from: nil) + max(delay, 0)
            a.duration = duration
            a.fillMode = .backwards
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            l.opacity = shown ? 1 : 0
            l.add(a, forKey: "shown")
            CATransaction.commit()
        }
    }

    @discardableResult
    private func install(_ id: String) -> Cassette {
        let new = Cassette(title: state.title, artist: state.artist, artworkURL: state.artworkURL)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pocket.addSublayer(new.layer)
        CATransaction.commit()
        Cassette.edges(of: new.layer).forEach { $0.opacity = lidOpen ? 1 : 0 }
        cassette = new
        tapeID = id
        tapeTrack = state.trackID
        tapeOrder = state.order
        insertsFirstTape = false
        reels.attach(hubs: new.hubs, packs: new.packs, position: state.tapePosition(at: .now))
        return new
    }

    /// The old tape slides out of the lid and away, and the new one slides in.
    /// Going back plays the same scene the other way up.
    private func swap(to id: String) {
        let back = state.order >= 0 && state.order < tapeOrder
        let outgoing = cassette
        let incoming = install(id)
        let up: CGFloat = back ? -1 : 1
        outgoing?.leave(towards: CGPoint(x: 900, y: -400 * up))
        let delay = outgoing == nil ? 0 : 0.52
        incoming.arrive(from: CGPoint(x: 820, y: 330 * up), delay: delay)
        tapeSettles = CACurrentMediaTime() + delay + Cassette.arrival
        remove(outgoing, after: Cassette.departure + 0.05)
    }

    private func crossfade(to id: String) {
        let outgoing = cassette
        install(id).fade(to: 1, from: 0)
        outgoing?.fade(to: 0, from: 1)
        remove(outgoing, after: 0.35)
    }

    private func remove(_ old: Cassette?, after seconds: Double) {
        guard let old else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            old.layer.removeFromSuperlayer()
        }
    }

    // MARK: - Keys

    private func setLED(_ on: Bool) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.4)
        led.opacity = on ? 1 : 0.3
        led.shadowOpacity = on ? 0.9 : 0
        CATransaction.commit()
    }

    private func setKey(_ control: Control, down: Bool) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(down ? 0.09 : 0.2)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.3, 1.2))
        switch control {
        case .play, .stop, .rewind, .forward:
            // Keys go into the side of the player.
            let d = G.offset(-10, 0)
            keys[control.rawValue].transform = down ? CATransform3DMakeTranslation(d.x, d.y, 0) : CATransform3DIdentity
        case .eject:
            let d = G.offset(0, 0, -3)
            eject.transform = down ? CATransform3DMakeTranslation(d.x, d.y, 0) : CATransform3DIdentity
            eject.opacity = down ? 0.82 : 1
        case .volume: break
        }
        CATransaction.commit()
    }

    /// Presses a key for a moment, as if by itself.
    private func flash(_ control: Control, for seconds: Double = 0.22) {
        flashes[control]?.cancel()
        setKey(control, down: true)
        flashes[control] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, self.pressed != control else { return }
            self.setKey(control, down: false)
        }
    }

    private func moveKnob() {
        CATransaction.begin()
        if pressed == .volume { CATransaction.setDisableActions(true) } else { CATransaction.setAnimationDuration(0.2) }
        knob.position = knobPosition(state.volume)
        CATransaction.commit()
    }

    private func knobPosition(_ volume: Double) -> CGPoint {
        let d = G.offset(0, G.knobY(volume) - G.knobRest)
        return CGPoint(x: G.knobFrame.midX + d.x, y: G.knobFrame.midY + d.y)
    }

    /// Small areas on the stage at the middle of each control, for tooltips.
    private var hitAreas: [(Control, CGRect)] {
        func around(_ p: CGPoint, _ r: CGFloat) -> CGRect { CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r) }
        return (0..<4).map { i in (Control(rawValue: i)!, around(G.project(747, 380 + (CGFloat(i) - 1.5) * 92, -76), 16)) }
            + [(.eject, around(G.project(G.eject.x, G.eject.y, 8), 14)), (.volume, around(G.project(G.knobX, 648), 16))]
    }

    /// The control under a point of the stage, found on the player itself: the
    /// keys on its side or the marks beside them, the eject button, the slider.
    private func control(atStage s: CGPoint) -> Control? {
        func key(_ y: Double) -> Control? {
            let k = ((y - 380) / 92 + 2).rounded(.down)
            return (0...3).contains(k) && abs(y - (380 + (k - 1.5) * 92)) < 42 ? Control(rawValue: Int(k)) : nil
        }
        let side = G.unproject(s, x: 747)
        if side.z > -116, side.z < -36, let k = key(side.y) { return k }
        let top = G.unproject(s, z: 8)
        if hypot(top.x - G.eject.x, top.y - G.eject.y) < 24 { return .eject }
        let face = G.unproject(s, z: 0)
        if (692...730).contains(face.x), (586...712).contains(face.y) { return .volume }
        if (686...747).contains(face.x), let k = key(face.y) { return k }
        return nil
    }

    private static let help: [Control: String] = [
        .play: "Play", .stop: "Stop", .rewind: "Previous (hold to rewind)", .forward: "Next (hold to fast forward)",
        .eject: "Eject", .volume: "Volume",
    ]

    private func stagePoint(_ p: CGPoint) -> CGPoint {
        CGPoint(x: (p.x - bounds.midX) / fit + G.size.width / 2, y: (bounds.midY - p.y) / fit + G.size.height / 2)
    }

    private func viewRect(_ r: CGRect) -> CGRect {
        CGRect(x: (r.minX - G.size.width / 2) * fit + bounds.midX, y: bounds.midY - (r.maxY - G.size.height / 2) * fit,
               width: r.width * fit, height: r.height * fit)
    }

    private func control(at point: CGPoint) -> Control? { control(atStage: stagePoint(point)) }

    override func hitTest(_ point: NSPoint) -> NSView? {
        control(at: convert(point, from: superview)) == nil ? nil : self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        press(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseDragged(with event: NSEvent) {
        guard pressed == .volume else { return }
        perform(.volume(G.volume(at: stagePoint(convert(event.locationInWindow, from: nil)))))
    }

    override func mouseUp(with event: NSEvent) {
        release(at: convert(event.locationInWindow, from: nil))
    }

    override func scrollWheel(with event: NSEvent) {
        guard control(at: convert(event.locationInWindow, from: nil)) == .volume else { return super.scrollWheel(with: event) }
        perform(.volume(min(max(state.volume + Double(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.004 : 0.04), 0), 1)))
    }

    private func press(at point: CGPoint) {
        guard let c = control(at: point) else { return }
        pressed = c
        held = false
        if c == .volume {
            perform(.volume(G.volume(at: stagePoint(point))))
            return
        }
        setKey(c, down: true)
        guard c == .rewind || c == .forward else { return }
        // Held down: wind, stepping through the song.
        let timer = Timer(timeInterval: 0.35, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let direction = c == .forward ? 1 : -1
                if !self.held {
                    self.held = true
                    self.winding = direction
                    self.refresh()
                }
                self.perform(.wind(Double(direction) * 6))
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        holdTimer = timer
    }

    private func release(at point: CGPoint) {
        guard let c = pressed else { return }
        let inside = control(at: point) == c, wasHeld = held
        endPress()
        guard inside, !wasHeld else { return }
        switch c {
        case .play:
            ejected = false
            refresh()
            perform(.play)
        case .stop: perform(.stop)
        case .rewind: perform(.previous)
        case .forward: perform(.next)
        case .eject:
            ejected.toggle()
            refresh()
            perform(.eject(ejected))
        case .volume: break
        }
    }

    private func endPress() {
        holdTimer?.invalidate()
        holdTimer = nil
        guard let c = pressed else { return }
        pressed = nil
        setKey(c, down: c == .play && state.isPlaying && !ejected)
        if winding != 0 {
            winding = 0
            refresh()
        }
    }

    // MARK: - Debugging

    var debugDescriptionOfMotion: String {
        let lidAngle = ((lid.presentation() ?? lid).value(forKeyPath: "transform.rotation.y") as? NSNumber)?.doubleValue ?? 0
        let p = cassette.map { ($0.layer.presentation() ?? $0.layer).position } ?? .zero
        return String(format: "lid=%.1f° tape=(%.0f,%.0f) tapes=%d reels=%@ ejected=%d", lidAngle * 180 / .pi, p.x, p.y,
                      pocket.sublayers?.count ?? 0, reels.debugDescription, ejected ? 1 : 0)
    }

    /// As if the next album came on.
    func debugChangeTape() {
        var s = state
        s.tapeID = "debug-\(UUID().uuidString)"
        s.trackID = s.tapeID
        s.title = "Another Album"
        s.order += 1
        apply(s)
    }

    /// Each control's tooltip spot, and what a click there would press.
    var debugHitCheck: String {
        hitAreas.map { c, r in "\(c)→\(control(at: CGPoint(x: viewRect(r).midX, y: viewRect(r).midY)).map { "\($0)" } ?? "none")" }.joined(separator: " ")
    }

    func debugShowKey(_ name: String, down: Bool) {
        setKey(["play": .play, "stop": .stop, "rewind": .rewind, "forward": .forward, "eject": .eject][name]!, down: down)
    }

    func debugPress(_ name: String, seconds: Double = 0.1) async {
        let c: Control = ["play": .play, "stop": .stop, "rewind": .rewind, "forward": .forward, "eject": .eject][name]!
        let r = viewRect(hitAreas.first { $0.0 == c }!.1), p = CGPoint(x: r.midX, y: r.midY)
        press(at: p)
        try? await Task.sleep(for: .seconds(seconds))
        release(at: p)
    }
}

// MARK: - Reels

/// Drives the two reels. They change size as the song goes on, but turn at the
/// same speed: on a real tape the fuller reel turns slower, which looks like a
/// mistake here.
private final class Reels {
    private typealias G = CassetteGeometry

    /// Motion planned ahead, as points that Core Animation interpolates.
    private struct Plan {
        var start: CFTimeInterval = 0
        var t: [Double] = [0]
        var supply: [Double] = [0]
        var takeUp: [Double] = [0]
        var p: [Double] = [0]

        func at(_ time: CFTimeInterval) -> (supply: Double, takeUp: Double, p: Double) {
            let x = time - start
            guard x > t[0] else { return (supply[0], takeUp[0], p[0]) }
            guard let i = t.firstIndex(where: { $0 > x }) else { return (supply.last!, takeUp.last!, p.last!) }
            let k = (x - t[i - 1]) / (t[i] - t[i - 1])
            func mix(_ a: [Double]) -> Double { a[i - 1] + (a[i] - a[i - 1]) * k }
            return (mix(supply), mix(takeUp), mix(p))
        }
    }

    /// Radians per second: a calm turn every five seconds or so.
    private static let speed = 2 * Double.pi / 5
    private static let windSpeed = 15.0

    private var supplyLayers: [CALayer] = []
    private var takeUpLayers: [CALayer] = []
    private var packs: [CALayer] = []
    private var plan = Plan()

    var position: Double { plan.at(CACurrentMediaTime()).p }

    var debugDescription: String {
        let s = plan.at(CACurrentMediaTime())
        let shown = supplyLayers.first.map { ($0.presentation() ?? $0).value(forKeyPath: "transform.rotation.z") as? Double ?? 0 } ?? 0
        return String(format: "%.0f°/%.0f° p=%.3f shown=%.0f°", s.supply * 180 / .pi, s.takeUp * 180 / .pi, s.p, shown * 180 / .pi)
    }

    func attach(hubs: [CALayer], packs: [CALayer], position: Double) {
        let s = plan.at(CACurrentMediaTime())
        supplyLayers = [hubs[0]]
        takeUpLayers = [hubs[1]]
        self.packs = packs
        var still = Plan()
        (still.start, still.supply, still.takeUp, still.p) = (CACurrentMediaTime(), [s.supply], [s.takeUp], [position])
        install(still)
    }

    func freeze() {
        let s = plan.at(CACurrentMediaTime())
        var still = Plan()
        (still.start, still.supply, still.takeUp, still.p) = (CACurrentMediaTime(), [s.supply], [s.takeUp], [s.p])
        install(still)
    }

    private static func radii(_ p: Double) -> (Double, Double) {
        let r = G.reelRadii(p)
        return (Double(r.supply), Double(r.takeUp))
    }

    /// Where the reels are now, and how fast they turn.
    private func current() -> (s: (supply: Double, takeUp: Double, p: Double), v: (Double, Double)) {
        let now = CACurrentMediaTime(), a = plan.at(now), b = plan.at(now + 1 / 60)
        return (a, ((b.supply - a.supply) * 60, (b.takeUp - a.takeUp) * 60))
    }

    /// Plays from tape position `target` (nil = where it is) at `rate`, its
    /// change per second; 0 stops. `winds` gets there by winding the tape.
    func run(to target: Double?, rate: Double, remaining: Double, quick: Bool, winds: Bool = false) {
        let (s, v) = current()
        let target = target ?? s.p
        var plan = Plan(start: CACurrentMediaTime(), t: [0], supply: [s.supply], takeUp: [s.takeUp], p: [s.p])
        var t = 0.0, a = s.supply, b = s.takeUp, va = v.0, vb = v.1
        func push(_ p: Double) { plan.t.append(t); plan.supply.append(a); plan.takeUp.append(b); plan.p.append(p) }
        let dt = 1.0 / 60

        if winds {
            let distance = target - s.p, direction = distance > 0 ? 1.0 : -1.0
            let total = 0.65 + 0.5 * abs(distance)
            while t < total {
                t += dt
                let x = min(t / total, 1), e = x * x * (3 - 2 * x)
                let p = s.p + distance * e
                let w = Self.windSpeed * pow(sin(.pi * min(max(x, 0.02), 0.98)), 0.7) * direction
                va += (-w - va) * 0.35
                vb += (-w - vb) * 0.35
                a += va * dt; b += vb * dt
                push(p)
            }
        }

        // Up to playing speed, or down to a stop.
        let p0 = plan.p.last!, t0 = t
        let settle = quick ? 0 : (rate > 0 ? 0.9 : 0.5)
        func truth(_ t: Double) -> Double { rate > 0 ? min(target + rate * t, 1) : target }
        while t < t0 + settle {
            t += dt
            let x = t - t0
            let fade = exp(-x / 0.22)
            let p = truth(t) + (p0 - truth(t0)) * (x >= settle - dt ? 0 : fade)
            let k = rate > 0 ? 0.10 : 0.16
            va += ((rate > 0 ? -Self.speed : 0) - va) * k
            vb += ((rate > 0 ? -Self.speed : 0) - vb) * k
            a += va * dt; b += vb * dt
            push(p)
        }
        if rate > 0, remaining > 0 {
            let steps = max(40, min(400, Int(remaining / 1.5))), h = remaining / Double(steps)
            for _ in 0..<steps {
                t += h
                a -= Self.speed * h; b -= Self.speed * h
                push(truth(t))
            }
        } else {
            t += dt
            push(truth(t))
        }
        install(plan)
    }

    /// Keeps winding (fast forward or rewind held down).
    func wind(_ direction: Int, from target: Double) {
        let (s, v) = current()
        var plan = Plan(start: CACurrentMediaTime(), t: [0], supply: [s.supply], takeUp: [s.takeUp], p: [s.p])
        var t = 0.0, a = s.supply, b = s.takeUp, va = v.0, vb = v.1
        let dt = 1.0 / 60, w = -Self.windSpeed * Double(direction)
        while t < 0.6 {
            t += dt
            let p = target + (s.p - target) * exp(-t / 0.15)
            va += (w - va) * 0.12
            vb += (w - vb) * 0.12
            a += va * dt; b += vb * dt
            plan.t.append(t); plan.supply.append(a); plan.takeUp.append(b); plan.p.append(p)
        }
        plan.t.append(t + 30); plan.supply.append(a + va * 30); plan.takeUp.append(b + vb * 30); plan.p.append(target)
        install(plan)
    }

    private func install(_ new: Plan) {
        plan = new
        let total = new.t.last!
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        func animate(_ l: CALayer, _ keyPath: String, _ values: [Double]) {
            l.removeAnimation(forKey: "reel")
            l.setValue(values.last!, forKeyPath: keyPath)
            guard total > 0, values.count > 1 else { return }
            let k = CAKeyframeAnimation(keyPath: keyPath)
            k.values = values
            k.keyTimes = new.t.map { NSNumber(value: $0 / total) }
            k.duration = total
            k.calculationMode = .linear
            k.beginTime = l.convertTime(new.start, from: nil)
            k.fillMode = .backwards
            l.add(k, forKey: "reel")
        }
        for l in supplyLayers { animate(l, "transform.rotation.z", new.supply) }
        for l in takeUpLayers { animate(l, "transform.rotation.z", new.takeUp) }
        if packs.count == 2 {
            let sizes = new.p.map(Self.radii), full = Double(G.fullReel)
            animate(packs[0], "transform.scale", sizes.map { $0.0 / full })
            animate(packs[1], "transform.scale", sizes.map { $0.1 / full })
        }
        CATransaction.commit()
    }
}

// MARK: - Cassette

/// One tape: its label, shell and reels, and the edge that shows when it's out.
private final class Cassette {
    private typealias G = CassetteGeometry
    private typealias A = CassetteArt

    static let departure = 0.7
    static let arrival = 0.9

    let layer = CATransformLayer()
    let hubs = [CALayer(), CALayer()]
    let packs = [CALayer(), CALayer()]
    private let face = CALayer()
    private let label = CALayer()
    /// The sides: shown by the player (while the lid is open), each with its
    /// picture inside, which fades with the tape.
    private let edge = CALayer(), edgeArt = CALayer()
    private let end = CALayer(), endArt = CALayer()
    private var printed: (title: String, artist: String, url: URL?)?
    private var artworkTask: Task<Void, Never>?

    init(title: String, artist: String, artworkURL: URL?) {
        let center = CGPoint(x: A.shellSize.width / 2, y: A.shellSize.height / 2)
        func add(_ l: CALayer, _ cg: CGImage?, _ size: CGSize, at p: CGPoint, to parent: CALayer) {
            l.contents = cg
            l.bounds.size = size
            l.position = p
            l.minificationFilter = .trilinear
            parent.addSublayer(l)
        }
        face.bounds.size = A.shellSize
        layer.addSublayer(face)

        // What shows through the window: the dark inside and the wound tape.
        let window = CALayer()
        window.bounds.size = CGSize(width: G.windowHalf.width * 2, height: G.windowHalf.height * 2)
        window.position = CGPoint(x: center.x + G.hub.x, y: center.y)
        window.cornerRadius = 12
        window.masksToBounds = true
        window.backgroundColor = CGColor(gray: 0.05, alpha: 1)
        face.addSublayer(window)
        for (i, s) in [CGFloat(-1), 1].enumerated() {
            add(packs[i], A.pack, A.packSize, at: CGPoint(x: G.windowHalf.width, y: G.windowHalf.height + s * G.hub.y), to: window)
            add(hubs[i], A.hub, A.hubSize, at: CGPoint(x: center.x + G.hub.x, y: center.y + s * G.hub.y), to: face)
        }
        add(CALayer(), A.windowGlint, window.bounds.size, at: window.position, to: face)
        add(label, nil, A.labelSize, at: CGPoint(x: center.x + A.labelCenter.x, y: center.y + A.labelCenter.y), to: face)
        add(CALayer(), A.shell, A.shellSize, at: center, to: face)

        add(edge, nil, CGSize(width: G.tapeThickness, height: G.tapeSize.height - 18), at: CGPoint(x: G.tapeSize.width / 2 - 1, y: 0), to: layer)
        add(edgeArt, nil, edge.bounds.size, at: CGPoint(x: edge.bounds.midX, y: edge.bounds.midY), to: edge)
        edge.anchorPoint = CGPoint(x: 0, y: 0.5)
        edge.transform = CATransform3DMakeRotation(.pi / 2, 0, 1, 0)
        edge.name = "edge"
        add(end, nil, CGSize(width: G.tapeSize.width - 18, height: G.tapeThickness), at: CGPoint(x: 0, y: G.tapeSize.height / 2 - 1), to: layer)
        add(endArt, A.tapeEnd, end.bounds.size, at: CGPoint(x: end.bounds.midX, y: end.bounds.midY), to: end)
        end.anchorPoint = CGPoint(x: 0.5, y: 0)
        end.transform = CATransform3DMakeRotation(-.pi / 2, 1, 0, 0)
        end.name = "edge"
        print(title: title, artist: artist, artworkURL: artworkURL)
    }

    /// A tape's sides: they only show while it's out of the player.
    static func edges(of layer: CALayer) -> [CALayer] { (layer.sublayers ?? []).filter { $0.name == "edge" } }

    /// Prints the label; does nothing if it already says this.
    func print(title: String, artist: String, artworkURL: URL?) {
        if let p = printed, p.title == title, p.url == artworkURL { return }
        let sameTitle = printed?.title == title
        printed = (title, artist, artworkURL)
        artworkTask?.cancel()
        func bake(_ image: NSImage?) {
            let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            label.contents = A.label(title: title, artist: artist, artwork: cg)
            CATransaction.commit()
        }
        if !sameTitle {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            edgeArt.contents = A.spine(title: title)
            CATransaction.commit()
        }
        let cached = artworkURL.flatMap { ImagePipeline.shared.cached($0) }
        if cached != nil || label.contents == nil || artworkURL == nil { bake(cached) }
        guard cached == nil, let artworkURL else { return }
        artworkTask = Task { @MainActor [weak self] in
            guard let image = await ImagePipeline.shared.image(for: artworkURL), !Task.isCancelled, self != nil else { return }
            bake(image)
        }
    }

    func fade(to: Float, from: Float, begin: Double = 0, duration: Double = 0.3) {
        // A transform layer has no opacity of its own.
        for l in [face, edgeArt, endArt] {
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = from
            a.toValue = to
            a.beginTime = l.convertTime(CACurrentMediaTime(), from: nil) + begin
            a.duration = duration
            a.fillMode = .both
            a.isRemovedOnCompletion = false
            l.add(a, forKey: "fade")
        }
    }

    private var shownPosition: CGPoint { (layer.presentation() ?? layer).position }

    func slide(to p: CGPoint, duration: Double) {
        let from = shownPosition
        guard from != p else { return }
        let a = CABasicAnimation(keyPath: "position")
        a.fromValue = NSValue(point: from)
        a.toValue = NSValue(point: p)
        a.duration = duration
        a.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 0.9, 0.3, 1)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: "move")
        layer.position = p
        layer.add(a, forKey: "slide")
        CATransaction.commit()
    }

    private func move(along path: CGPath, tilt: (CGFloat, CGFloat), begin: Double, duration: Double, timing: CAMediaTimingFunction) {
        let a = CAKeyframeAnimation(keyPath: "position")
        a.path = path
        a.calculationMode = .paced
        let r = CABasicAnimation(keyPath: "transform.rotation.z")
        r.fromValue = tilt.0
        r.toValue = tilt.1
        for x in [a, r] as [CAPropertyAnimation] {
            x.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + begin
            x.duration = duration
            x.timingFunction = timing
            x.fillMode = .both
            x.isRemovedOnCompletion = false
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: "slide")
        layer.position = path.currentPoint
        layer.add(a, forKey: "move")
        layer.add(r, forKey: "tilt")
        CATransaction.commit()
    }

    /// Out of the lid, straight first, then off in a curve.
    func leave(towards p: CGPoint) {
        // Interrupted while still arriving: carry on from where it is.
        let from = shownPosition
        let shown = (face.presentation() ?? face).opacity
        let tilt = ((layer.presentation() ?? layer).value(forKeyPath: "transform.rotation.z") as? NSNumber).map { CGFloat($0.doubleValue) } ?? 0
        let path = CGMutablePath()
        path.move(to: from)
        path.addCurve(to: p, control1: CGPoint(x: max(from.x, 0) + 300, y: from.y), control2: CGPoint(x: p.x - 160, y: p.y * 0.55))
        move(along: path, tilt: (tilt, p.y > 0 ? 0.22 : -0.22), begin: 0, duration: Self.departure, timing: CAMediaTimingFunction(controlPoints: 0.45, 0, 0.75, 0.5))
        fade(to: 0, from: shown, begin: Self.departure * 0.68, duration: Self.departure * 0.3)
    }

    func arrive(from p: CGPoint, delay: Double) {
        let path = CGMutablePath()
        path.move(to: p)
        path.addCurve(to: .zero, control1: CGPoint(x: p.x - 160, y: p.y * 0.4), control2: CGPoint(x: 330, y: 0))
        move(along: path, tilt: (p.y > 0 ? 0.2 : -0.2, 0), begin: delay, duration: Self.arrival, timing: CAMediaTimingFunction(controlPoints: 0.25, 0.45, 0.15, 1))
        fade(to: 1, from: 0, begin: delay, duration: 0.2)
    }
}
