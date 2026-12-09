import AppKit

/// What a glass character draws: the Lead's star, or a kept agent's pebble.
enum GlassFigure: Hashable {
    case lead
    case agent(AgentCharacter)
}

/// What a character shows of its agent.
enum CharacterState: Hashable {
    /// At rest until its wake: its light is down, its eyes shut.
    case asleep
    /// Its time came, its wake hasn't gone in yet.
    case waking
    /// Nothing to say.
    case idle
    case working
    /// It waits for the user.
    case asking
    case failed

    var isAwake: Bool { self != .asleep && self != .waking }
    /// It may look at the pointer and blink.
    var looksAround: Bool { self == .idle || self == .asking }
}

// MARK: - The drawing

/// Lengths are in a 32-point square, y down, whatever size the character shows at.
extension GlassFigure {
    static let unit: CGFloat = 32
    static let centre = CGPoint(x: 16, y: 16)

    var light: NSColor {
        guard case .agent(let character) = self else { return Theme.Color.accent }
        return Theme.Color.characterLight(character.light)
    }

    /// The height its eyes sit at.
    var eyeLine: CGFloat {
        guard case .agent(let character) = self else { return 16 }
        return switch character.shape {
        case .round, .squircle: 16.5
        case .capsule: 15.5
        case .pill: 16
        case .triangle: 19.5
        case .hexagon: 16.4
        case .drop: 19.2
        case .diamond: 16.2
        case .dome: 18.5
        case .egg: 18
        case .shield: 13.5
        case .pentagon: 16.8
        }
    }

    /// An eye: how far from the middle, its radius, and shut, half its width and how deep it curves.
    var eye: (spread: CGFloat, radius: CGFloat, shutHalfWidth: CGFloat, shutDepth: CGFloat) {
        self == .lead ? (3, 1.3, 1.8, 1.17) : (4.4, 1.9, 2.4, 1.71)
    }

    var eyeCentres: [CGPoint] { [-1, 1].map { CGPoint(x: Self.centre.x + $0 * eye.spread, y: eyeLine) } }

    /// The light inside: under its eyes.
    var glow: CGRect {
        let radii = self == .lead ? CGSize(width: 4, height: 3) : CGSize(width: 7.5, height: 4.5)
        return CGRect(x: Self.centre.x - radii.width, y: eyeLine + 4.5 - radii.height, width: radii.width * 2, height: radii.height * 2)
    }

