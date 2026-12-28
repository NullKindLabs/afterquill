import SwiftUI

@MainActor private enum Tally {
    static var passed = 0
    static var failed = 0
}

@MainActor private func expect(_ condition: Bool, _ message: String, line: Int = #line) {
    if condition {
        Tally.passed += 1
    } else {
        Tally.failed += 1
        print("FAIL [line \(line)]: \(message)")
    }
}

private let size = CGSize(width: 240, height: 96)
private let rect = CGRect(origin: .zero, size: size)
private let rest = WaterOutline().rim(in: rect)

private func shift(_ field: WaterField, _ time: TimeInterval) -> CGFloat {
    let rim = WaterOutline(field: field, time: time).rim(in: rect)
    return zip(rim, rest).map { hypot($0.x - $1.x, $0.y - $1.y) }.max() ?? 0
}

// 1. Entry: starts flat, visibly moves, pushes inward, then is exactly at rest in 500-700 ms.
do {
    var pointer = WaterPointer()
    let entry = pointer.move(to: CGPoint(x: 1, y: 48), in: size, at: 10)
    expect(entry?.direction == CGVector(dx: 1, dy: 0), "Entry from the left pushes right")
    var field = WaterField()
    if let entry { field.add(entry) }
    expect(shift(field, 10) == 0, "Entry starts without a jump")
    let peak = stride(from: 10, to: 10.7, by: 0.005).map { shift(field, $0) }.max() ?? 0
    expect(peak > 0.8, "Entry wobble is visible, peak \(peak)")
    expect((0.5...0.7).contains(field.settlesAt - 10), "Entry settles in 500-700 ms")
    expect(shift(field, field.settlesAt) == 0, "Rim returns exactly to rest")
    expect(shift(field, field.settlesAt + 60) == 0, "Rim stays at rest")
}

// 2. Every edge pushes inward.
do {
    let cases: [(CGPoint, CGVector)] = [
        (CGPoint(x: 239, y: 48), CGVector(dx: -1, dy: 0)),
        (CGPoint(x: 120, y: 1), CGVector(dx: 0, dy: 1)),
        (CGPoint(x: 120, y: 95), CGVector(dx: 0, dy: -1)),
    ]
    for (point, direction) in cases {
        var pointer = WaterPointer()
        expect(pointer.move(to: point, in: size, at: 0)?.direction == direction, "Inward from \(point)")
    }
}

// 3. Movement: follows travel, scales with pace, ignores rest and tremble.
do {
    var pointer = WaterPointer()
    _ = pointer.move(to: CGPoint(x: 40, y: 40), in: size, at: 0)
    expect(pointer.move(to: CGPoint(x: 40, y: 40), in: size, at: 1) == nil, "A resting pointer makes no ripple")
    expect(pointer.move(to: CGPoint(x: 44, y: 42), in: size, at: 2) == nil, "Tremble makes no ripple")
    let slow = pointer.move(to: CGPoint(x: 40, y: 60), in: size, at: 3)
    expect(slow?.direction == CGVector(dx: 0, dy: 1), "Ripple follows downward travel")
    expect(pointer.move(to: CGPoint(x: 90, y: 60), in: size, at: 3.05) == nil, "Ripples are rate limited")
    let fast = pointer.move(to: CGPoint(x: 140, y: 60), in: size, at: 3.1)
    expect(fast?.direction == CGVector(dx: 1, dy: 0), "Ripple follows rightward travel")
    expect((fast?.strength ?? 0) > (slow?.strength ?? 1), "Faster travel makes a stronger ripple")
}

// 4. The crest is taller ahead of the pointer than behind it.
do {
    let ripple = WaterRipple(origin: CGPoint(x: 120, y: 48), direction: CGVector(dx: 1, dy: 0),
                             strength: 1, start: 0, duration: 0.62)
    let times = Array(stride(from: 0.0, to: 0.62, by: 0.005))
    let ahead = times.map { abs(ripple.height(at: CGPoint(x: 180, y: 48), time: $0)) }.max() ?? 0
    let behind = times.map { abs(ripple.height(at: CGPoint(x: 60, y: 48), time: $0)) }.max() ?? 0
    expect(ahead > behind * 1.5, "Wave is directional: \(ahead) vs \(behind)")
    expect(ripple.height(at: CGPoint(x: 240, y: 48), time: 0.05) == 0, "The wave has to travel to reach the far edge")
}

