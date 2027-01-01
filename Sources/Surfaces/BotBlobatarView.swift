import AppKit
import SwiftUI
import CoreModel
import DesignSystemKit

/// Blobatar renderer. Picker tiles stay `.frozen` (bloub BotTile).
public struct BotBlobatarView: View {
    public var name: String
    public var spec: BotBlobatarSpec
    public var size: CGFloat
    public var motion: BotBlobatarMotionMode
    public var handle: String
    public var tintHex: UInt32? = nil
    /// Renders one fixed frame of the motion (snapshots and tests).
    var fixedTime: TimeInterval? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var rest = AnimationRest.shared
    @State private var hovering = false

    public init(
        name: String,
        spec: BotBlobatarSpec,
        size: CGFloat,
        motion: BotBlobatarMotionMode = .frozen,
        handle: String = "",
        tintHex: UInt32? = nil
    ) {
        self.name = name
        self.spec = spec
        self.size = size
        self.motion = motion
        self.handle = handle
        self.tintHex = tintHex
    }

    public var body: some View {
        let figure = BotBlobatar.figure(name: name, spec: spec, handle: handle, tintHex: tintHex)
        let motionSeed = spec.renderSeed(liveName: name, handle: handle)
        Group {
            if let fixedTime {
                canvas(figure, Self.pose(motion: motion, seed: motionSeed, time: fixedTime, expression: spec.expression))
            } else if reduceMotion || motion == .frozen || rest.isResting {
                canvas(figure, .still)
            } else if motion == .working {
                BotBlobatarWorkingAvatar(
                    figure: figure, seed: motionSeed, size: size,
                    head: headPath(figure), eyes: figure.eyes.map(superellipse)
                )
            } else {
                // Paused while still, so it draws once. The view stays the same one: another view under a resting
                // pointer makes SwiftUI ask for the hover state again, which can go on for ever.
                let isStill = motion == .hover && !hovering
                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: isStill)) { timeline in
                    canvas(figure, isStill ? .still : Self.pose(motion: motion, seed: motionSeed, time: timeline.date.timeIntervalSinceReferenceDate, expression: spec.expression))
                }
            }
        }
        .frame(width: size, height: size)
        .onHover { hovering = $0 }
        .accessibilityHidden(true)
    }

    /// Pose for one frame: `.working` hops, every other moving mode breathes.
    static func pose(motion: BotBlobatarMotionMode, seed: String, time: TimeInterval, expression: BotBlobatarExpression) -> BotBlobatarMotion {
        switch motion {
        case .frozen: return .still
        case .working: return BotBlobatarMotion.sampleWorking(name: seed, time: time)
        case .always, .hover: return BotBlobatar.motion(name: seed, time: time, expression: expression, amplitude: 1)
        }
    }

    private func canvas(_ figure: BotBlobatarFigure, _ pose: BotBlobatarMotion) -> some View {
        Canvas { context, canvasSize in
            draw(figure: figure, motion: pose, in: context, canvasSize: canvasSize)
        }
    }

    private func draw(
        figure: BotBlobatarFigure,
        motion: BotBlobatarMotion,
        in context: GraphicsContext,
        canvasSize: CGSize
    ) {
        let scale = min(canvasSize.width, canvasSize.height) / 100
        let scaleOnly = CGAffineTransform(scaleX: scale, y: scale)
        var body = scaleOnly
        if figure.bodyOffsetY != 0 {
            body = body.translatedBy(x: 0, y: figure.bodyOffsetY)
        }
        body = body
            .translatedBy(x: 50 + motion.shakeX, y: 50 + motion.bobY + motion.shakeY)
            .scaledBy(x: motion.breatheX, y: motion.breatheY)
            .translatedBy(x: -50, y: -50)
        let head = color(figure.palette.head)
        for petal in figure.petals {
            let rect = CGRect(x: petal.cx - petal.r, y: petal.cy - petal.r, width: petal.r * 2, height: petal.r * 2)
            context.fill(Path(ellipseIn: rect).applying(body), with: .color(head))
        }
        context.fill(bodyPath(figure).applying(body), with: .color(head))
        let ink = color(figure.palette.eye)
        let glance = size >= 40 ? motion : BotBlobatarMotion(
            breatheX: motion.breatheX,
            breatheY: motion.breatheY,
            bobY: motion.bobY,
            blink: motion.blink,
            glanceX: 0,
            glanceY: 0,
            shakeX: motion.shakeX,
            shakeY: motion.shakeY
        )
        for capsule in figure.eyes {
            var eye = body.translatedBy(x: glance.glanceX, y: glance.glanceY)
            eye = eye.translatedBy(x: capsule.cx, y: capsule.cy)
                .scaledBy(x: 1, y: glance.blink)
                .translatedBy(x: -capsule.cx, y: -capsule.cy)
            context.fill(superellipse(capsule).applying(eye), with: .color(ink))
        }
    }

    /// Petals and body as one outline: both take the head color.
    private func headPath(_ figure: BotBlobatarFigure) -> Path {
        figure.petals.reduce(bodyPath(figure)) { path, petal in
            path.union(Path(ellipseIn: CGRect(x: petal.cx - petal.r, y: petal.cy - petal.r, width: petal.r * 2, height: petal.r * 2)))
        }
    }

    private func bodyPath(_ figure: BotBlobatarFigure) -> Path {
        if figure.resolvedShape == .organic || figure.resolvedShape == .cloud {
            return blobPath(
                cx: figure.body.cx,
                cy: figure.body.cy,
                rx: figure.body.rx,
                ry: figure.body.ry,
                radii: figure.radii,
                rot: figure.resolvedShape == .cloud ? 0 : figure.body.rot
            )
        }
        return superellipse(figure.body)
    }

    private func superellipse(_ e: BotBlobatarEllipse) -> Path {
        let n = max(1.2, e.n)
        let k = min(1, (8 * pow(2, -1 / n) - 4) / 3)
        let a = e.rx
        let b = e.ry
        let ak = a * k
        let bk = b * k
        let pts: [(Double, Double)] = [
            (a, 0),
            (a, bk), (ak, b), (0, b),
            (-ak, b), (-a, bk), (-a, 0),
            (-a, -bk), (-ak, -b), (0, -b),
            (ak, -b), (a, -bk), (a, 0),
        ]
        let t = e.rot * .pi / 180
        let cosT = cos(t)
        let sinT = sin(t)
        func map(_ p: (Double, Double)) -> CGPoint {
            CGPoint(
                x: e.cx + p.0 * cosT - p.1 * sinT,
                y: e.cy + p.0 * sinT + p.1 * cosT
            )
        }
        var path = Path()
        path.move(to: map(pts[0]))
        var i = 1
        while i + 2 < pts.count {
            path.addCurve(to: map(pts[i + 2]), control1: map(pts[i]), control2: map(pts[i + 1]))
            i += 3
        }
        path.closeSubpath()
        return path
    }

    private func blobPath(cx: Double, cy: Double, rx: Double, ry: Double, radii: [Double], rot: Double) -> Path {
        let count = radii.count
        guard count >= 3 else {
            return superellipse(BotBlobatarEllipse(cx: cx, cy: cy, rx: rx, ry: ry, n: 2, rot: rot))
        }
        let t0 = rot * .pi / 180
        let points: [CGPoint] = radii.enumerated().map { i, m in
            let a = t0 + (2 * .pi * Double(i)) / Double(count)
            return CGPoint(x: cx + rx * m * cos(a), y: cy + ry * m * sin(a))
        }
        func at(_ i: Int) -> CGPoint {
            points[((i % count) + count) % count]
        }
        var path = Path()
        path.move(to: at(0))
        for i in 0..<count {
            let p0 = at(i - 1)
            let p1 = at(i)
            let p2 = at(i + 1)
            let p3 = at(i + 2)
            path.addCurve(
                to: p2,
                control1: CGPoint(x: p1.x + (p2.x - p0.x) / 6, y: p1.y + (p2.y - p0.y) / 6),
                control2: CGPoint(x: p2.x - (p3.x - p1.x) / 6, y: p2.y - (p3.y - p1.y) / 6)
            )
        }
        path.closeSubpath()
        return path
    }

    private func color(_ hex: UInt32) -> Color {
        Color(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }
}

