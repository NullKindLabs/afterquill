import SwiftUI

// MARK: - Motion (pure)

/// One disturbance of the surface. Positions are points in the tile's own space.
struct WaterRipple: Equatable, Sendable {
    static let waveSpeed: CGFloat = 620
    private static let wavelength: CGFloat = 96
    private static let reach: CGFloat = 210
    private static let attack = 0.09

    let origin: CGPoint
    /// Unit vector of travel. The crest is taller ahead of the pointer than behind it.
    let direction: CGVector
    let strength: Double
    let start: TimeInterval
    let duration: TimeInterval

    /// Rises from zero and returns to exactly zero, so adding or dropping a ripple never jumps.
    func envelope(at time: TimeInterval) -> Double {
        // Compare with the end time itself: `time - start` can round to just under `duration`.
        guard time > start, time < start + duration else { return 0 }
        let age = time - start
        let rise = Self.smooth(age / Self.attack)
        // Stays lively through the middle, then eases to exactly zero.
        let spent = age / duration
        let fall = 1 - spent * spent
        return strength * rise * fall * fall
    }

    /// Signed height at a point, in points, before the field limits the total.
    func height(at point: CGPoint, time: TimeInterval) -> Double {
        let level = envelope(at: time)
        guard level > 0 else { return 0 }
        let dx = point.x - origin.x, dy = point.y - origin.y
        let distance = hypot(dx, dy)
        let front = Self.waveSpeed * CGFloat(time - start)
        let arrived = Self.smooth(Double((front - distance) / (Self.wavelength / 2)))
        // The soft denominator keeps the bias continuous where the pointer sits on the rim.
        let ahead = (dx * direction.dx + dy * direction.dy) / (distance + 12)
        let phase = 2 * .pi * Double((front - distance) / Self.wavelength)
        return 3.4 * level * arrived * sin(phase) * Double(0.6 + 0.4 * ahead)
            * exp(-Double(distance / Self.reach))
    }

    private static func smooth(_ value: Double) -> Double {
        let x = min(max(value, 0), 1)
        return x * x * (3 - 2 * x)
    }
}

/// Ripples still in flight. Heights add like water, within a fixed limit.
struct WaterField: Equatable, Sendable {
    static let maxHeight = 2.4
    static let capacity = 8

    private(set) var ripples: [WaterRipple] = []

    var isStill: Bool { ripples.isEmpty }
    var settlesAt: TimeInterval { ripples.map { $0.start + $0.duration }.max() ?? 0 }

    /// A full field ignores new ripples: evicting a live one would show as a jump.
    mutating func add(_ ripple: WaterRipple) {
        ripples.removeAll { $0.start + $0.duration <= ripple.start }
        if ripples.count < Self.capacity { ripples.append(ripple) }
    }

    mutating func calm() { ripples = [] }

    func height(at point: CGPoint, time: TimeInterval) -> Double {
        let sum = ripples.reduce(0) { $0 + $1.height(at: point, time: time) }
        return Self.maxHeight * tanh(sum / Self.maxHeight)
    }
}

/// Turns pointer samples into occasional ripples. Resting or trembling in place makes none.
struct WaterPointer: Sendable {
    static let minTravel: CGFloat = 10
    static let minInterval: TimeInterval = 0.09

    private var last: (point: CGPoint, time: TimeInterval)?
    private var heading = CGVector(dx: 0, dy: 1)

    mutating func move(to point: CGPoint, in size: CGSize, at time: TimeInterval) -> WaterRipple? {
        guard let previous = last else {
            last = (point, time)
            heading = Self.inward(from: point, in: size)
            return WaterRipple(origin: point, direction: heading, strength: 0.8, start: time, duration: 0.69)
        }
        let dx = point.x - previous.point.x, dy = point.y - previous.point.y
        let travel = hypot(dx, dy), elapsed = time - previous.time
        guard travel >= Self.minTravel, elapsed >= Self.minInterval else { return nil }
        last = (point, time)
        heading = CGVector(dx: dx / travel, dy: dy / travel)
        let pace = min(Double(travel) / elapsed / 900, 1)
        return WaterRipple(origin: point, direction: heading, strength: 0.25 + 0.45 * pace,
                           start: time, duration: 0.69)
    }

    /// A smaller ripple where the pointer was last seen.
    mutating func leave(at time: TimeInterval) -> WaterRipple? {
        guard let previous = last else { return nil }
        last = nil
        return WaterRipple(origin: previous.point, direction: heading, strength: 0.35,
                           start: time, duration: 0.5)
    }