// 5. Exit: smaller, single, settles.
do {
    var pointer = WaterPointer()
    expect(pointer.leave(at: 0) == nil, "No exit ripple without entry")
    let entry = pointer.move(to: CGPoint(x: 120, y: 2), in: size, at: 1)
    let exit = pointer.leave(at: 2)
    expect((exit?.strength ?? 1) < (entry?.strength ?? 0) / 2, "Exit ripple is small")
    expect(exit?.duration == 0.5, "Exit settles in 500 ms")
    expect(pointer.leave(at: 2.1) == nil, "Only one exit ripple")
    expect(pointer.move(to: CGPoint(x: 120, y: 2), in: size, at: 3)?.strength == entry?.strength, "Next entry is fresh")
    pointer.reset()
    expect(pointer.leave(at: 4) == nil, "Reset forgets the pointer")
}

// 6. Vigorous movement stays bounded, smooth and finite, then settles after the last event.
do {
    var pointer = WaterPointer()
    var field = WaterField()
    var before = rest
    var largest: CGFloat = 0, step: CGFloat = 0, most = 0, lastRipple = 0.0
    for frame in 0..<480 {
        let time = Double(frame) / 120
        if frame < 360 {
            let point = CGPoint(x: 120 + 110 * sin(time * 9), y: 48 + 40 * cos(time * 13))
            if let ripple = pointer.move(to: point, in: size, at: time) { field.add(ripple); lastRipple = time }
        } else if frame == 360, let ripple = pointer.leave(at: time) {
            field.add(ripple)
            lastRipple = time
        }
        let rim = WaterOutline(field: field, time: time).rim(in: rect)
        step = max(step, zip(rim, before).map { hypot($0.x - $1.x, $0.y - $1.y) }.max() ?? 0)
        largest = max(largest, shift(field, time))
        most = max(most, field.ripples.count)
        before = rim
    }
    expect(largest <= WaterField.maxHeight, "Displacement stays bounded: \(largest)")
    expect(step < 1, "No frame-to-frame jump: \(step)")
    expect(most <= WaterField.capacity, "Ripple count stays bounded: \(most)")
    expect(field.settlesAt - lastRipple <= 0.7, "Settles within 700 ms of the last event")
    expect(shift(field, lastRipple + 0.7) == 0, "Exactly at rest after movement")
}

// 7. A full field keeps live ripples; expired ones make room; calm is immediate.
do {
    var field = WaterField()
    func ripple(_ start: Double) -> WaterRipple {
        WaterRipple(origin: .zero, direction: CGVector(dx: 1, dy: 0), strength: 1, start: start, duration: 0.6)
    }
    for index in 0..<12 { field.add(ripple(Double(index) * 0.01)) }
    expect(field.ripples.count == WaterField.capacity, "Field stops at capacity")
    expect(field.ripples.first?.start == 0, "Live ripples are not evicted")
    field.add(ripple(5))
    expect(field.ripples.count == 1, "Expired ripples are pruned")
    field.calm()
    expect(field.isStill && shift(field, 5.1) == 0, "Calm is immediate")
}

// 8. The resting outline fills the tile, and degenerate sizes are safe.
do {
    let bounds = WaterOutline().path(in: rect).boundingRect
    expect(abs(bounds.width - size.width) < 0.3 && abs(bounds.height - size.height) < 0.3, "Outline fills the tile")
    expect(!WaterOutline().path(in: rect).contains(CGPoint(x: 2, y: 2)), "Corners are rounded")
    expect(WaterOutline().path(in: .zero).isEmpty, "An empty tile draws nothing")
    let tiny = WaterOutline(inset: 0.5).rim(in: CGRect(x: 0, y: 0, width: 4, height: 4))
    expect(tiny.allSatisfy { $0.x.isFinite && $0.y.isFinite }, "Tiny tiles stay finite")
}

print("SettingsWaterTests: \(Tally.passed) passed, \(Tally.failed) failed")
if Tally.failed > 0 { exit(1) }
