import AppKit
import QuartzCore
import simd

/// Where everything on the cassette player sits. The player is built in its own
/// units (x right, y down its length, z out of its face), lies on its back on a
/// table, and is seen through `view` onto a 1000 × 760 stage. The rendered images in Resources/Cassette
/// use the same numbers (scripts/render-cassette.swift).
enum CassetteGeometry {
    static let size = CGSize(width: 1000, height: 760)

    // MARK: Camera

    /// 45° above, turned 25° so the keys on the right show. The same numbers
    /// are in scripts/render-cassette.swift.
    static let view = ObliqueCamera(size: size, turn: 25 * .pi / 180, elevation: 45 * .pi / 180, zoom: 0.92,
                                    sceneCenter: SIMD3(362.8, 400.2, -75))

    static func project(_ x: CGFloat, _ y: CGFloat, _ z: CGFloat = 0) -> CGPoint { view.project(x, y, z) }
    static func offset(_ dx: CGFloat, _ dy: CGFloat, _ dz: CGFloat = 0) -> CGPoint { view.offset(dx, dy, dz) }
    static func stageFrame(_ lo: SIMD3<Double>, _ hi: SIMD3<Double>, margin: Double = 6) -> CGRect { view.stageFrame(lo, hi, margin: margin) }
    static func unproject(_ s: CGPoint, x: Double? = nil, z: Double? = nil) -> SIMD3<Double> { view.unproject(s, x: x, z: z) }
    static var camera: CATransform3D { view.transform }

    /// The lid turns about its left edge.
    static let hingeX: CGFloat = 282
    static let lidFrame = CGRect(x: 282, y: 142, width: 408, height: 576)
    static let openAngle: CGFloat = 34 * .pi / 180

    /// The tape's centre when it's in the player. It stands on its end.
    static let tape = CGPoint(x: 486, y: 430)
    static let tapeScale: CGFloat = 0.85
    static let tapeDepth: CGFloat = 13
    static let tapeSize = CGSize(width: 394, height: 620)
    static let tapeThickness: CGFloat = 74
    /// The reels, from the tape's centre, in the tape's own units.
    static let hub = CGPoint(x: 20, y: 131)
    static let windowHalf = CGSize(width: 42, height: 86)
    /// Radius of an empty and of a full reel.
    static let emptyReel: CGFloat = 60
    static let fullReel: CGFloat = 134

    static let led = CGPoint(x: 632, y: 79)
    static let eject = CGPoint(x: 690, y: 79)
    static let knobX: CGFloat = 711
    /// Where the knob was rendered.
    static let knobRest: CGFloat = 648

    /// One of the four keys, in the side, as rendered.
    static func keyFrame(_ i: Int) -> CGRect {
        let y = 380 + (Double(i) - 1.5) * 92
        return stageFrame(SIMD3(712, y - 46, -122), SIMD3(762, y + 46, -30))
    }
    static let ejectFrame = stageFrame(SIMD3(668, 57, -6), SIMD3(712, 101, 10))
    static let knobFrame = stageFrame(SIMD3(698, 633, -2), SIMD3(724, 663, 10))

    static func knobY(_ volume: Double) -> CGFloat { 689 - 82 * CGFloat(min(max(volume, 0), 1)) }
    /// The volume at a point on the stage: how far along the slider it is.
    static func volume(at p: CGPoint) -> Double {
        let a = project(knobX, 689), b = project(knobX, 607)
        let ab = CGPoint(x: b.x - a.x, y: b.y - a.y)
        return Double(min(max(((p.x - a.x) * ab.x + (p.y - a.y) * ab.y) / (ab.x * ab.x + ab.y * ab.y), 0), 1))
    }

    /// Reel radii at a tape position, 0...1: the tape's area stays the same.
    static func reelRadii(_ p: Double) -> (supply: CGFloat, takeUp: CGFloat) {
        let p = CGFloat(min(max(p, 0), 1)), a = emptyReel * emptyReel, b = fullReel * fullReel
        return ((a + (b - a) * (1 - p)).squareRoot(), (a + (b - a) * p).squareRoot())
    }
}

/// The cassette player's images. The photographic ones are rendered offline by
/// scripts/render-cassette.swift.
enum CassetteArt {
    private typealias G = CassetteGeometry
    private typealias T = TurntableArt

