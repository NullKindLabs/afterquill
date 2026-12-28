import AudioToolbox
import AVFoundation
import Foundation

// Feeds synthetic audio through the real handoff code. Opens no microphone and needs no audio hardware.

nonisolated(unsafe) private var failures = 0
nonisolated(unsafe) private var checks = 0

private func expect(_ condition: Bool, _ message: String, line: Int = #line) {
    checks += 1
    if !condition {
        failures += 1
        print("FAIL [line \(line)]: \(message)")
    }
}

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T { with { $0 } }
    @discardableResult
    func with<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&stored)
    }
}

private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

/// Does what the I/O callback does after a successful render.
private func push(_ ring: CaptureRing, frames: Int, _ sample: (_ channel: Int, _ frame: Int) -> Float) {
    let list = UnsafeMutableAudioBufferListPointer(CaptureRing.scratchBuffers(ring.state, frames: frames))
    for channel in 0..<ring.state.pointee.channels {
        let out = list[channel].mData!.assumingMemoryBound(to: Float.self)
        for frame in 0..<frames { out[frame] = sample(channel, frame) }
    }
    CaptureRing.commitScratch(ring.state, frames: frames)
}

do {
    var budget = InputRestartBudget()
    for t in [0.0, 0.1, 0.2, 3.3, 3.4, 3.5] {
        expect(budget.allowChange(at: t), "Isolated profile changes recover after a stable interval")
    }
    expect(!budget.allowChange(at: 3.6) && budget.exhausted, "A format loop cannot renew its budget on a session restart")
}

do {
    var progress = InputProgress()
    for _ in 0..<3 { expect(!progress.stalled(frames: 0), "Allow Bluetooth to connect") }
    expect(progress.stalled(frames: 0), "Retry missing first buffer before the five second deadline")
    for frames in [160, 160, 320, 320] {
        expect(!progress.stalled(frames: frames), "An isolated late callback is not a stall")
    }
    expect(progress.stalled(frames: 320), "Recover a stopped driver before the listening watchdog")
}

// 1. Route policy.
do {
    typealias T = AudioInputTransport
    let cases: [(T?, T?, T?, Bool, String)] = [
        (nil, .builtIn, .builtIn, false, "built-in route stays on the standard engine"),
        (.builtIn, .builtIn, .builtIn, false, "selected built-in mic stays on the standard engine"),
        (.usb, .builtIn, .usb, false, "USB route stays on the standard engine"),
        (nil, nil, nil, false, "unknown route stays on the standard engine"),
        (.bluetooth, .builtIn, .builtIn, true, "selected Bluetooth mic"),
        (nil, .bluetooth, .builtIn, true, "Bluetooth default mic"),
        (.builtIn, .builtIn, .bluetooth, true, "Mac mic with Bluetooth output"),
        (.builtIn, .bluetooth, .bluetooth, true, "stand-in mic with a Bluetooth headset")
    ]
    for (selected, input, output, expected, name) in cases {
        expect(CaptureRoutePolicy.needsInputOnly(
            selectedInput: selected, defaultInput: input, defaultOutput: output
        ) == expected, name)
    }
}

// 2. Routing between engines.
private final class FakeEngine: AudioCaptureEngine, @unchecked Sendable {
    let log = Box<[String]>([])
    let applied = Box<UInt32?>(nil)
    let handler = Box<(@Sendable () -> Void)?>(nil)
    func setConfigurationChangeHandler(_ handler: @escaping @Sendable () -> Void) { self.handler.with { $0 = handler } }
    func removeConfigurationChangeHandler() { handler.with { $0 = nil } }
    func applyInputDevice(deviceID: UInt32) -> Int32 { applied.with { $0 = deviceID }; return 0 }
    func effectiveInputDeviceID() -> UInt32? { applied.value }
    func effectiveInputTransport() -> AudioInputTransport { .builtIn }
    func inputFormat() -> AudioStreamSpec? { AudioStreamSpec(sampleRate: 48_000, channelCount: 1) }
    func isRunning() -> Bool { log.value.last == "start" }
    func installTap(
        format: AudioStreamSpec,
        bufferHandler: @escaping @Sendable (UnsafeBufferPointer<Float>, AudioStreamSpec) -> Void
    ) throws { log.with { $0.append("tap") } }
    func removeTap() { log.with { $0.append("untap") } }
    func prepare() {}
    func start() throws { log.with { $0.append("start") } }
    func stop() { log.with { $0.append("stop") } }
}