    var outline: CGPath {
        guard case .agent(let character) = self else {
            let star = CGMutablePath()
            star.move(to: CGPoint(x: 16, y: 1.8))
            star.addCurve(to: CGPoint(x: 28.2, y: 14), control1: CGPoint(x: 17.3, y: 9.2), control2: CGPoint(x: 20.8, y: 12.7))
            star.addLine(to: CGPoint(x: 28.2, y: 18))
            star.addCurve(to: CGPoint(x: 16, y: 30.2), control1: CGPoint(x: 20.8, y: 19.3), control2: CGPoint(x: 17.3, y: 22.8))
            star.addCurve(to: CGPoint(x: 3.8, y: 18), control1: CGPoint(x: 14.7, y: 22.8), control2: CGPoint(x: 11.2, y: 19.3))
            star.addLine(to: CGPoint(x: 3.8, y: 14))
            star.addCurve(to: CGPoint(x: 16, y: 1.8), control1: CGPoint(x: 11.2, y: 12.7), control2: CGPoint(x: 14.7, y: 9.2))
            star.closeSubpath()
            return star
        }
        func rounded(_ rect: CGRect, _ radius: CGFloat) -> CGPath { CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil) }
        func polygon(_ corners: [(CGFloat, CGFloat)]) -> CGPath {
            let corners = corners.map { CGPoint(x: $0.0, y: $0.1) }
            let path = CGMutablePath()
            path.move(to: CGPoint(x: (corners[0].x + corners[corners.count - 1].x) / 2, y: (corners[0].y + corners[corners.count - 1].y) / 2))
            for (index, corner) in corners.enumerated() {
                path.addArc(tangent1End: corner, tangent2End: corners[(index + 1) % corners.count], radius: 3)
            }
            path.closeSubpath()
            return path
        }
        switch character.shape {
        case .round: return CGPath(ellipseIn: CGRect(x: 3.5, y: 3.5, width: 25, height: 25), transform: nil)
        case .squircle: return rounded(CGRect(x: 4, y: 4, width: 24, height: 24), 8)
        case .capsule: return rounded(CGRect(x: 6.5, y: 2.5, width: 19, height: 27), 9.5)
        case .pill: return rounded(CGRect(x: 2.5, y: 6.5, width: 27, height: 19), 9.5)
        case .triangle: return polygon([(16, 0.67), (30.48, 25.9), (1.52, 25.9)])
        case .hexagon: return polygon([(16, 3.04), (27.7, 9.76), (27.7, 22.24), (16, 28.96), (4.3, 22.24), (4.3, 9.76)])
        case .diamond: return polygon([(16, 2), (30, 16), (16, 30), (2, 16)])
        case .pentagon: return polygon([(16, 2.97), (29.04, 12.58), (24.13, 28), (7.87, 28), (2.96, 12.58)])
        case .drop:
            let drop = CGMutablePath()
            drop.move(to: CGPoint(x: 16, y: 2.4))
            drop.addCurve(to: CGPoint(x: 27.5, y: 19.2), control1: CGPoint(x: 19.6, y: 7.2), control2: CGPoint(x: 27.5, y: 12.8))
            drop.addArc(center: CGPoint(x: 16, y: 19.2), radius: 11.5, startAngle: 0, endAngle: .pi, clockwise: false)
            drop.addCurve(to: CGPoint(x: 16, y: 2.4), control1: CGPoint(x: 4.5, y: 12.8), control2: CGPoint(x: 12.4, y: 7.2))
            drop.closeSubpath()
            return drop
        case .egg:
            let egg = CGMutablePath()
            egg.move(to: CGPoint(x: 16, y: 3))
            egg.addCurve(to: CGPoint(x: 26.5, y: 17.5), control1: CGPoint(x: 21, y: 3), control2: CGPoint(x: 26.5, y: 10))
            egg.addArc(center: CGPoint(x: 16, y: 17.5), radius: 10.5, startAngle: 0, endAngle: .pi, clockwise: false)
            egg.addCurve(to: CGPoint(x: 16, y: 3), control1: CGPoint(x: 5.5, y: 10), control2: CGPoint(x: 11, y: 3))
            egg.closeSubpath()
            return egg
        case .dome:
            let dome = CGMutablePath()
            dome.move(to: CGPoint(x: 28, y: 20))
            dome.addArc(tangent1End: CGPoint(x: 28, y: 27), tangent2End: CGPoint(x: 4, y: 27), radius: 3)
            dome.addArc(tangent1End: CGPoint(x: 4, y: 27), tangent2End: CGPoint(x: 4, y: 20), radius: 3)
            dome.addLine(to: CGPoint(x: 4, y: 20))
            dome.addArc(center: CGPoint(x: 16, y: 20), radius: 12, startAngle: .pi, endAngle: 0, clockwise: false)
            dome.closeSubpath()
            return dome
        case .shield:
            let shield = CGMutablePath()
            shield.move(to: CGPoint(x: 16, y: 4.5))
            shield.addArc(tangent1End: CGPoint(x: 28, y: 4.5), tangent2End: CGPoint(x: 28, y: 14), radius: 2.5)
            shield.addLine(to: CGPoint(x: 28, y: 14))
            shield.addCurve(to: CGPoint(x: 16, y: 28.5), control1: CGPoint(x: 28, y: 21), control2: CGPoint(x: 23, y: 26))
            shield.addCurve(to: CGPoint(x: 4, y: 14), control1: CGPoint(x: 9, y: 26), control2: CGPoint(x: 4, y: 21))
            shield.addArc(tangent1End: CGPoint(x: 4, y: 4.5), tangent2End: CGPoint(x: 16, y: 4.5), radius: 2.5)
            shield.closeSubpath()
            return shield
        }
    }

    /// Its state's ring: round its outline, a gap between them.
    var ring: CGPath {
        let outline = self.outline
        var grown = CGAffineTransform(translationX: Self.centre.x, y: Self.centre.y).scaledBy(x: 1.02, y: 1.02)
            .translatedBy(x: -Self.centre.x, y: -Self.centre.y)
        let halo = (outline.copy(using: &grown) ?? outline).copy(strokingWithWidth: 5.6, lineCap: .round, lineJoin: .round, miterLimit: 4)
        let gap = outline.copy(strokingWithWidth: 2.6, lineCap: .round, lineJoin: .round, miterLimit: 4).union(outline)
        return halo.subtracting(gap)
    }
}