    /// The player, its earphones and their shadow on the table: everything that stays put.
    static let body: CGImage = T.rendered("body", in: "Cassette")
    static let lid: CGImage = T.rendered("lid", in: "Cassette")
    static let keys: [CGImage] = (0..<4).map { T.rendered("key\($0)", in: "Cassette") }
    static let eject: CGImage = drawEject()
    static let knob: CGImage = T.rendered("knob", in: "Cassette")
    static let shell: CGImage = T.rendered("shell", in: "Cassette")
    static let hub: CGImage = T.rendered("hub", in: "Cassette")
    static let pack: CGImage = drawPack()
    static let sheen: CGImage = drawSheen()
    static let lidShade: CGImage = drawLidShade()
    static let lidShadow: CGImage = drawLidShadow()
    static let lidEdge: CGImage = drawLidEdge(length: 540)
    static let lidNearEdge: CGImage = drawLidEdge(length: 372)
    static let tapeEnd: CGImage = drawTapeEnd()
    static let windowGlint: CGImage = drawWindowGlint()

    static func prewarm() {
        Task.detached(priority: .utility) {
            _ = (body, lid, keys, shell, hub, pack, sheen, lidShade, lidShadow, lidEdge, lidNearEdge, tapeEnd, eject, knob, windowGlint)
        }
    }

    // Image frames, shared with the layers that show them.
    /// Larger than the stage: the shadow reaches past it.
    static let bodyFrame = CGRect(x: -80, y: -60, width: 1160, height: 880)
    static let lidFrame = CGRect(x: 262, y: 122, width: 448, height: 616)
    static let glassFrame = CGRect(x: 380, y: 204, width: 268, height: 452)
    static let glassCornerRadius: CGFloat = 30
    static let shellSize = CGSize(width: 434, height: 660)
    static let hubSize = CGSize(width: 124, height: 124)
    static let packSize = CGSize(width: 272, height: 272)
    static let sheenSize = CGSize(width: 760, height: 900)
    static let lidShadowSize = CGSize(width: 640, height: 800)
    /// The label, in the tape's recess.
    static let labelSize = CGSize(width: 264, height: 548)
    static let labelCenter = CGPoint(x: 38, y: 0)
    private static let titleWidth: CGFloat = 62