do {
    let bluetooth = Box(false)
    let routeChecks = Box(0)
    let standard = Box<[FakeEngine]>([])
    let inputOnly = Box<[FakeEngine]>([])
    func makeRouter() -> RoutedCaptureEngine {
        RoutedCaptureEngine(
            makeStandard: { let e = FakeEngine(); standard.with { $0.append(e) }; return e },
            makeInputOnly: { let e = FakeEngine(); inputOnly.with { $0.append(e) }; return e },
            needsInputOnly: { _ in routeChecks.with { $0 += 1 }; return bluetooth.value }
        )
    }

    let unused = makeRouter()
    unused.setConfigurationChangeHandler {}
    unused.removeConfigurationChangeHandler()
    unused.removeTap()
    unused.stop()
    expect(!unused.isRunning() && standard.value.isEmpty && inputOnly.value.isEmpty, "teardown creates no engine")

    let changes = Box(0)
    let router = makeRouter()
    router.setConfigurationChangeHandler { changes.with { $0 += 1 } }
    _ = router.applyInputDevice(deviceID: 7)
    let format = router.inputFormat()!
    try router.installTap(format: format) { _, _ in }
    router.prepare()
    try router.start()
    expect(standard.value.count == 1 && inputOnly.value.isEmpty, "no Bluetooth: standard engine only")
    expect(routeChecks.value == 1, "one route check per start")
    expect(router.isRunning(), "forwards isRunning")

    // A headset connects. Nothing changes until the session rebuilds.
    bluetooth.with { $0 = true }
    _ = router.inputFormat()
    expect(inputOnly.value.isEmpty, "a running engine is not replaced")
    standard.value[0].handler.value?()
    expect(changes.value == 1, "configuration changes reach the session")
    router.removeTap()
    router.stop()
    expect(router.effectiveInputDeviceID() == 7, "the new engine keeps the selected microphone")
    try router.installTap(format: format) { _, _ in }
    try router.start()
    expect(inputOnly.value.count == 1 && inputOnly.value[0].isRunning(), "Bluetooth: input-only engine after the rebuild")
    expect(standard.value[0].handler.value == nil && !standard.value[0].isRunning(), "the old engine is detached")
    inputOnly.value[0].handler.value?()
    expect(changes.value == 2, "the new engine reports changes to the session")

    bluetooth.with { $0 = false }
    router.stop()
    _ = router.inputFormat()
    expect(standard.value.count == 1 && inputOnly.value.count == 1, "a session does not switch back")
}