extension GlassFigure {
    /// The character at rest as an image `side` points wide, for ⌘P.
    @MainActor
    func image(side: CGFloat) -> NSImage {
        let size = NSSize(width: side, height: side)
        let image = NSImage(size: size)
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(side * 2), pixelsHigh: Int(side * 2), bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: bitmap)?.cgContext else { return image }
        bitmap.size = size
        context.scaleBy(x: 2, y: 2)
        AgentCharacterView(self, state: .idle, side: side, moves: false).layer?.render(in: context)
        image.addRepresentation(bitmap)
        return image
    }
}

extension CharacterState {
    var ringColour: NSColor? {
        switch self {
        case .working: Theme.Color.working
        case .asking: Theme.Color.waiting
        case .failed: Theme.Color.error
        case .asleep, .waking, .idle: nil
        }
    }

    /// How much of its light shows: in the glass, and inside it.
    var light: (tint: Float, glow: Float) {
        switch self {
        case .asleep: (0.17, 0.1)
        case .waking: (0.18, 0.45)
        case .idle, .working, .asking, .failed: (0.38, 0.95)
        }
    }

    /// Working, it looks down at what it reads; asking, up at the user.
    var gazeDrop: CGFloat {
        switch self {
        case .working: 1.7
        case .asking: -0.7
        case .asleep, .waking, .idle, .failed: 0
        }
    }

    var eyeOpening: CGFloat { self == .waking ? 0.42 : 1 }
}

// MARK: - The view

/// A glass character (docs/kept-agents.md): its outline in glass, the light
/// inside, two eyes, and its state's ring. It takes no click: its row, its
/// place on the rail or among the sleepers does.
final class AgentCharacterView: NSView {
    let figure: GlassFigure
    /// Set alone, it shows at once; `play(from:since:)` plays the change.
    var state: CharacterState {
        didSet { if state != oldValue { draw() } }
    }
    /// False: states show steady (Reduce Motion, the setting, a window nobody sees).
    var moves: Bool {
        didSet {
            guard moves != oldValue else { return }
            if !moves { [body, stage, ring, tint, glow, eyes, look, z].forEach { $0.removeAllAnimations() } }
            if !moves { eyeLayers.forEach { $0.eye.removeAllAnimations(); $0.open.removeAllAnimations(); $0.shut.removeAllAnimations() } }
            draw()
        }
    }

    /// Hops, stretches and arrives as a whole.
    let body = CALayer()
    /// The drawing's square (`GlassFigure.unit`), at the view's size.
    private let stage = CALayer()
    let ring = CAShapeLayer()
    let tint = CAShapeLayer()
    private let glow = CAGradientLayer()
    /// Drops to what it reads, and reads it.
    let eyes = CALayer()
    /// Turns to the pointer.
    let look = CALayer()
    private(set) var eyeLayers: [(eye: CALayer, open: CAShapeLayer, shut: CAShapeLayer)] = []
    /// Asleep in a row, a small "z" off its top right.
    let z = CATextLayer()
    private let showsZ: Bool

    static let readKey = "read"
    static let blinkKey = "blink"
    static let gestureKey = "gesture"
    static let hopKey = "gesture.hop"
    static let arrivalKey = "arrival"
    static let lightKey = "light"
    static let ringKey = "ring"
    static let lidKey = "lid"
    static let riseKey = "rise"
    static let lookKey = "look"
    /// The longest change: falling asleep, its "z" risen.
    static let changeDuration: CFTimeInterval = 1.85
    /// Its eyes close before its light goes down.
    private static let eyesShutAfter: CFTimeInterval = 0.23
    private static let stretchDuration: CFTimeInterval = 0.75
    static let blinkDuration: CFTimeInterval = 0.24
    /// One pass of its eyes over what it reads, there and back.
    static let readDuration: CFTimeInterval = 2.6
    private static let gesture = CAMediaTimingFunction(controlPoints: 0.3, 0.7, 0.4, 1)
    private static let settle = CAMediaTimingFunction(controlPoints: 0.3, 1.5, 0.5, 1)

