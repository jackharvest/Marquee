import SwiftUI
import AppKit
import CoreImage

// The three decorative background layers, stacked (back to front) as:
// OuterspaceBackground (or a flat theme color) → HeroBackground → MotionOverlay.
//
// Both animated layers are Core Animation, not SwiftUI: the layers are built once per size and
// the window server moves them, so the app does no per-frame work at all. They used to be a
// Canvas repainted 30x/sec and a pair of gradients SwiftUI re-interpolated every frame, which
// kept the main thread busy for as long as the window was on screen.
//
// Everything stops when AppState.windowVisible goes false, and holds still under Reduce Motion.

// MARK: - Shared layer host

class BackdropLayerView: NSView {
    // Freezes every animation in place without removing it.
    var isStill = false { didSet { if isStill != oldValue { applyStill() } } }
    let content = CALayer()
    private var builtSize: CGSize = .zero
    private var builtScale: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        content.isGeometryFlipped = true   // y grows downward, matching SwiftUI
        content.anchorPoint = .zero
        layer?.addSublayer(content)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        rebuildIfNeeded()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        rebuildIfNeeded()
    }

    private func rebuildIfNeeded() {
        let scale = window?.backingScaleFactor ?? 2
        guard bounds.width > 0, bounds.height > 0,
              bounds.size != builtSize || scale != builtScale else { return }
        builtSize = bounds.size
        builtScale = scale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.sublayers?.forEach { $0.removeFromSuperlayer() }
        content.frame = CGRect(origin: .zero, size: builtSize)
        build(size: builtSize, scale: scale)
        applyStill()
        CATransaction.commit()
    }

    func build(size: CGSize, scale: CGFloat) {}

    private func applyStill() {
        content.speed = isStill ? 0 : 1
        content.timeOffset = isStill ? 1003 : 0   // a moment when both nebula glows are lit
    }

    // Loops run off the host clock rather than the moment they were added, so a layer that gets
    // rebuilt (resize, Detail page opening, window coming back) picks up where it would have been.
    static func loop(_ animation: CAPropertyAnimation, period: Double) {
        animation.duration = period
        animation.repeatCount = .infinity
        animation.beginTime = 0.001
        animation.isRemovedOnCompletion = false
        animation.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
    }

    // offset(t) = amplitude * sin(2π * t / period + phase), added to the layer's resting value.
    static func sway(_ keyPath: String, amplitude: Double, period: Double, phase: Double) -> CAAnimation {
        let steps = 48
        let animation = CAKeyframeAnimation(keyPath: keyPath)
        animation.values = (0...steps).map {
            amplitude * sin(2 * .pi * Double($0) / Double(steps) + phase)
        }
        animation.isAdditive = true
        loop(animation, period: period)
        return animation
    }
}

// MARK: - Motion Overlay (waves, wisps, orbs, particles)
//
// All elements are confined to the top 25% and bottom 25% of the window — the carousel
// fills the middle and would hide anything placed there.

struct MotionOverlay: View {
    var showWaves: Bool = true    // false → particles only (used on the Detail page)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        MotionLayers(showWaves: showWaves, isStill: reduceMotion)
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }
}

private struct MotionLayers: NSViewRepresentable {
    let showWaves: Bool
    let isStill: Bool

    func makeNSView(context: Context) -> MotionLayerView { MotionLayerView(showWaves: showWaves) }
    func updateNSView(_ view: MotionLayerView, context: Context) { view.isStill = isStill }
}

private final class MotionLayerView: BackdropLayerView {
    private let showWaves: Bool

    // Applied per element: fading the whole overlay as one view would need a full-window
    // offscreen pass every frame.
    private static let strength = 0.5