    private static func rounded(_ r: CGRect, _ radius: CGFloat) -> CGPath {
        CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    /// Wound tape, seen from the side: scaled, never turned, so its sheen stays put.
    private static func drawPack() -> CGImage {
        T.render(packSize) { ctx in
            let c = CGPoint(x: packSize.width / 2, y: packSize.height / 2), r = G.fullReel
            ctx.saveGState()
            ctx.addEllipse(in: T.circle(c, r)); ctx.clip()
            ctx.setFillColor(T.rgb(0x2A1C15)); ctx.fill(CGRect(origin: .zero, size: packSize))
            CGContextDrawConicGradient(ctx, T.gradient([
                (0, T.rgb(0x6B4A3A, 0)), (0.10, T.rgb(0x8A6450, 0.5)), (0.2, T.rgb(0x6B4A3A, 0)), (0.5, T.rgb(0x6B4A3A, 0)),
                (0.62, T.rgb(0xA07A64, 0.75)), (0.75, T.rgb(0x6B4A3A, 0)), (1, T.rgb(0x6B4A3A, 0))]), c, 0)
            var noise = T.Noise(state: 7)
            var rr: CGFloat = 20
            while rr < r {
                let v = noise.next()
                ctx.setStrokeColor(v > 0.5 ? T.gray(1, (v - 0.5) * 0.10) : T.gray(0, (0.5 - v) * 0.30)); ctx.setLineWidth(0.8)
                ctx.strokeEllipse(in: T.circle(c, rr)); rr += 0.9
            }
            ctx.restoreGState()
            ctx.setStrokeColor(T.gray(1, 0.18)); ctx.setLineWidth(1); ctx.strokeEllipse(in: T.circle(c, r - 0.7))
        }
    }

    /// A softbox reflected in the lid's window.
    private static func drawSheen() -> CGImage {
        T.render(sheenSize, scale: 0.8) { ctx in
            ctx.drawLinearGradient(T.gradient([
                (0, T.gray(1, 0)), (0.10, T.gray(1, 0.08)), (0.30, T.gray(1, 0.19)), (0.335, T.gray(1, 0.03)), (0.36, T.gray(1, 0.025)),
                (0.375, T.gray(1, 0.085)), (0.43, T.gray(1, 0.07)), (0.46, T.gray(1, 0)), (1, T.gray(1, 0))]),
                start: CGPoint(x: 80, y: 120), end: CGPoint(x: 640, y: 560), options: [])
        }
    }

    /// The lid's outline in black, to darken it while it faces away from the light.
    private static func drawLidShade() -> CGImage {
        T.render(lidFrame.size, scale: 1) { ctx in
            let o = lidFrame.origin
            ctx.addPath(rounded(G.lidFrame.offsetBy(dx: -o.x, dy: -o.y), 18))
            ctx.addPath(rounded(glassFrame.offsetBy(dx: -o.x, dy: -o.y), glassCornerRadius))
            ctx.setFillColor(T.gray(0)); ctx.fillPath(using: .evenOdd)
        }
    }

    private static func drawLidShadow() -> CGImage {
        T.render(lidShadowSize, scale: 0.4) { ctx in
            ctx.setShadow(offset: CGSize(width: 0, height: -2000 * 0.4), blur: 44 * 0.4, color: T.gray(0))
            ctx.setFillColor(T.gray(0))
            ctx.addPath(rounded(CGRect(x: 116, y: 112 - 2000, width: G.lidFrame.width, height: G.lidFrame.height), 30)); ctx.fillPath()
        }
    }

    /// One of the lid's edges, which show while it's open.
    private static func drawLidEdge(length: CGFloat) -> CGImage {
        T.render(CGSize(width: 15, height: length), scale: 1.5) { ctx in
            ctx.drawLinearGradient(T.gradient([(0, T.rgb(0x5C5C60)), (0.2, T.rgb(0x3A3A3D)), (0.5, T.rgb(0x232325)), (1, T.rgb(0x0C0C0D))]),
                                   start: .zero, end: CGPoint(x: 15, y: 0), options: [])
        }
    }

    /// The eject button, with its mark printed on top.
    private static func drawEject() -> CGImage {
        let image = T.rendered("eject", in: "Cassette"), frame = G.ejectFrame
        return T.render(frame.size, scale: 2.4) { ctx in
            ctx.saveGState()
            ctx.translateBy(x: 0, y: frame.height); ctx.scaleBy(x: 1, y: -1)
            ctx.draw(image, in: CGRect(origin: .zero, size: frame.size))
            ctx.restoreGState()
            // Draw in the button's own units, on its top.
            let o = G.project(0, 0, 7.6), ex = G.offset(1, 0), ey = G.offset(0, 1)
            ctx.concatenate(CGAffineTransform(a: ex.x, b: ex.y, c: ey.x, d: ey.y, tx: o.x - frame.minX, ty: o.y - frame.minY))
            ctx.translateBy(x: G.eject.x - 26, y: G.eject.y - 26)
            ctx.setFillColor(T.rgb(0x1B1B1D, 0.8))
            ctx.move(to: CGPoint(x: 17.5, y: 25.5)); ctx.addLine(to: CGPoint(x: 29.5, y: 25.5)); ctx.addLine(to: CGPoint(x: 23.5, y: 18.5)); ctx.closePath(); ctx.fillPath()
            ctx.fill(CGRect(x: 17.5, y: 27.5, width: 12, height: 2.4))
        }
    }

    /// The tape's end, which shows while it's out of the player.
    private static func drawTapeEnd() -> CGImage {
        T.render(CGSize(width: G.tapeSize.width - 18, height: G.tapeThickness)) { ctx in
            let w = G.tapeSize.width - 18, depth = G.tapeThickness
            ctx.drawLinearGradient(T.gradient([(0, T.rgb(0x3E3E42)), (0.1, T.rgb(0x2A2A2D)), (0.5, T.rgb(0x222225)), (1, T.rgb(0x0E0E0F))]),
                                   start: .zero, end: CGPoint(x: 0, y: depth), options: [])
            ctx.setFillColor(T.gray(0, 0.75)); ctx.fill(CGRect(x: 0, y: depth / 2 - 0.8, width: w, height: 1.6))
        }
    }

    private static func drawWindowGlint() -> CGImage {
        let size = CGSize(width: G.windowHalf.width * 2, height: G.windowHalf.height * 2)
        return T.render(size, scale: 2) { ctx in
            ctx.drawLinearGradient(T.gradient([(0, T.gray(1, 0.18)), (0.42, T.gray(1, 0.03)), (0.43, T.gray(1, 0)), (1, T.gray(1, 0.02))]),
                                   start: .zero, end: CGPoint(x: size.width * 1.4, y: size.height * 0.8), options: [])
            ctx.drawLinearGradient(T.gradient([(0, T.gray(0, 0.6)), (1, T.gray(0, 0))]), start: .zero, end: CGPoint(x: 0, y: 14), options: [])
        }
    }

    // MARK: - Tape

    /// The printed label: the album's artwork beside a paper strip with its
    /// name. The tape stands on its end, so the name reads downwards; the
    /// artwork is printed upright.
    static func label(title: String, artist: String, artwork: CGImage?) -> CGImage {
        T.render(labelSize, scale: 2) { ctx in
            let all = CGRect(origin: .zero, size: labelSize)
            ctx.saveGState()
            ctx.addPath(rounded(all.insetBy(dx: 1.5, dy: 1.5), 9)); ctx.clip()

            let area = CGRect(x: 0, y: 0, width: all.width - titleWidth, height: all.height)
            ctx.saveGState()
            ctx.clip(to: area)
            if let artwork {
                let k = max(area.width / CGFloat(artwork.width), area.height / CGFloat(artwork.height))
                let w = CGFloat(artwork.width) * k, h = CGFloat(artwork.height) * k
                ctx.translateBy(x: 0, y: area.midY * 2); ctx.scaleBy(x: 1, y: -1)
                ctx.draw(artwork, in: CGRect(x: area.midX - w / 2, y: area.midY - h / 2, width: w, height: h))
            } else {
                ctx.drawLinearGradient(T.gradient([(0, T.rgb(0xFF2952)), (1, T.rgb(0xFF6B45))]), start: .zero,
                                       end: CGPoint(x: area.maxX, y: area.maxY), options: [])
            }
            ctx.restoreGState()

            // Paper strip, turned a quarter clockwise.
            ctx.saveGState()
            ctx.translateBy(x: all.width, y: 0); ctx.rotate(by: .pi / 2)
            let length = all.height
            ctx.setFillColor(T.rgb(0xEFEBE2)); ctx.fill(CGRect(x: 0, y: 0, width: length, height: titleWidth))
            var noise = T.Noise(state: 23)
            for _ in 0..<500 {
                ctx.setFillColor(T.gray(0, 0.02 + noise.next() * 0.03))
                ctx.fill(CGRect(x: noise.next() * length, y: noise.next() * titleWidth, width: 1 + noise.next() * 5, height: 0.5))
            }
            ctx.setFillColor(T.gray(0, 0.35)); ctx.fill(CGRect(x: 0, y: titleWidth - 0.5, width: length, height: 1))
            let side = CGRect(x: 14, y: 14, width: 34, height: 34)
            ctx.setFillColor(T.rgb(0x1B1B1D)); ctx.addPath(rounded(side, 6)); ctx.fillPath()
            text("A", NSFont.systemFont(ofSize: 22, weight: .heavy, width: .expanded), T.rgb(0xEFEBE2), center: CGPoint(x: side.midX, y: side.midY), in: ctx)
            line(title, NSFont.systemFont(ofSize: 22, weight: .bold), T.rgb(0x1B1B1D), at: CGPoint(x: 62, y: 30), width: length - 96, in: ctx)
            line(artist, NSFont.systemFont(ofSize: 14.5, weight: .medium), T.rgb(0x1B1B1D, 0.62), at: CGPoint(x: 62, y: 50), width: length - 96, in: ctx)
            ctx.restoreGState()

            // Light across the paper, and the recess's shadow on it.
            ctx.drawLinearGradient(T.gradient([(0, T.gray(1, 0.12)), (0.4, T.gray(1, 0)), (1, T.gray(0, 0.22))]), start: .zero,
                                   end: CGPoint(x: all.width * 1.1, y: all.height * 0.9), options: [.drawsAfterEndLocation])
            ctx.drawLinearGradient(T.gradient([(0, T.gray(0, 0.45)), (1, T.gray(0, 0))]), start: .zero, end: CGPoint(x: 0, y: 6), options: [])
            ctx.drawLinearGradient(T.gradient([(0, T.gray(0, 0.35)), (1, T.gray(0, 0))]), start: .zero, end: CGPoint(x: 5, y: 0), options: [])

            // Cut out the reels' openings and the window.
            ctx.setBlendMode(.clear)
            let c = CGPoint(x: labelSize.width / 2 - labelCenter.x + G.hub.x, y: labelSize.height / 2)
            for s: CGFloat in [-1, 1] { ctx.fillEllipse(in: T.circle(CGPoint(x: c.x, y: c.y + s * G.hub.y), 35)) }
            ctx.addPath(rounded(CGRect(x: c.x - G.windowHalf.width, y: c.y - G.windowHalf.height, width: G.windowHalf.width * 2, height: G.windowHalf.height * 2), 12))
            ctx.fillPath()
            ctx.restoreGState()
        }
    }

    /// The tape's edge beside the label, which shows while the lid is open.
    static func spine(title: String) -> CGImage {
        let size = CGSize(width: G.tapeThickness, height: G.tapeSize.height)
        return T.render(size) { ctx in
            ctx.translateBy(x: size.width, y: 0); ctx.rotate(by: .pi / 2)
            let length = size.height, depth = size.width
            ctx.drawLinearGradient(T.gradient([(0, T.rgb(0x141416)), (0.08, T.rgb(0x333336)), (0.5, T.rgb(0x28282B)), (0.92, T.rgb(0x333336)), (1, T.rgb(0x4A4A4E))]),
                                   start: .zero, end: CGPoint(x: 0, y: depth), options: [])
            ctx.setFillColor(T.gray(0, 0.75)); ctx.fill(CGRect(x: 0, y: depth / 2 - 0.8, width: length, height: 1.6))
            for x in [60, length - 100] { ctx.setFillColor(T.gray(0, 0.8)); ctx.addPath(rounded(CGRect(x: x, y: 22, width: 40, height: 30), 4)); ctx.fillPath() }
            let strip = CGRect(x: 130, y: 12, width: length - 260, height: depth - 24)
            ctx.setFillColor(T.rgb(0xDDD9D0)); ctx.addPath(rounded(strip, 4)); ctx.fillPath()
            line(title, NSFont.systemFont(ofSize: 22, weight: .bold), T.rgb(0x1B1B1D), at: CGPoint(x: strip.minX + 14, y: 45), width: strip.width - 28, in: ctx)
        }
    }

    private static func ctLine(_ s: String, _ font: NSFont, _ color: CGColor) -> CTLine {
        CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: [
            .font: font, NSAttributedString.Key(kCTForegroundColorAttributeName as String): color]))
    }

    /// One line of text from its left end and baseline, shortened to fit.
    private static func line(_ s: String, _ font: NSFont, _ color: CGColor, at p: CGPoint, width: CGFloat, in ctx: CGContext) {
        var l = ctLine(s, font, color)
        if CTLineGetTypographicBounds(l, nil, nil, nil) > width, let t = CTLineCreateTruncatedLine(l, width, .end, ctLine("…", font, color)) { l = t }
        draw(l, at: p, in: ctx)
    }

    private static func text(_ s: String, _ font: NSFont, _ color: CGColor, center: CGPoint, in ctx: CGContext) {
        let l = ctLine(s, font, color), b = CTLineGetBoundsWithOptions(l, .useGlyphPathBounds)
        draw(l, at: CGPoint(x: center.x - b.midX, y: center.y + b.midY), in: ctx)
    }

    private static func draw(_ l: CTLine, at p: CGPoint, in ctx: CGContext) {
        ctx.saveGState()
        ctx.translateBy(x: p.x, y: p.y); ctx.scaleBy(x: 1, y: -1)
        ctx.textPosition = .zero
        CTLineDraw(l, ctx)
        ctx.restoreGState()
    }
}
