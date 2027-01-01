import AppKit

/// The colors of the icon, in a light and a dark version.
enum Palette {
    static let canvas = dynamic(0xF3F4F8, 0x14161D)
    static let surface = dynamic(0xFFFFFF, 0x1E212B)
    static let hairline = dynamic(0x14161F, 0xFFFFFF, alpha: 0.08)
    static let key = dynamic(0xECEEF5, 0x2E3342)
    static let ink = dynamic(0x14161F, 0xF2F4FA)
    static let muted = dynamic(0x646A7B, 0x9BA2B5)
    static let granted = dynamic(0x1F9D61, 0x4CD08C)
    static let problem = dynamic(0xC93A3A, 0xFF8A80)

    fileprivate static let voice = [dynamic(0x5B4BFF, 0x6455FF), dynamic(0x4C7DFF, 0x6C9DFF), dynamic(0x82B4FF, 0xEAF4FF)]
    fileprivate static let quiet = dynamic(0xC9CDDA, 0x3A4052)
    fileprivate static let echo = dynamic(0xC3CCFF, 0x2A3690)
    fileprivate static let caret = [dynamic(0xFFB36B, 0xFFE9CB), dynamic(0xF08A3C, 0xFFC387)]
    fileprivate static let shadow = dynamic(0x3A4BC0, 0x000000)

    private static func dynamic(_ light: Int, _ dark: Int, alpha: CGFloat = 1) -> NSColor {
        NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(
                srgbRed: CGFloat(hex >> 16 & 0xFF) / 255,
                green: CGFloat(hex >> 8 & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: alpha
            )
        }
    }
}

/// The shape of the icon: a voice that settles at the text cursor.
enum VoiceWave {
    /// How much the line moves with the voice: 0 is the still icon, 1 is a live voice.
    struct Motion {
        var liveliness: CGFloat = 0
        var level: CGFloat = 0
        var time: CGFloat = 0
    }

    private typealias Bump = (center: CGFloat, height: CGFloat, width: CGFloat)
    private static let voice: [Bump] = [(0.34, 0.98, 0.157), (0.70, -0.87, 0.18), (1.05, 0.36, 0.19)]
    private static let echo: [Bump] = [(0.52, -0.65, 0.157), (0.83, 0.57, 0.157)]

    /// From -1 to 1, for `x` from 0 to 1.
    private static func height(at x: CGFloat, isEcho: Bool, motion: Motion) -> CGFloat {
        let still = (isEcho ? echo : voice).reduce(0) { sum, bump in
            sum + bump.height * exp(-pow((x - bump.center) / bump.width, 2))
        }
        guard motion.liveliness > 0 else { return still }
        let time = motion.time - (isEcho ? 0.35 : 0)
        let swing = 0.62 * sin(2 * .pi * (1.5 * x - 0.9 * time)) + 0.38 * sin(2 * .pi * (2.6 * x - 1.5 * time) + 1)
        let live = swing * sin(.pi * x) * (0.10 + 1.1 * motion.level) * (isEcho ? -0.7 : 1)
        return still + (live - still) * motion.liveliness
    }

    /// A line that starts thin and gets thicker, drawn up to `length` of its way through `rect`.
    /// `inset` moves it up inside its own body and makes it thinner, for the light that falls on it.
    static func path(
        in rect: CGRect,
        thickness: ClosedRange<CGFloat>,
        length: CGFloat = 1,
        isEcho: Bool = false,
        motion: Motion = Motion(),
        highlight: Bool = false
    ) -> CGPath {
        let path = CGMutablePath()
        guard length > 0 else { return path }
        let count = 90
        let points = (0...count).map { index -> CGPoint in
            let x = CGFloat(index) / CGFloat(count) * length
            let y = height(at: x, isEcho: isEcho, motion: motion)
            return CGPoint(x: rect.minX + x * rect.width, y: rect.midY + y * rect.height / 2)
        }
        let edges = points.indices.map { index -> (point: CGPoint, normal: CGVector, radius: CGFloat) in
            let before = points[max(index - 1, 0)], after = points[min(index + 1, count)]
            let run = max(hypot(after.x - before.x, after.y - before.y), 0.0001)
            let normal = CGVector(dx: -(after.y - before.y) / run, dy: (after.x - before.x) / run)
            let x = min(CGFloat(index) / CGFloat(count) * length / 0.6, 1)
            let radius = (thickness.lowerBound + (thickness.upperBound - thickness.lowerBound) * x * x * (3 - 2 * x)) / 2
            guard highlight else { return (points[index], normal, radius) }
            let lifted = CGPoint(
                x: points[index].x + normal.dx * radius * 0.42,
                y: points[index].y + normal.dy * radius * 0.42
            )
            return (lifted, normal, radius * 0.17)
        }
        func edge(_ index: Int, _ side: CGFloat) -> CGPoint {
            let edge = edges[index]
            return CGPoint(
                x: edge.point.x + edge.normal.dx * edge.radius * side,
                y: edge.point.y + edge.normal.dy * edge.radius * side
            )
        }
        func cap(_ index: Int, from side: CGFloat) {
            let edge = edges[index]
            let angle = atan2(edge.normal.dy * side, edge.normal.dx * side)
            path.addArc(center: edge.point, radius: edge.radius, startAngle: angle, endAngle: angle - .pi, clockwise: true)
        }
        path.move(to: edge(0, 1))
        for index in edges.indices.dropFirst() { path.addLine(to: edge(index, 1)) }
        cap(count, from: 1)
        for index in edges.indices.reversed().dropFirst() { path.addLine(to: edge(index, -1)) }
        cap(0, from: -1)
        path.closeSubpath()
        return path
    }