    init(showWaves: Bool) {
        self.showWaves = showWaves
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override func build(size: CGSize, scale: CGFloat) {
        if showWaves {
            addWaves(size, scale)
            addWisps(size, scale)
            addOrbs(size, scale)
        }
        addParticles(size)
    }

    private func white(_ alpha: Double) -> CGColor {
        CGColor(gray: 1, alpha: alpha * Self.strength)
    }

    private func dot(radius: Double, alpha: Double, at point: CGPoint) -> CALayer {
        let layer = CALayer()
        layer.bounds = CGRect(x: 0, y: 0, width: radius * 2, height: radius * 2)
        layer.cornerRadius = radius
        layer.backgroundColor = white(alpha)
        layer.position = point
        return layer
    }

    // Waves in the top 25% (yFrac 0.05–0.22) and bottom 25% (yFrac 0.78–0.95).
    // Amplitude is small enough that the wave stays within its zone.
    private struct WaveDef {
        let yFrac, amp, freq, speed, phase, lineAlpha, dotStep, dotAlpha, dotR: Double
    }
    private static let waves: [WaveDef] = [
        // Upper band
        WaveDef(yFrac: 0.08, amp: 0.042, freq: 1.8, speed: 0.070, phase: 0.00,
                lineAlpha: 0.22, dotStep: 28, dotAlpha: 0.28, dotR: 1.7),
        WaveDef(yFrac: 0.20, amp: 0.033, freq: 1.3, speed: 0.050, phase: 2.09,
                lineAlpha: 0.17, dotStep: 22, dotAlpha: 0.22, dotR: 1.5),
        // Lower band
        WaveDef(yFrac: 0.82, amp: 0.033, freq: 1.5, speed: 0.060, phase: 1.22,
                lineAlpha: 0.17, dotStep: 22, dotAlpha: 0.22, dotR: 1.5),
        WaveDef(yFrac: 0.93, amp: 0.042, freq: 1.1, speed: 0.040, phase: 3.49,
                lineAlpha: 0.22, dotStep: 28, dotAlpha: 0.28, dotR: 1.7),
    ]

    // y(x, t) = yFrac*H + sin((x/W * freq - t * speed) * 2π + phase) * amp*H
    // The line is that curve drawn one wavelength too long and slid right by a wavelength per
    // loop. The dots only bob in place, each one a little behind its left neighbour, which is
    // exactly what a replicator's instanceDelay does.
    private func addWaves(_ size: CGSize, _ scale: CGFloat) {
        let W = size.width, H = size.height
        for w in Self.waves {
            let wavelength = W / w.freq
            let period = 1 / w.speed
            let amplitude = w.amp * H

            let path = CGMutablePath()
            var x = -wavelength
            path.move(to: CGPoint(x: x, y: sin(x / wavelength * 2 * .pi + w.phase) * amplitude))
            while x <= W + 4 {
                x += 4
                path.addLine(to: CGPoint(x: x, y: sin(x / wavelength * 2 * .pi + w.phase) * amplitude))
            }
            let line = CAShapeLayer()
            line.path = path
            line.fillColor = nil
            line.strokeColor = white(w.lineAlpha)
            line.lineWidth = 1
            line.contentsScale = scale
            line.position = CGPoint(x: 0, y: w.yFrac * H)
            let slide = CABasicAnimation(keyPath: "position.x")
            slide.fromValue = 0
            slide.toValue = wavelength
            Self.loop(slide, period: period)
            line.add(slide, forKey: "slide")
            content.addSublayer(line)

            let dots = CAReplicatorLayer()
            dots.position = CGPoint(x: 0, y: w.yFrac * H)
            dots.instanceCount = Int(W / w.dotStep) + 1
            dots.instanceTransform = CATransform3DMakeTranslation(w.dotStep, 0, 0)
            dots.instanceDelay = w.dotStep / wavelength * period
            let first = dot(radius: w.dotR, alpha: w.dotAlpha, at: .zero)
            first.add(Self.sway("position.y", amplitude: -amplitude, period: period, phase: -w.phase),
                      forKey: "bob")
            dots.addSublayer(first)
            content.addSublayer(dots)
        }
    }

    // Wisps — thin rotated ellipses drifting slowly through the upper/lower zones.
    private func addWisps(_ size: CGSize, _ scale: CGFloat) {
        // (x-frac, y-frac, length, thickness, base-rotation, drift-speed, phase, alpha)
        let wisps: [(Double, Double, Double, Double, Double, Double, Double, Double)] = [
            // Upper zone
            (0.10, 0.06,  90, 3.0,  0.15, 0.035, 0.0,  0.12),
            (0.32, 0.13,  65, 2.0, -0.10, 0.028, 1.2,  0.09),
            (0.55, 0.05, 110, 2.5,  0.22, 0.042, 2.4,  0.10),
            (0.74, 0.19,  75, 2.0,  0.08, 0.032, 0.7,  0.08),
            (0.88, 0.10,  55, 2.0, -0.18, 0.038, 3.1,  0.11),
            (0.22, 0.22,  80, 2.5,  0.12, 0.025, 1.8,  0.07),
            (0.65, 0.15,  95, 3.0, -0.08, 0.030, 4.2,  0.09),
            // Lower zone
            (0.08, 0.80,  85, 2.5, -0.12, 0.038, 0.5,  0.11),
            (0.28, 0.90,  70, 2.0,  0.18, 0.030, 1.9,  0.09),
            (0.50, 0.83, 100, 3.0,  0.06, 0.035, 3.3,  0.12),
            (0.70, 0.93,  60, 2.0, -0.22, 0.042, 0.9,  0.08),
            (0.85, 0.78,  90, 2.5,  0.14, 0.028, 2.6,  0.10),
            (0.40, 0.88,  75, 2.0, -0.08, 0.032, 4.8,  0.07),
            (0.92, 0.85,  55, 2.0,  0.20, 0.038, 1.4,  0.09),
        ]
        for (x, y, length, thickness, rotation, speed, phase, alpha) in wisps {
            let wisp = CAShapeLayer()
            wisp.bounds = CGRect(x: 0, y: 0, width: length, height: thickness)
            wisp.path = CGPath(ellipseIn: wisp.bounds, transform: nil)
            wisp.fillColor = white(alpha)
            wisp.contentsScale = scale
            wisp.position = CGPoint(x: x * size.width, y: y * size.height)
            wisp.setValue(rotation, forKeyPath: "transform.rotation.z")
            wisp.add(Self.sway("position.x", amplitude: 18, period: 1 / speed, phase: phase), forKey: "x")
            wisp.add(Self.sway("position.y", amplitude: 8, period: 1 / (speed * 0.7),
                               phase: phase + 0.5 + .pi / 2), forKey: "y")
            wisp.add(Self.sway("transform.rotation.z", amplitude: 0.06, period: 1 / (speed * 0.4),
                               phase: phase), forKey: "tilt")
            content.addSublayer(wisp)
        }
    }

    private func addOrbs(_ size: CGSize, _ scale: CGFloat) {
        // (x-frac, y-frac, radius, drift, speed, phase) — top 25% and bottom 25% only
        let orbs: [(Double, Double, Double, Double, Double, Double)] = [
            (0.15, 0.08, 16, 12, 0.07, 0.00),  // upper
            (0.43, 0.14, 12, 10, 0.06, 1.57),
            (0.78, 0.06, 18, 14, 0.08, 0.80),
            (0.25, 0.85, 14, 12, 0.07, 2.36),  // lower
            (0.58, 0.92, 18, 14, 0.06, 3.14),
            (0.85, 0.80, 13, 10, 0.09, 1.88),
        ]
        for (x, y, radius, drift, speed, phase) in orbs {
            let side = radius * 2.95 * 2 + 2
            let orb = CALayer()
            orb.bounds = CGRect(x: 0, y: 0, width: side, height: side)
            orb.contents = Self.orbImage(radius: radius, side: side, scale: scale)
            orb.contentsScale = scale
            orb.opacity = Float(Self.strength)
            orb.position = CGPoint(x: x * size.width, y: y * size.height)
            orb.add(Self.sway("position.y", amplitude: drift, period: 1 / speed, phase: phase), forKey: "y")
            content.addSublayer(orb)
        }
    }

    private static func orbImage(radius: Double, side: Double, scale: CGFloat) -> CGImage? {
        let pixels = Int((side * scale).rounded(.up))
        guard let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        func disc(_ r: Double, _ alpha: Double) {
            ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: alpha))
            ctx.fillEllipse(in: CGRect(x: side / 2 - r, y: side / 2 - r, width: r * 2, height: r * 2))
        }
        for ring in stride(from: 3.0, through: 0, by: -1) {
            disc(radius * (1 + (3 - ring) * 0.65), 0.05 / (ring * 0.5 + 0.4))
        }
        disc(2, 0.40)
        return ctx.makeImage()
    }

    private func addParticles(_ size: CGSize) {
        // First 23 land in the upper 22% of the screen; the rest in the lower 22%.
        for i in 0..<45 {
            let n    = Double(i)
            let x    = (n * 137.508).truncatingRemainder(dividingBy: size.width)
            let rawY = (n * 97.321).truncatingRemainder(dividingBy: size.height * 0.22)
            let y    = i < 23 ? rawY + size.height * 0.01 : size.height * 0.77 + rawY
            let diameter = 1.5 + (n * 2.5).truncatingRemainder(dividingBy: 2.0)
            let alpha    = 0.07 + (n * 7.3).truncatingRemainder(dividingBy: 0.10)
            let particle = dot(radius: diameter / 2, alpha: alpha, at: CGPoint(x: x, y: y))
            particle.add(Self.sway("position.x", amplitude: 10, period: 25, phase: n * 0.83), forKey: "x")
            particle.add(Self.sway("position.y", amplitude: 6, period: 1 / 0.03,
                                   phase: n * 0.51 + .pi / 2), forKey: "y")
            content.addSublayer(particle)
        }
    }
}