    mutating func reset() { last = nil }

    /// On entry there is no travel yet, so push away from the nearest edge.
    private static func inward(from point: CGPoint, in size: CGSize) -> CGVector {
        let edges: [(CGFloat, CGVector)] = [
            (point.x, CGVector(dx: 1, dy: 0)), (size.width - point.x, CGVector(dx: -1, dy: 0)),
            (point.y, CGVector(dx: 0, dy: 1)), (size.height - point.y, CGVector(dx: 0, dy: -1)),
        ]
        return edges.min { $0.0 < $1.0 }!.1
    }
}

// MARK: - Surface

/// A rounded rectangle whose rim is pushed along its normals by the field. The resting outline
/// uses the same samples, so the surface settles without changing shape.
struct WaterOutline: Shape {
    static let radius: CGFloat = 16
    var field = WaterField()
    var time: TimeInterval = 0
    var inset: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        let points = rim(in: rect)
        guard let first = points.first, let end = points.last else { return Path() }
        func middle(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2) }
        var path = Path()
        path.move(to: middle(end, first))
        for index in points.indices {
            path.addQuadCurve(to: middle(points[index], points[(index + 1) % points.count]),
                              control: points[index])
        }
        path.closeSubpath()
        return path
    }

    func rim(in rect: CGRect) -> [CGPoint] {
        let box = rect.insetBy(dx: inset, dy: inset)
        guard box.width > 0, box.height > 0 else { return [] }
        let r = min(max(Self.radius - inset, 0), box.width / 2, box.height / 2)
        var points: [CGPoint] = []

        func add(_ x: CGFloat, _ y: CGFloat, _ nx: CGFloat, _ ny: CGFloat) {
            // Sample relative to the tile, because pointer positions are local to it.
            let local = CGPoint(x: x - rect.minX, y: y - rect.minY)
            let push = field.isStill ? 0 : CGFloat(field.height(at: local, time: time))
            points.append(CGPoint(x: x + nx * push, y: y + ny * push))
        }
        func side(_ x: CGFloat, _ y: CGFloat, _ dx: CGFloat, _ dy: CGFloat, _ length: CGFloat) {
            let steps = max(Int((length / 6).rounded(.up)), 1)
            for step in 0..<steps {
                let along = length * CGFloat(step) / CGFloat(steps)
                add(x + dx * along, y + dy * along, dy, -dx)
            }
        }
        func corner(_ x: CGFloat, _ y: CGFloat, _ from: CGFloat) {
            for step in 0..<8 {
                let angle = from + .pi / 2 * CGFloat(step) / 8
                add(x + r * cos(angle), y + r * sin(angle), cos(angle), sin(angle))
            }
        }

        side(box.minX + r, box.minY, 1, 0, box.width - 2 * r)
        corner(box.maxX - r, box.minY + r, -.pi / 2)
        side(box.maxX, box.minY + r, 0, 1, box.height - 2 * r)
        corner(box.maxX - r, box.maxY - r, 0)
        side(box.maxX - r, box.maxY, -1, 0, box.width - 2 * r)
        corner(box.minX + r, box.maxY - r, .pi / 2)
        side(box.minX, box.maxY - r, 0, -1, box.height - 2 * r)
        corner(box.minX + r, box.minY + r, .pi)
        return points
    }
}

/// Drawn behind the label only. Nothing here affects layout, hit testing or accessibility.
struct WaterSurface: View {
    let accent: Color
    let field: WaterField
    let time: TimeInterval
    let lit: Bool
    let reduceMotion: Bool
    var selected = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var solid