    /// The icon of the menu bar item. While macSTT listens, the line is cut out of a filled shape.
    static func menuBarImage(isListening: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 24, height: 18), flipped: false) { bounds in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let wave = CGRect(x: 3.5, y: 3.75, width: 12, height: 10.5)
            if isListening {
                context.addPath(CGPath(roundedRect: bounds.insetBy(dx: 0, dy: 0.5), cornerWidth: 5, cornerHeight: 5, transform: nil))
                context.fillPath()
                context.setBlendMode(.destinationOut)
            }
            context.addPath(path(in: wave, thickness: 1.4...2))
            context.addPath(CGPath(roundedRect: CGRect(x: 18.5, y: 3.5, width: 2, height: 11), cornerWidth: 1, cornerHeight: 1, transform: nil))
            context.fillPath()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = isListening ? "macSTT, listening" : "macSTT"
        return image
    }
}

/// The icon come to life. It fills up while the speech model downloads and moves with the voice.
@MainActor
final class VoiceWaveView: NSView {
    private static let waveSize = CGSize(width: 190, height: 76)
    private static let thickness: ClosedRange<CGFloat> = 5...11
    private static let caretSize = CGSize(width: 8, height: 72)
    private static let gap: CGFloat = 20

    private let voiceLevel: VoiceLevel
    private let echo = CAShapeLayer()
    private let track = CAShapeLayer()
    private let voice = CAGradientLayer()
    private let voiceMask = CAShapeLayer()
    private let shade = CALayer()
    private let light = CAShapeLayer()
    private let caret = CAGradientLayer()

    private var moment = AppMoment.gettingReady
    private var motion = VoiceWave.Motion()
    private var length: CGFloat = 0
    private var targetLength: CGFloat = 0
    private var clock: CADisplayLink?
    private var lastFrame: CFTimeInterval = 0

    private var reducesMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    private var isListening: Bool { if case .listening = moment { true } else { false } }
    private var isWorking: Bool {
        switch moment {
        case .ready, .listening: true
        default: false
        }
    }