// MARK: - Outerspace Animated Background

struct OuterspaceBackground: View {
    @Environment(AppState.self) private var appState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Color(red: 0.10, green: 0.04, blue: 0.22)
            NebulaLayers(isStill: reduceMotion || !appState.windowVisible)
        }
        .ignoresSafeArea()
    }
}

private struct NebulaLayers: NSViewRepresentable {
    let isStill: Bool

    func makeNSView(context: Context) -> NebulaLayerView { NebulaLayerView() }
    func updateNSView(_ view: NebulaLayerView, context: Context) { view.isStill = isStill }
}

private final class NebulaLayerView: BackdropLayerView {
    override func build(size: CGSize, scale: CGFloat) {
        // Primary nebula — large, upper-left drift
        addGlow(size, center: CGPoint(x: 0.35, y: 0.25), startRadius: 60, endRadius: 660,
                stops: [(0.52, 0.12, 0.90, 1), (0.22, 0.05, 0.52, 0.55), (0.22, 0.05, 0.52, 0)],
                peak: 0.72, duration: 5)
        // Secondary nebula — smaller, lower-right counter-phase
        addGlow(size, center: CGPoint(x: 0.72, y: 0.70), startRadius: 20, endRadius: 400,
                stops: [(0.20, 0.05, 0.72, 1), (0.20, 0.05, 0.72, 0)],
                peak: 0.55, duration: 3.5)
    }