// 3. The ring keeps every frame in order across wraps while another thread reads.
do {
    let ring = CaptureRing(channels: 2, capacity: 1000, maxFrames: 512)
    let total = 400_000
    let received = Box(0)
    let ordered = Box(true)
    let done = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 300)!
        var next = 0
        while true {
            ring.waitForChange()
            let closed = ring.status().closed
            while ring.read(into: buffer) {
                let data = buffer.floatChannelData!
                for i in 0..<Int(buffer.frameLength) {
                    if data[0][i] != Float(next) || data[1][i] != -Float(next) { ordered.with { $0 = false } }
                    next += 1
                }
                received.with { $0 = next }
            }
            if closed { break }
        }
        done.signal()
    }
    var sent = 0
    let deadline = DispatchTime.now() + 20
    while sent < total && DispatchTime.now() < deadline {
        let frames = min([64, 117, 480, 512][sent % 4], total - sent)
        // A real device has its own pace. Here, wait for space so that nothing is dropped.
        if sent + frames - received.value > 1000 - 300 {
            // A failed try-lock leaves frames unpublished until the next callback.
            // Keep that callback alive while the synthetic source is paused.
            CaptureRing.commitScratch(ring.state, frames: 0)
            usleep(10)
            continue
        }
        let base = sent
        let before = ring.state.pointee.io.pointee.written
        push(ring, frames: frames) { channel, frame in Float(base + frame) * (channel == 0 ? 1 : -1) }
        if ring.state.pointee.io.pointee.written != before { sent += frames }
    }
    ring.close()
    expect(done.wait(timeout: .now() + 20) == .success, "reader finishes after close")
    expect(received.value == total && ordered.value, "all \(total) frames arrive in order, got \(received.value)")
}

// 4. A stuck worker costs new frames, never the queued ones and never a wait.
do {
    let ring = CaptureRing(channels: 1, capacity: 100, maxFrames: 40)
    for block in 0..<5 { push(ring, frames: 40) { _, frame in Float(block * 40 + frame) } }
    let buffer = AVAudioPCMBuffer(
        pcmFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!, frameCapacity: 200
    )!
    expect(ring.read(into: buffer) && buffer.frameLength == 80 && buffer.floatChannelData![0][79] == 79, "overflow drops only new audio")

    // The I/O thread must not wait for the lock, and must publish later what it could not publish now.
    push(ring, frames: 10) { _, _ in 0 } // Learns the new read position.
    os_unfair_lock_lock(ring.state.pointee.lock)
    let pushed = DispatchSemaphore(value: 0)
    Thread.detachNewThread { push(ring, frames: 10) { _, _ in 1 }; pushed.signal() }
    let returned = pushed.wait(timeout: .now() + 2) == .success
    os_unfair_lock_unlock(ring.state.pointee.lock)
    expect(returned, "the I/O side does not wait for a held lock")
    push(ring, frames: 10) { _, _ in 2 }
    expect(ring.read(into: buffer) && buffer.frameLength == 30 && buffer.floatChannelData![0][15] == 1, "delayed frames go out with the next ones")
}

// 5. A headset changes from 48 kHz stereo to 16 kHz mono: one ordered 16 kHz stream.
do {
    let output = Box<[Float]>([])
    let specs = Box<[AudioStreamSpec]>([])
    let handler: CaptureRun.Handler = { samples, spec in
        usleep(200) // A slow consumer makes the runs overlap.
        output.with { $0.append(contentsOf: samples) }
        specs.with { if $0.last != spec { $0.append(spec) } }
    }
    func run(_ rate: Double, _ channels: Int) -> CaptureRun {
        CaptureRun(
            spec: AudioStreamSpec(sampleRate: rate, channelCount: channels),
            maxFrames: 4096, targetFormat: target, handler: handler
        )!
    }
    let first = run(48_000, 4)
    expect(first.spec.channelCount == 2, "more than two channels are capped at stereo")
    let second = run(16_000, 1)
    first.startDelivery(after: nil) { _ in }
    for _ in 0..<45 { push(first.ring, frames: 512) { _, _ in 0.25 } }
    first.finish(discardingRest: false)
    second.startDelivery(after: first) { _ in }
    for _ in 0..<20 { push(second.ring, frames: 320) { _, _ in 0.75 } }
    second.finish(discardingRest: false)
    expect(second.waitUntilFinished(atMost: 10), "both runs finish")

    let samples = output.value
    let expected = 45 * 512 / 3 + 20 * 320
    expect(abs(samples.count - expected) < 64, "duration survives the rate change: \(samples.count) vs \(expected)")
    let boundary = samples.firstIndex { $0 > 0.6 } ?? 0
    expect(boundary > 7000 && samples[boundary...].allSatisfy { $0 > 0.6 }, "audio stays in order across the change")
    expect(specs.value.map(\.sampleRate) == [48_000, 16_000], "each buffer reports its own format")
}