private struct BotBlobatarWorkingAvatar: NSViewRepresentable {
    var figure: BotBlobatarFigure
    var seed: String
    var size: CGFloat
    /// Outlines in the figure's 100-unit box.
    var head: Path
    var eyes: [Path]

    func makeNSView(context: Context) -> BotBlobatarWorkingView { BotBlobatarWorkingView() }

    func updateNSView(_ nsView: BotBlobatarWorkingView, context: Context) {
        nsView.show(figure: figure, seed: seed, size: size, head: head, eyes: eyes)
    }
}

/// The working loop as layers. A Bot can work for hours, and a SwiftUI timeline that
/// redraws one small avatar 30 times a second keeps most of a core busy; Core Animation
/// plays the same poses outside the app's process.
final class BotBlobatarWorkingView: NSView {
    static let loopKey = "blobatar.working"
    /// Drawn around the center of the 100-unit box, so squash and hop keep that anchor.
    let head = CAShapeLayer()
    private var shown: (figure: BotBlobatarFigure, seed: String, size: CGFloat)?

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(head)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Avatars sit inside buttons; the click belongs to the row.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Added sublayers keep scale 1 unless told; the outline would blur on Retina.
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyBackingScale()
    }

    /// A layer that left the window can lose its animations.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { startLoop() }
    }

    func show(figure: BotBlobatarFigure, seed: String, size: CGFloat, head headPath: Path, eyes: [Path]) {
        if let shown, shown == (figure, seed, size) { return }
        shown = (figure, seed, size)
        let unit = size / 100
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        head.position = CGPoint(x: 50 * unit, y: (50 + figure.bodyOffsetY) * unit)
        head.path = Self.outline(headPath, around: CGPoint(x: 50, y: 50), unit: unit)
        head.fillColor = Self.color(figure.palette.head)
        head.sublayers = zip(figure.eyes, eyes).map { eye, path in
            let layer = CAShapeLayer()
            layer.position = CGPoint(x: (eye.cx - 50) * unit, y: (eye.cy - 50) * unit)
            layer.path = Self.outline(path, around: CGPoint(x: eye.cx, y: eye.cy), unit: unit)
            layer.fillColor = Self.color(figure.palette.eye)
            return layer
        }
        applyBackingScale()
        startLoop()
    }

    private func startLoop() {
        guard let shown else { return }
        let unit = shown.size / 100
        let glances = shown.size >= 40
        let hop = loop(seed: shown.seed) { pose in
            CGAffineTransform(translationX: pose.shakeX * unit, y: (pose.bobY + pose.shakeY) * unit)
                .scaledBy(x: pose.breatheX, y: pose.breatheY)
        }
        let look = loop(seed: shown.seed) { pose in
            CGAffineTransform(translationX: glances ? pose.glanceX * unit : 0, y: glances ? pose.glanceY * unit : 0)
                .scaledBy(x: 1, y: pose.blink)
        }
        head.add(hop, forKey: Self.loopKey)
        head.sublayers?.forEach { $0.add(look, forKey: Self.loopKey) }
    }

    private func loop(seed: String, _ transform: (BotBlobatarMotion) -> CGAffineTransform) -> CAKeyframeAnimation {
        let duration = BotBlobatarMotion.workingLoopSeconds
        let framesPerSecond = 30.0
        let animation = CAKeyframeAnimation(keyPath: "transform")
        animation.values = (0...Int(duration * framesPerSecond)).map { frame in
            let pose = BotBlobatarMotion.sampleWorking(name: seed, time: Double(frame) / framesPerSecond)
            return NSValue(caTransform3D: CATransform3DMakeAffineTransform(transform(pose)))
        }
        animation.duration = duration
        animation.repeatCount = .infinity
        animation.isRemovedOnCompletion = false
        animation.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 30, preferred: 30)
        // In phase with the wall clock: a row that remounts mid-hop does not jump.
        animation.beginTime = head.convertTime(CACurrentMediaTime(), from: nil)
            - Date().timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: duration)
        return animation
    }

    private func applyBackingScale() {
        let scale = window?.backingScaleFactor ?? 2
        for layer in [head] + (head.sublayers ?? []) { layer.contentsScale = scale }
    }

    private static func outline(_ path: Path, around center: CGPoint, unit: CGFloat) -> CGPath {
        path.applying(CGAffineTransform(scaleX: unit, y: unit).translatedBy(x: -center.x, y: -center.y)).cgPath
    }

    private static func color(_ hex: UInt32) -> CGColor {
        CGColor(
            srgbRed: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}