    init(_ figure: GlassFigure, state: CharacterState, side: CGFloat, showsZ: Bool = false, moves: Bool = true) {
        self.figure = figure
        self.state = state
        self.showsZ = showsZ
        self.moves = moves
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        wantsLayer = true
        build(side: side)
        draw()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        z.contentsScale = window?.backingScaleFactor ?? z.contentsScale
    }

    private func build(side: CGFloat) {
        let unit = GlassFigure.unit
        let outline = figure.outline
        body.frame = bounds
        stage.bounds = CGRect(x: 0, y: 0, width: unit, height: unit)
        stage.position = CGPoint(x: side / 2, y: side / 2)
        // The drawing's y goes down.
        stage.transform = CATransform3DMakeScale(side / unit, -side / unit, 1)
        let square = stage.bounds

        ring.frame = square
        ring.path = figure.ring
        ring.fillColor = nil

        let base = CAShapeLayer()
        base.frame = square
        base.path = outline
        base.fillColor = Theme.Color.characterGlass.cgColor
        tint.frame = square
        tint.path = outline
        tint.fillColor = figure.light.cgColor

        // A blurred ellipse of light, as a gradient: no filter to render.
        let spread: CGFloat = 4.8
        glow.type = .radial
        glow.frame = figure.glow.insetBy(dx: -spread, dy: -spread)
        glow.startPoint = CGPoint(x: 0.5, y: 0.5)
        glow.endPoint = CGPoint(x: 1, y: 1)
        glow.colors = ([0.94, 0.86, 0.5, 0.1, 0] as [CGFloat]).map { figure.light.withAlphaComponent($0).cgColor }
        glow.locations = [0, 0.25, 0.48, 0.75, 1]

        let rim = CAGradientLayer()
        rim.frame = outline.boundingBoxOfPath.insetBy(dx: -0.45, dy: -0.45)
        rim.colors = Theme.Color.characterRim.map(\.cgColor)
        rim.locations = [0, 0.5, 1]
        rim.startPoint = CGPoint(x: 0.5, y: 0)
        rim.endPoint = CGPoint(x: 0.5, y: 1)
        let edge = CAShapeLayer()
        var toRim = CGAffineTransform(translationX: -rim.frame.minX, y: -rim.frame.minY)
        edge.path = outline.copy(using: &toRim)
        edge.fillColor = nil
        edge.strokeColor = NSColor.white.cgColor
        edge.lineWidth = 0.9
        rim.mask = edge

        [ring, base, tint, glow, rim].forEach(stage.addSublayer)
        if figure != .lead {
            let shine = CAShapeLayer()
            let spot = CGPoint(x: 11.5, y: figure.eyeLine - 7.5)
            var tilted = CGAffineTransform(translationX: spot.x, y: spot.y).rotated(by: -24 * .pi / 180)
            shine.path = CGPath(ellipseIn: CGRect(x: -3, y: -1.3, width: 6, height: 2.6), transform: &tilted)
            shine.fillColor = Theme.Color.characterShine.cgColor
            shine.frame = square
            stage.addSublayer(shine)
        }

        eyes.frame = square
        look.frame = square
        let eye = figure.eye
        let box = CGRect(x: 0, y: 0, width: 8, height: 8)
        eyeLayers = figure.eyeCentres.map { centre in
            let holder = CALayer()
            holder.bounds = box
            holder.position = centre
            let open = CAShapeLayer()
            open.path = CGPath(ellipseIn: CGRect(x: box.midX - eye.radius, y: box.midY - eye.radius, width: eye.radius * 2, height: eye.radius * 2), transform: nil)
            open.fillColor = NSColor.white.cgColor
            let shut = CAShapeLayer()
            let lid = CGMutablePath()
            lid.move(to: CGPoint(x: box.midX - eye.shutHalfWidth, y: box.midY + 0.1))
            lid.addQuadCurve(to: CGPoint(x: box.midX + eye.shutHalfWidth, y: box.midY + 0.1), control: CGPoint(x: box.midX, y: box.midY + 0.1 + eye.shutDepth))
            shut.path = lid
            shut.fillColor = nil
            shut.strokeColor = Theme.Color.characterLids.cgColor
            shut.lineWidth = 1.5
            shut.lineCap = .round
            for layer in [open, shut] {
                layer.frame = box
                holder.addSublayer(layer)
            }
            look.addSublayer(holder)
            return (holder, open, shut)
        }
        eyes.addSublayer(look)
        stage.addSublayer(eyes)
        body.addSublayer(stage)
        layer?.addSublayer(body)

        guard showsZ else { return }
        let font = NSFontManager.shared.convert(Theme.Font.label, toHaveTrait: .italicFontMask)
        z.string = "z"
        z.font = font
        z.fontSize = font.pointSize
        z.foregroundColor = figure.light.cgColor
        z.alignmentMode = .center
        z.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        z.frame = CGRect(x: side - 4, y: side - 7, width: 8, height: ceil(font.boundingRectForFont.height))
        layer?.addSublayer(z)
    }