// 6. Teardown: a stopped run delivers nothing more, does not wait, and frees its memory.
do {
    let delivered = Box(0)
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    weak var leaked: CaptureRun?
    do {
        let run = CaptureRun(
            spec: AudioStreamSpec(sampleRate: 16_000, channelCount: 1), maxFrames: 512, targetFormat: target
        ) { _, _ in
            delivered.with { $0 += 1 }
            entered.signal()
            release.wait()
        }!
        leaked = run
        run.startDelivery(after: nil) { _ in }
        push(run.ring, frames: 160) { _, _ in 0.1 }
        entered.wait()
        for _ in 0..<10 { push(run.ring, frames: 512) { _, _ in 0.1 } }
        let start = Date()
        run.finish(discardingRest: true)
        expect(Date().timeIntervalSince(start) < 0.5, "stop does not wait for a blocked consumer")
        release.signal()
        expect(run.waitUntilFinished(atMost: 5), "worker exits")
        expect(delivered.value == 1, "nothing is delivered after stop")
    }
    for _ in 0..<200 where leaked != nil { usleep(10_000) }
    expect(leaked == nil, "a finished run is freed")
}

// 7. Repeated render errors ask for a restart once. A single error does not.
do {
    let troubles = Box(0)
    let run = CaptureRun(
        spec: AudioStreamSpec(sampleRate: 16_000, channelCount: 1), maxFrames: 512, targetFormat: target
    ) { _, _ in }!
    run.startDelivery(after: nil) { _ in troubles.with { $0 += 1 } }
    CaptureRing.recordFailure(run.ring.state)
    push(run.ring, frames: 160) { _, _ in 0 }
    usleep(50_000)
    expect(troubles.value == 0, "one failed render is ignored")
    for _ in 0..<10 { CaptureRing.recordFailure(run.ring.state); usleep(2_000) }
    run.finish(discardingRest: true)
    expect(run.waitUntilFinished(atMost: 5) && troubles.value == 1, "repeated failures are reported once")
}

// 8. Without a tap the engine refuses to start, before it opens any device.
do {
    let engine = InputOnlyCaptureEngine(targetSampleRate: 16_000)
    expect(!engine.isRunning(), "a new engine is idle")
    engine.removeTap()
    engine.stop()
    engine.stop()
    var refused = false
    do { try engine.start() } catch { refused = true }
    expect(refused && !engine.isRunning(), "start needs a tap")
}

// Short hardware callbacks at music and call rates must preserve duration.
for rate in [16_000, 44_100, 48_000] {
    let frames = rate / 100
    let received = Box<[Float]>([])
    let run = CaptureRun(
        spec: AudioStreamSpec(sampleRate: Double(rate), channelCount: 1),
        maxFrames: 512, targetFormat: target
    ) { samples, _ in
        received.with { $0.append(contentsOf: samples) }
    }!
    run.startDelivery(after: nil) { _ in fatalError("Unexpected input failure") }
    for block in 0..<50 {
        push(run.ring, frames: frames) { _, frame in
            0.25 * sin(2 * Float.pi * 220 * Float(block * frames + frame) / Float(rate))
        }
    }
    run.finish(discardingRest: false)
    expect(run.waitUntilFinished(atMost: 2), "Worker drained and stopped at \(rate) Hz")
    let audio = received.value
    expect((7800...8000).contains(audio.count), "Half a second at \(rate) Hz converts to about 8000 samples, got \(audio.count)")
    expect(audio.allSatisfy { $0.isFinite } && audio.contains { abs($0) > 0.1 }, "Converted audio retains signal")
}

print("InputOnlyCaptureTests: \(checks - failures) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