    init(voiceLevel: VoiceLevel) {
        self.voiceLevel = voiceLevel
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(false)

        voice.startPoint = CGPoint(x: 0, y: 0.5)
        voice.endPoint = CGPoint(x: 1, y: 0.5)
        voice.mask = voiceMask
        light.fillColor = NSColor.white.withAlphaComponent(0.55).cgColor
        shade.shadowOpacity = 0.28
        shade.shadowRadius = 7
        shade.shadowOffset = CGSize(width: 0, height: -7)
        caret.cornerRadius = Self.caretSize.width / 2
        caret.cornerCurve = .continuous
        caret.shadowOffset = .zero
        caret.shadowRadius = 9
        [track, echo, shade, voice, light, caret].forEach { layer?.addSublayer($0) }
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: 112)
    }

    func show(_ newMoment: AppMoment) {
        guard newMoment != moment else { return }
        moment = newMoment
        switch moment {
        case .downloading(let percent): targetLength = max(CGFloat(percent) / 100, 0.04)
        case .needsShortcut, .ready, .listening: targetLength = 1
        // A short moment before or after one that has its own length.
        case .gettingReady, .needsAccess, .failed: break
        }
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.4)
        applyColors()
        CATransaction.commit()
        blink()
        run()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        guard let window else { return stop() }
        NotificationCenter.default.addObserver(
            self, selector: #selector(visibilityChanged), name: NSWindow.didChangeOcclusionStateNotification, object: window
        )
    }

    @objc private func visibilityChanged() {
        guard window?.occlusionState.contains(.visible) == true else { return stop() }
        blink()
        run()
    }

    /// The line draws itself every time the window opens.
    func replay() {
        length = reducesMotion ? targetLength : 0
        blink()
        run()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        [track, echo, voice, voiceMask, light, caret].forEach { $0.contentsScale = scale }
    }

    override func layout() {
        super.layout()
        draw()
    }

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let quiet = Palette.quiet.cgColor
            voice.colors = Palette.voice.map { isWorking || length < 1 ? $0.cgColor : quiet }
            caret.colors = Palette.caret.map { isWorking ? $0.cgColor : quiet }
            caret.shadowColor = Palette.caret[1].cgColor
            caret.shadowOpacity = isWorking ? 0.45 : 0
            shade.shadowColor = Palette.shadow.cgColor
            shade.opacity = isWorking ? 1 : 0
            echo.fillColor = Palette.echo.cgColor
            echo.opacity = isWorking ? 1 : 0
            track.fillColor = Palette.quiet.withAlphaComponent(0.45).cgColor
            light.opacity = isWorking ? 1 : 0
        }
    }

    /// Ten blinks say "the text goes here". After that the window stands still and costs nothing.
    private func blink() {
        caret.removeAnimation(forKey: "blink")
        guard case .ready = moment, !reducesMotion, window?.isVisible == true else { return }
        let blink = CAKeyframeAnimation(keyPath: "opacity")
        blink.values = [1, 1, 0.15, 0.15, 1]
        blink.keyTimes = [0, 0.45, 0.55, 0.9, 1]
        blink.duration = 1.1
        blink.repeatCount = 10
        caret.add(blink, forKey: "blink")
    }

    // MARK: - Frames

    private func run() {
        guard clock == nil, window?.occlusionState.contains(.visible) == true else { return }
        lastFrame = 0
        let clock = displayLink(target: self, selector: #selector(step))
        clock.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        clock.add(to: .main, forMode: .common)
        self.clock = clock
    }

    private func stop() {
        clock?.invalidate()
        clock = nil
        caret.removeAnimation(forKey: "blink")
    }

    @objc private func step(_ clock: CADisplayLink) {
        let elapsed = lastFrame == 0 ? 1.0 / 60 : min(clock.timestamp - lastFrame, 0.1)
        lastFrame = clock.timestamp

        func approach(_ value: inout CGFloat, _ target: CGFloat, rate: Double) {
            value += (target - value) * (1 - exp(-rate * elapsed))
            if abs(target - value) < 0.002 { value = target }
        }
        approach(&length, targetLength, rate: 5)
        approach(&motion.liveliness, isListening ? 1 : 0, rate: 9)
        let level = isListening ? CGFloat(voiceLevel.current) : 0
        // A voice is heard at once and fades slowly.
        approach(&motion.level, level, rate: level > motion.level ? 26 : 7)
        if !reducesMotion { motion.time += elapsed }
        draw()

        if !isListening, length == targetLength, motion.liveliness == 0 {
            self.clock?.invalidate()
            self.clock = nil
        }
    }

    private func draw() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let width = Self.waveSize.width + Self.gap + Self.caretSize.width
        let wave = CGRect(
            x: (bounds.width - width) / 2,
            y: bounds.midY - Self.waveSize.height / 2 + 4,
            width: Self.waveSize.width,
            height: Self.waveSize.height
        )
        let body = VoiceWave.path(in: wave, thickness: Self.thickness, length: length, motion: motion)
        let margin = Self.thickness.upperBound
        voice.frame = wave.insetBy(dx: -margin, dy: -margin * 2)
        voiceMask.frame = voice.bounds
        var offset = CGAffineTransform(translationX: -voice.frame.minX, y: -voice.frame.minY)
        voiceMask.path = body.copy(using: &offset)
        shade.shadowPath = body
        light.path = VoiceWave.path(in: wave, thickness: Self.thickness, length: length, motion: motion, highlight: true)
        echo.path = VoiceWave.path(in: wave, thickness: 2.5...7, length: length, isEcho: true, motion: motion)
        track.path = length < 1 ? VoiceWave.path(in: wave, thickness: Self.thickness, motion: motion) : nil
        caret.frame = CGRect(
            x: wave.maxX + Self.gap,
            y: wave.midY - Self.caretSize.height / 2,
            width: Self.caretSize.width,
            height: Self.caretSize.height
        )
    }
}