    private func addGlow(_ size: CGSize, center: CGPoint, startRadius: Double, endRadius: Double,
                         stops: [(Double, Double, Double, Double)], peak: Double, duration: Double) {
        let glow = CAGradientLayer()
        glow.type = .radial
        glow.frame = CGRect(origin: .zero, size: size)
        glow.startPoint = center
        glow.endPoint = CGPoint(x: center.x + endRadius / size.width,
                                y: center.y + endRadius / size.height)
        glow.colors = stops.map { CGColor(srgbRed: $0.0, green: $0.1, blue: $0.2, alpha: $0.3) }
        glow.locations = stops.indices.map {
            let t = Double($0) / Double(stops.count - 1)
            return NSNumber(value: (startRadius + (endRadius - startRadius) * t) / endRadius)
        }
        glow.opacity = Float(peak / 2)
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 0
        pulse.toValue = peak
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        pulse.autoreverses = true
        Self.loop(pulse, period: duration)
        glow.add(pulse, forKey: "pulse")
        content.addSublayer(glow)
    }
}

// MARK: - Dynamic Hero Background
// The selected game's wide Steam hero art, heavily blurred + dimmed, sitting behind the
// carousel and crossfading on selection change. Falls back to nothing (theme shows through)
// when the game has no Steam match. Lazily loaded per selection; the art cache makes repeat
// selections instant. Toggleable via the Appearance menu (UserDefaults "heroBackgroundEnabled").
struct HeroBackground: View {
    let game: Game?
    @State private var image: NSImage?   // already blurred — see HeroBlur

