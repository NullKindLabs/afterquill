import AppKit
import SwiftUI

// Resolve hovered bounds in a shared coordinate space so a single lens can
// travel between controls, even across gaps between rows.
private struct GlassTarget {
    let bounds: Anchor<CGRect>
    let settled: Bool
}

private struct GlassTargetKey: PreferenceKey {
    static var defaultValue: GlassTarget? { nil }
    static func reduce(value: inout GlassTarget?, nextValue: () -> GlassTarget?) {
        value = nextValue() ?? value
    }
}

struct ControlMotion: ViewModifier {
    let pressed: Bool
    @Environment(\.isEnabled) private var enabled
    @State private var hovered = false
    @State private var settled = false

    func body(content: Content) -> some View {
        content
            .onHover { inside in
                hovered = inside
                if !inside { settled = false }
            }
            .onChange(of: pressed) { if $0 && hovered { settled = true } }
            .anchorPreference(key: GlassTargetKey.self, value: .bounds) {
                enabled && hovered ? GlassTarget(bounds: $0, settled: pressed || settled) : nil
            }
    }
}

extension View {
    func glassTracking() -> some View {
        overlayPreferenceValue(GlassTargetKey.self) { target in
            GeometryReader { proxy in
                GlassFollower(target: target.map { proxy[$0.bounds] }, settled: target?.settled ?? false)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .transformPreference(GlassTargetKey.self) { $0 = nil }
    }
}

private struct GlassFollower: View {
    let target: CGRect?
    let settled: Bool
    @Environment(\.hewnReduceMotion) private var reduced
    @Environment(\.accessibilityReduceMotion) private var systemReduced
    @State private var rect = CGRect.zero
    @State private var visible = false
    @State private var still = false

    var body: some View {
        let animate = !reduced && !systemReduced
        GlassLens(moving: animate && visible && !still)
            .frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: rect.midY)
            .opacity(visible ? 1 : 0)
            .onChange(of: settled) { if target != nil { still = $0 } }
            .task(id: target) {
                guard let target else {
                    // Bridge small hit-test gaps without flashing between tabs.
                    if animate { try? await Task.sleep(for: .milliseconds(85)) }
                    guard !Task.isCancelled else { return }
                    withAnimation(animate ? .easeOut(duration: 0.13) : nil) { visible = false }
                    return
                }
                still = settled
                let travel = hypot(rect.midX - target.midX, rect.midY - target.midY)
                let glide = animate && visible && travel < 360 && !settled
                withAnimation(glide ? .spring(response: 0.31, dampingFraction: 0.69) : nil) {
                    rect = target
                }
                withAnimation(animate ? .easeOut(duration: 0.10) : nil) { visible = true }
            }
    }
}

struct GlassLens: View {
    // Enables the pointer ripple. The lens stays still until the pointer moves.
    var moving = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.accessibilityReduceMotion) private var systemReduced
    @Environment(\.hewnReduceMotion) private var reduced
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.hewnAccent) private var accent
    @Environment(\.hewnWindowVisible) private var windowVisible
    @State private var ripple = GlassRipple()
    @State private var rippling = false
    /// Increases each time motion starts, so the task that stops it always restarts too.
    @State private var wakes = 0

    var body: some View {
        let tint = accent.theme.ink(scheme == .dark)
        let allowed = !solid && !reduced && !systemReduced && windowVisible
        let animating = rippling && allowed
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !animating)) { time in
            let wave = animating ? ripple.wave(at: time.date) : GlassWave()
            let lean = CGSize(width: wave.height(wave.x, at: 0) * 0.35, height: wave.height(wave.y, at: 0) * 0.35)
            let shape = LiquidOutline(wave: wave)
            let rim = solid || contrast == .increased ? 0.78 : 0.40
            shape.fill(tint.opacity(moving ? 0.105 : 0.13))
                .overlay {
                    if !solid {
                        shape.fill(LinearGradient(colors: [.clear, .white.opacity(0.13), .clear],
                            startPoint: UnitPoint(x: lean.width - 0.1, y: lean.height),
                            endPoint: UnitPoint(x: lean.width + 1.1, y: lean.height + 0.8)))
                    }
                }
                .overlay {
                    if animating {
                        shape.fill(RadialGradient(stops: wave.rings, center: wave.center, startRadius: 0, endRadius: GlassWave.reach))
                    }
                }
                .overlay(shape.stroke(LinearGradient(colors: [tint.opacity(rim), tint.opacity(rim * 0.28), tint.opacity(rim)],
                    startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1))
        }
        .background {
            if moving && allowed {
                GlassPointer { center, push in
                    ripple.push(push, at: center)
                    if !rippling { rippling = true; wakes += 1 }
                }
            }
        }
        // Stop the timeline after the last push fades, so an idle lens never ticks.
        .task(id: wakes) {
            while rippling, !Task.isCancelled {
                let left = ripple.remaining
                if left <= 0 { rippling = false } else { try? await Task.sleep(for: .seconds(left)) }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// A damped wave that spreads from the pointer. Each component holds the cosine
// and sine amplitudes of one oscillator: sideways, vertical, and highlight.
private struct GlassWave {
    static let reach: CGFloat = 96
    static let duration = 0.7
    var center = UnitPoint.center
    var x = SIMD2<Double>.zero
    var y = SIMD2<Double>.zero
    var ring = SIMD2<Double>.zero

    func height(_ part: SIMD2<Double>, at distance: Double) -> Double {
        let phase = distance * 0.09
        return (part.x * cos(phase) - part.y * sin(phase)) * exp(-distance / 70)
    }

    var rings: [Gradient.Stop] {
        (0...12).map { step in
            let spot = Double(step) / 12
            let light = max(0, height(ring, at: spot * Self.reach)) * (1 - spot) * 0.2
            return .init(color: .white.opacity(light), location: spot)
        }
    }

    func advanced(by seconds: Double) -> GlassWave {
        let spent = min(seconds / Self.duration, 1)
        let fade = exp(-3.5 * seconds) * (1 - spent * spent), c = cos(16 * seconds), s = sin(16 * seconds)
        func turn(_ part: SIMD2<Double>) -> SIMD2<Double> {
            SIMD2(part.x * c + part.y * s, part.y * c - part.x * s) * fade
        }
        return GlassWave(center: center, x: turn(x), y: turn(y), ring: turn(ring))
    }
}

@MainActor
private final class GlassRipple {
    private var wave = GlassWave()
    private var start = Date.distantPast

    var remaining: Double { GlassWave.duration - Date().timeIntervalSince(start) }

    func wave(at date: Date) -> GlassWave {
        let age = max(0, date.timeIntervalSince(start))
        return age < GlassWave.duration ? wave.advanced(by: age) : GlassWave()
    }

    // Add to the wave in flight instead of restarting it, so motion has no jumps.
    func push(_ push: CGVector, at center: UnitPoint) {
        let now = Date()
        wave = wave(at: now)
        start = now
        wave.center = center
        wave.x.y += push.dx
        wave.y.y += push.dy
        wave.ring.y += hypot(push.dx, push.dy)
        func limit(_ part: SIMD2<Double>) -> SIMD2<Double> { part / max(1, hypot(part.x, part.y)) }
        wave.x = limit(wave.x)
        wave.y = limit(wave.y)
        wave.ring = limit(wave.ring)
    }
}

// Tracking areas report the pointer without hit testing, so clicks and hover
// still reach the control under the lens.
private struct GlassPointer: NSViewRepresentable {
    let onPush: (UnitPoint, CGVector) -> Void

    func makeNSView(context: Context) -> Tracker { Tracker() }
    func updateNSView(_ view: Tracker, context: Context) { view.onPush = onPush }

    final class Tracker: NSView {
        var onPush: ((UnitPoint, CGVector) -> Void)?
        private var inside = false
        private var last: CGPoint?

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            guard trackingAreas.isEmpty else { return }
            addTrackingArea(NSTrackingArea(rect: .zero,
                options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        }

        // The lens often appears under a pointer that is already inside it.
        override func layout() {
            super.layout()
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.inside, let window = self.window, window.isKeyWindow else { return }
                self.track(window.mouseLocationOutsideOfEventStream)
            }
        }

        override func mouseEntered(with event: NSEvent) { track(event.locationInWindow) }
        override func mouseMoved(with event: NSEvent) { track(event.locationInWindow) }
        override func mouseExited(with event: NSEvent) { inside = false }

        private func track(_ location: CGPoint) {
            let point = convert(location, from: nil)
            guard bounds.width > 0, bounds.height > 0, bounds.contains(point) else { return }
            // Measure travel in the window because the lens itself also glides.
            var travel = last.map { CGVector(dx: location.x - $0.x, dy: $0.y - location.y) } ?? .zero
            var length = hypot(travel.dx, travel.dy)
            let entering = !inside
            inside = true
            last = location
            if entering && length == 0 {
                travel = inward(from: point)
                length = 1
            }
            guard length > 0 else { return }
            let strength = entering ? 0.6 : min(0.35, length / 55)
            onPush?(UnitPoint(x: point.x / bounds.width, y: point.y / bounds.height),
                    CGVector(dx: travel.dx / length * strength, dy: travel.dy / length * strength))
        }

        private func inward(from point: CGPoint) -> CGVector {
            let edges = [(point.x, CGVector(dx: 1, dy: 0)), (bounds.width - point.x, CGVector(dx: -1, dy: 0)),
                         (point.y, CGVector(dx: 0, dy: 1)), (bounds.height - point.y, CGVector(dx: 0, dy: -1))]
            return edges.min { $0.0 < $1.0 }?.1 ?? .zero
        }
    }
}

// The wave flexes only the reflective surface. Text and hit areas stay fixed.
private struct LiquidOutline: Shape {
    let wave: GlassWave
    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        let r = min(10, min(w, h) * 0.36)
        let depth = min(2.5, h * 0.09)
        let origin = CGPoint(x: wave.center.x * w, y: wave.center.y * h)
        func bend(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            let distance = hypot(x - origin.x, y - origin.y)
            return CGPoint(x: x + wave.height(wave.x, at: distance) * depth,
                           y: y + wave.height(wave.y, at: distance) * depth)
        }
        var p = Path()
        func side(_ a: CGPoint, _ b: CGPoint) {
            let steps = max(1, Int(hypot(b.x - a.x, b.y - a.y) / 5))
            for step in 1...steps {
                let t = CGFloat(step) / CGFloat(steps)
                p.addLine(to: bend(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t))
            }
        }
        p.move(to: bend(r, 0))
        side(CGPoint(x: r, y: 0), CGPoint(x: w-r, y: 0))
        p.addQuadCurve(to: bend(w, r), control: bend(w, 0))
        side(CGPoint(x: w, y: r), CGPoint(x: w, y: h-r))
        p.addQuadCurve(to: bend(w-r, h), control: bend(w, h))
        side(CGPoint(x: w-r, y: h), CGPoint(x: r, y: h))
        p.addQuadCurve(to: bend(0, h-r), control: bend(0, h))
        side(CGPoint(x: 0, y: h-r), CGPoint(x: 0, y: r))
        p.addQuadCurve(to: bend(r, 0), control: bend(0, 0))
        p.closeSubpath()
        return p
    }
}

struct GlassButtonStyle: ButtonStyle {
    @Environment(\.controlSize) private var size
    @Environment(\.isEnabled) private var enabled
    var recording = false
    func makeBody(configuration: Configuration) -> some View {
        let large = size == .large
        let shape = RoundedRectangle(cornerRadius: large ? 11 : 8, style: .continuous)
        configuration.label
            .font(.system(size: large ? 14 : size == .small ? 11.5 : 13, weight: .medium))
            .padding(.horizontal, large ? 16 : 9)
            .padding(.vertical, large ? 9 : 4)
            .foregroundStyle(recording ? Color.white : configuration.role == .destructive ? Color.red : Color.primary)
            .background(recording ? Color(red: 0.73, green: 0.14, blue: 0.19) : Color.primary.opacity(0.07), in: shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(0.11)))
            .opacity(!enabled ? 0.45 : configuration.isPressed ? 0.76 : 1)
            .contentShape(Rectangle())
            .modifier(ControlMotion(pressed: configuration.isPressed))
    }
}