    var body: some View {
        let dark = scheme == .dark
        let outline = WaterOutline(field: field, time: time)
        let rim = contrast == .increased ? 0.8 : solid ? 0.5 : dark ? 0.26 : 0.22
        ZStack {
            if solid {
                outline.fill(Color(nsColor: .controlBackgroundColor))
                outline.fill(accent.opacity(0.08))
            } else {
                outline.fill(LinearGradient(
                    colors: [accent.opacity(dark ? 0.13 : 0.10), accent.opacity(dark ? 0.06 : 0.045)],
                    startPoint: .topLeading, endPoint: .bottomTrailing))
                GeometryReader { proxy in
                    ForEach(field.ripples, id: \.start) { ripple in
                        outline.fill(crest(ripple, in: proxy.size, dark: dark))
                    }
                }
            }
            outline.fill(accent.opacity(0.06))
                .opacity(lit ? 1 : 0)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: lit)
            WaterOutline(field: field, time: time, inset: 0.5)
                .stroke(LinearGradient(
                    colors: [accent.opacity(rim), accent.opacity(solid || contrast == .increased ? rim : rim * 0.5)],
                    startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
            if selected {
                // Drawn from the same field, so the border moves with the surface it outlines.
                WaterOutline(field: field, time: time, inset: 0.75).stroke(accent, lineWidth: 1.5)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// A soft band of light that rides the wavefront, leaning toward the direction of travel.
    private func crest(_ ripple: WaterRipple, in size: CGSize, dark: Bool) -> RadialGradient {
        let front = WaterRipple.waveSpeed * CGFloat(max(time - ripple.start, 0)) * 0.7
        let band: CGFloat = 34
        let end = front + band
        let center = UnitPoint(
            x: (ripple.origin.x + ripple.direction.dx * front * 0.25) / max(size.width, 1),
            y: (ripple.origin.y + ripple.direction.dy * front * 0.25) / max(size.height, 1))
        let light = Color.white.opacity(ripple.envelope(at: time) * (dark ? 0.16 : 0.6))
        return RadialGradient(
            stops: [
                .init(color: .white.opacity(0), location: max(front - band, 0) / end),
                .init(color: light, location: front / end),
                .init(color: .white.opacity(0), location: 1),
            ],
            center: center, startRadius: 0, endRadius: end)
    }
}

// MARK: - Modifier

/// Pointer samples live outside view state, so moves that make no ripple redraw nothing.
@MainActor private final class WaterTracker {
    var pointer = WaterPointer()
    var size = CGSize.zero
}

private struct SettingsWater: ViewModifier {
    let accent: Color
    let reduceMotion: Bool
    let enabled: Bool
    let selected: Bool
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.isEnabled) private var controlEnabled
    @Environment(\.accessibilityReduceMotion) private var systemReduced
    @State private var tracker = WaterTracker()
    @State private var field = WaterField()
    @State private var hovered = false

    private var active: Bool { enabled && controlEnabled }
    private var still: Bool { reduceMotion || systemReduced || solid }
    private var moves: Bool { active && !still }

    func body(content: Content) -> some View {
        content
            .background {
                // Dropping the field here stops motion in the same frame that recording starts.
                let shown = moves ? field : WaterField()
                TimelineView(.animation(minimumInterval: 1.0 / 60, paused: shown.isStill)) { timeline in
                    WaterSurface(accent: accent, field: shown,
                                 time: timeline.date.timeIntervalSinceReferenceDate,
                                 lit: hovered && active, reduceMotion: still, selected: selected)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: WaterOutline.radius))
            .onGeometryChange(for: CGSize.self) { $0.size } action: { tracker.size = $0 }
            .onContinuousHover { phase in
                let now = Date().timeIntervalSinceReferenceDate
                switch phase {
                case .active(let point):
                    guard active else { return }
                    if !hovered { hovered = true }
                    guard moves else { return }
                    if let ripple = tracker.pointer.move(to: point, in: tracker.size, at: now) { field.add(ripple) }
                case .ended:
                    hovered = false
                    let ripple = tracker.pointer.leave(at: now)
                    if moves, let ripple { field.add(ripple) }
                }
            }
            .onChange(of: moves) { _ in
                tracker.pointer.reset()
                field.calm()
            }
            .onChange(of: active) { if !$0 { hovered = false } }
            // Each new ripple restarts this wait. When it ends, the timeline pauses.
            .task(id: field) {
                guard !field.isStill else { return }
                let wait = field.settlesAt - Date().timeIntervalSinceReferenceDate
                try? await Task.sleep(for: .seconds(min(max(wait, 0), 0.7) + 0.02))
                if !Task.isCancelled { field.calm() }
            }
    }
}

extension View {
    /// Tinted glass tile behind a button label, with a brief water ripple under the pointer.
    /// Adds no padding. Pass `enabled: false` while recording to keep the surface still.
    func settingsWater(accent: Color, reduceMotion: Bool, enabled: Bool, selected: Bool = false) -> some View {
        modifier(SettingsWater(accent: accent, reduceMotion: reduceMotion, enabled: enabled, selected: selected))
    }
}