    var body: some View {
        // `scaledToFill()` alone lets the image's ideal size (driven by its own aspect ratio)
        // leak into the layout proposal for the rest of `rootStack`'s ZStack, which was pushing
        // the nav bar logo/icons, music player, and bottom controls out of the visible window
        // (positions looked correct via GeometryReader, but the elements never actually drew —
        // a SwiftUI ideal-size/compositing quirk fixed by giving the image a hard, bounded frame
        // to fill instead of letting it size itself first).
        GeometryReader { geo in
            ZStack {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                        .overlay(Color.black.opacity(0.42))
                        .transition(.opacity)
                        .id(image)
                }
            }
        }
        .ignoresSafeArea()
        // Keyed on connectivity too: fetchHero returns nil offline (theme backdrop only), so a
        // reconnect must retry the CURRENT selection — the id-only key would otherwise leave it
        // hero-less until the user happens to move.
        .task(id: "\(game?.id.uuidString ?? "-")/\(NetworkMonitor.shared.isOnline)") {
            guard let game else { withAnimation(.easeInOut(duration: 0.5)) { image = nil }; return }
            let url = await ArtFetcher.shared.fetchHero(for: game)
            let loaded = await HeroBlur.image(from: url)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.5)) { image = loaded }
        }
    }
}

// Blurs a hero once, when it loads. A live .blur() over the whole window is recomputed by the
// GPU every time anything above it moves, which with the overlays running is every frame.
private enum HeroBlur {
    // Dialed back from an original 40pt, which blurred the art past the point of resembling the
    // game at all — this keeps enough shape/color through to read as "that game's backdrop".
    private static let radius = 12.8
    // What the radius is measured against: the art is scaled to fill a window about this size.
    private static let referenceSize = CGSize(width: 1600, height: 1000)
    // There's no detail left after the blur, so this upscales invisibly.
    private static let pixelWidth = 800.0
    private static let context = CIContext(options: [.cacheIntermediates: false])

    static func image(from url: URL?) async -> NSImage? {
        guard let url else { return nil }
        let blurred = await Task.detached(priority: .userInitiated) { render(url) }.value
        return blurred.map { NSImage(cgImage: $0, size: .zero) }
    }

    private static func render(_ url: URL) -> CGImage? {
        guard let source = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]),
              source.extent.width > 0 else { return nil }
        let scale = min(1, pixelWidth / source.extent.width)
        let small = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let fill = max(referenceSize.width / small.extent.width, referenceSize.height / small.extent.height)
        let sigma = radius / fill
        let blurred = small.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: small.extent)
        return context.createCGImage(blurred, from: small.extent.integral,
                                     format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }
}