    /// The state at rest, and its eyes reading while it works.
    private func draw() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.opacity = state.ringColour == nil ? 0 : 1
        if let colour = state.ringColour { ring.fillColor = colour.cgColor }
        tint.opacity = state.light.tint
        glow.opacity = state.light.glow
        eyes.transform = CATransform3DMakeTranslation(0, state.gazeDrop, 0)
        if !moves || !state.looksAround { look.transform = CATransform3DIdentity }
        for layers in eyeLayers {
            layers.eye.transform = CATransform3DMakeScale(1, state.eyeOpening, 1)
            layers.open.opacity = state == .asleep ? 0 : 1
            layers.shut.opacity = state == .asleep ? 1 : 0
        }
        z.opacity = state == .asleep ? 0.75 : 0
        CATransaction.commit()

        guard moves, state == .working else { return eyes.removeAnimation(forKey: Self.readKey) }
        guard eyes.animation(forKey: Self.readKey) == nil else { return }
        let read = CAKeyframeAnimation(keyPath: "transform.translation.x")
        read.values = [-1.5, 1.5, -1.5]
        read.keyTimes = [0, 0.5, 1]
        read.timingFunctions = [CAMediaTimingFunction(name: .easeInEaseOut), CAMediaTimingFunction(name: .easeInEaseOut)]
        read.duration = Self.readDuration
        read.repeatCount = .infinity
        read.isAdditive = true
        // In step with every other reader, whenever each was built.
        read.timeOffset = CACurrentMediaTime().truncatingRemainder(dividingBy: Self.readDuration)
        // Slow enough for the lights' cap (`CABasicAnimation.lightMovement`).
        read.preferredFrameRateRange = CAFrameRateRange(minimum: 8, maximum: 15, preferred: 15)
        eyes.add(read, forKey: Self.readKey)
    }

    // MARK: - Motion

    /// The change from `previous` to its state, timed from `start` (the
    /// layers' clock): a view built in the middle carries on. Each part ends
    /// by its own duration, on the state `draw` set.
    func play(from previous: CharacterState, since start: CFTimeInterval) {
        guard moves, previous != state else { return }
        let fallsAsleep = state == .asleep
        let lightFrom = start + (fallsAsleep ? Self.eyesShutAfter : 0)
        for (layer, from, to) in [(tint, previous.light.tint, state.light.tint), (glow, previous.light.glow, state.light.glow)] where from != to {
            layer.add(Self.change("opacity", from: from, to: to, at: lightFrom, for: 0.9), forKey: Self.lightKey)
        }

        let (was, now) = (previous.ringColour, state.ringColour)
        if (was == nil) != (now == nil) {
            ring.add(Self.change("opacity", from: was == nil ? 0 : 1, to: now == nil ? 0 : 1, at: start, for: 0.3), forKey: Self.ringKey)
        }
        if let was, was != now {
            // Leaving, it keeps its colour while it fades.
            ring.add(Self.change("fillColor", from: was.cgColor, to: (now ?? was).cgColor, at: start, for: 0.3), forKey: Self.ringKey + ".colour")
        }
        if previous.gazeDrop != state.gazeDrop {
            let drop = Self.change("transform.translation.y", from: previous.gazeDrop, to: state.gazeDrop, at: start, for: 0.4, timing: Self.settle)
            eyes.add(drop, forKey: "gaze")
        }

        if fallsAsleep {
            closeEyes(from: previous.eyeOpening, at: start)
            riseZ(at: start + Self.eyesShutAfter)
        } else if previous == .asleep {
            for layers in eyeLayers {
                layers.open.add(Self.change("opacity", from: 0, to: 1, at: start, for: 0.16), forKey: Self.lidKey)
                layers.shut.add(Self.change("opacity", from: 1, to: 0, at: start, for: 0.16), forKey: Self.lidKey)
            }
        } else if previous.eyeOpening != state.eyeOpening {
            for layers in eyeLayers {
                layers.eye.add(Self.change("transform.scale.y", from: previous.eyeOpening, to: state.eyeOpening, at: start, for: 0.09), forKey: "opening")
            }
        }

        let wakes = !previous.isAwake && state.isAwake
        if wakes {
            let stretch = CAKeyframeAnimation(keyPath: "transform")
            stretch.values = [(1, 1), (1.14, 0.9), (0.95, 1.08), (1, 1)].map { NSValue(caTransform3D: CATransform3DMakeScale($0.0, $0.1, 1)) }
            stretch.keyTimes = [0, 0.35, 0.65, 1]
            stretch.timingFunction = Self.gesture
            stretch.beginTime = start
            stretch.duration = Self.stretchDuration
            body.add(stretch, forKey: Self.gestureKey)
            blink(since: start + 0.3)
            blink(since: start + 0.56, key: Self.blinkKey + ".again")
        }
        if state == .asking {
            // 6 points up in a row's 26.
            let lift = bounds.height * 6 / 26
            let hop = CAKeyframeAnimation(keyPath: "transform")
            hop.values = [
                CATransform3DIdentity,
                CATransform3DScale(CATransform3DMakeTranslation(0, lift, 0), 1.06, 1.06, 1),
                CATransform3DMakeScale(1.04, 0.94, 1),
                CATransform3DMakeTranslation(0, lift / 3, 0),
                CATransform3DIdentity,
            ].map { NSValue(caTransform3D: $0) }
            hop.keyTimes = [0, 0.28, 0.55, 0.76, 1]
            hop.timingFunction = Self.gesture
            // After its stretch, when it wakes on a question.
            hop.beginTime = start + (wakes ? Self.stretchDuration : 0)
            hop.duration = 0.62
            body.add(hop, forKey: Self.hopKey)
        }
    }

    /// Kept a moment ago: it comes in from small, then blinks.
    func arrive(since start: CFTimeInterval) {
        guard moves else { return }
        let grow = Self.change("transform.scale", from: 0.4, to: 1, at: start, for: 0.5, timing: Self.settle)
        let show = Self.change("opacity", from: 0, to: 1, at: start, for: 0.5, timing: Self.settle)
        body.add(grow, forKey: Self.arrivalKey)
        body.add(show, forKey: Self.arrivalKey + ".show")
        if state.isAwake { blink(since: start + 0.52) }
    }

    /// Flown in from Promote to Agent's card: unseen until it lands at
    /// `time`, then it blinks.
    func land(at time: CFTimeInterval) {
        guard moves else { return }
        body.removeAnimation(forKey: Self.arrivalKey)
        body.add(Self.change("opacity", from: 0, to: 1, at: time, for: 0.06), forKey: Self.arrivalKey + ".show")
        if state.isAwake { blink(since: time + 0.06) }
    }

    /// Its eyes shut and open again.
    func blink(since start: CFTimeInterval, key: String = AgentCharacterView.blinkKey) {
        guard moves, state != .asleep else { return }
        for layers in eyeLayers {
            let blink = CAKeyframeAnimation(keyPath: "transform.scale.y")
            blink.values = [state.eyeOpening, 0.08, 0.08, state.eyeOpening]
            blink.keyTimes = [0, 0.375, 0.625, 1]
            blink.timingFunctions = [CAMediaTimingFunction(name: .easeIn), CAMediaTimingFunction(name: .linear), CAMediaTimingFunction(name: .easeOut)]
            blink.beginTime = start
            blink.duration = Self.blinkDuration
            layers.eye.add(blink, forKey: key)
        }
    }

    /// Its eyes turn to `point` (in this view), at most a point and a half
    /// of the drawing; nil: straight ahead. Not while it sleeps or reads.
    func look(at point: NSPoint?, animated: Bool = true) {
        guard moves, state.looksAround else { return }
        var turned = CATransform3DIdentity
        if let point {
            let (dx, dy) = (point.x - bounds.midX, point.y - bounds.midY)
            let distance = max(hypot(dx, dy), 1)
            let reach = min(1.5, distance / 30)
            // The drawing's y goes down.
            turned = CATransform3DMakeTranslation(dx / distance * reach, -dy / distance * reach, 0)
        }
        guard !CATransform3DEqualToTransform(turned, look.transform) else { return }
        let from = look.presentation()?.transform ?? look.transform
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        look.transform = turned
        CATransaction.commit()
        guard animated else { return }
        let turn = CABasicAnimation(keyPath: "transform")
        turn.fromValue = NSValue(caTransform3D: from)
        turn.toValue = NSValue(caTransform3D: turned)
        turn.duration = 0.14
        turn.timingFunction = CAMediaTimingFunction(name: .easeOut)
        look.add(turn, forKey: Self.lookKey)
    }

    private func closeEyes(from opening: CGFloat, at start: CFTimeInterval) {
        let shutAt = Self.eyesShutAfter
        for layers in eyeLayers {
            let close = CAKeyframeAnimation(keyPath: "transform.scale.y")
            close.values = [opening, 0.08, 0.08, 1]
            close.keyTimes = [0, 0.26, 0.74, 1]
            close.timingFunctions = [CAMediaTimingFunction(name: .easeIn), CAMediaTimingFunction(name: .linear), CAMediaTimingFunction(name: .easeOut)]
            close.beginTime = start
            close.duration = 0.35
            close.fillMode = .backwards
            layers.eye.add(close, forKey: Self.blinkKey)
            layers.open.add(Self.change("opacity", from: 1, to: 0, at: start + shutAt, for: 0.16), forKey: Self.lidKey)
            layers.shut.add(Self.change("opacity", from: 0, to: 1, at: start + shutAt, for: 0.16), forKey: Self.lidKey)
        }
    }

    /// The "z" comes up from its face once, and stays.
    private func riseZ(at start: CFTimeInterval) {
        guard showsZ else { return }
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, 1, 0.75]
        fade.keyTimes = [0, 0.45, 1]
        let rise = CABasicAnimation(keyPath: "transform")
        rise.fromValue = NSValue(caTransform3D: CATransform3DScale(CATransform3DMakeTranslation(-5, -7, 0), 0.5, 0.5, 1))
        rise.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        let float = CAAnimationGroup()
        float.animations = [fade, rise]
        float.beginTime = start
        float.duration = 1.6
        float.timingFunction = CAMediaTimingFunction(name: .easeOut)
        float.fillMode = .backwards
        z.add(float, forKey: Self.riseKey)
    }

    /// `from` until `start`, then to `to`: the layer's own value after it.
    private static func change(
        _ keyPath: String, from: Any, to: Any, at start: CFTimeInterval, for duration: CFTimeInterval,
        timing: CAMediaTimingFunction = CAMediaTimingFunction(name: .default)
    ) -> CABasicAnimation {
        let change = CABasicAnimation(keyPath: keyPath)
        change.fromValue = from
        change.toValue = to
        change.beginTime = start
        change.duration = duration
        change.timingFunction = timing
        change.fillMode = .backwards
        return change
    }
}
