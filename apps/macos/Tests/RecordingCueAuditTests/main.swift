import Foundation

@MainActor
private enum Tally {
    static var passed = 0
    static var failed = 0

    static func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        if condition() {
            passed += 1
            print("PASS  \(message)")
        } else {
            failed += 1
            print("FAIL [line \(line)]: \(message)")
        }
    }
}

private func readLE16(_ data: Data, at offset: Int) -> UInt16 {
    let b0 = UInt16(data[data.startIndex + offset])
    let b1 = UInt16(data[data.startIndex + offset + 1]) << 8
    return b0 | b1
}

private func readLE32(_ data: Data, at offset: Int) -> UInt32 {
    let b0 = UInt32(data[data.startIndex + offset])
    let b1 = UInt32(data[data.startIndex + offset + 1]) << 8
    let b2 = UInt32(data[data.startIndex + offset + 2]) << 16
    let b3 = UInt32(data[data.startIndex + offset + 3]) << 24
    return b0 | b1 | b2 | b3
}

private func ascii(_ data: Data, at offset: Int, count: Int) -> String {
    let start = data.startIndex + offset
    return String(decoding: data[start..<(start + count)], as: UTF8.self)
}

@MainActor
private func runCueWaveAuditTests() {
    let wav = RecordingCueWave.makeData()
    let wavAgain = RecordingCueWave.makeData()

    Tally.expect(wav == wavAgain, "RecordingCueWave.makeData() is deterministic byte-for-byte")
    Tally.expect(wav.count == 17_324, "WAV byte length is 44 header + 8640 PCM16 frames (17324 bytes)")
    Tally.expect(ascii(wav, at: 0, count: 4) == "RIFF", "RIFF chunk tag valid")
    Tally.expect(readLE32(wav, at: 4) == UInt32(wav.count - 8), "RIFF size matches payload")
    Tally.expect(ascii(wav, at: 8, count: 4) == "WAVE", "WAVE format tag valid")
    Tally.expect(ascii(wav, at: 12, count: 4) == "fmt ", "fmt chunk tag valid")
    Tally.expect(readLE32(wav, at: 16) == 16, "PCM fmt chunk size is 16")
    Tally.expect(readLE16(wav, at: 20) == 1, "audio format is uncompressed PCM (1)")
    Tally.expect(readLE16(wav, at: 22) == 1, "channel count is mono (1)")
    Tally.expect(readLE32(wav, at: 24) == 48_000, "sample rate is 48000 Hz")
    Tally.expect(readLE32(wav, at: 28) == 96_000, "byte rate is 96000 B/s")
    Tally.expect(readLE16(wav, at: 32) == 2, "block align is 2 bytes")
    Tally.expect(readLE16(wav, at: 34) == 16, "bit depth is 16 bits")
    Tally.expect(ascii(wav, at: 36, count: 4) == "data", "data chunk tag valid")
    Tally.expect(readLE32(wav, at: 40) == 17_280, "data chunk size is 17280 bytes (0.18 s at 48 kHz)")

    let frameCount = 8_640
    var maxAbs = 0
    var lastSample = 0
    for i in 0..<frameCount {
        let raw = Int(Int16(bitPattern: readLE16(wav, at: 44 + i * 2)))
        let mag = abs(raw)
        if mag > maxAbs { maxAbs = mag }
        if i == frameCount - 1 { lastSample = raw }
    }
    let peakNormalized = Double(maxAbs) / Double(Int16.max)
    // RecordingCue.playerVolume is 0.85 (copied from source constant; simulated, not AVAudioPlayer runtime).
    let effectivePeakWithPlayerVolume = peakNormalized * 0.85

    Tally.expect(peakNormalized > 0.22 && peakNormalized <= 0.24, "raw WAV peak normalized near 0.23 (~-12.8 dBFS)")
    Tally.expect(
        effectivePeakWithPlayerVolume > 0.18 && effectivePeakWithPlayerVolume < 0.21,
        "effective peak with playerVolume=0.85 stays well below clipping (~-14.2 dBFS)"
    )
    Tally.expect(lastSample == 0, "final sample fades cleanly to zero")
}

@MainActor
private func runSimulatedCueGateTests() {
    // 1. 20 simulated isolated short taps produce 0 cue fires.
    var isolatedCueCount = 0
    var gesture = DictationGesture()
    var gate = RecordingCueGate()
    for i in 0..<20 {
        let baseMs = i * 2_000
        let baseSec = Double(baseMs) / 1000.0
        _ = gesture.handle(.optionDown(atMs: baseMs))
        if gate.consume(sampleTime: baseSec + 0.05, gesture: gesture, clickStarted: false) {
            isolatedCueCount += 1
        }
        _ = gesture.handle(.optionUp(atMs: baseMs + 90))
        if gate.consume(sampleTime: baseSec + 0.10, gesture: gesture, clickStarted: false) {
            isolatedCueCount += 1
        }
        _ = gesture.handle(.tick(atMs: baseMs + 90 + gesture.config.doubleTapGapMs + 1))
    }
    Tally.expect(isolatedCueCount == 0, "simulated: 20 isolated short Option taps emit 0 cues")

    // 2. 20 simulated Option+key combinations produce 0 cue fires.
    var comboCueCount = 0
    for i in 0..<20 {
        let baseMs = 50_000 + i * 1_000
        let baseSec = Double(baseMs) / 1000.0
        _ = gesture.handle(.optionDown(atMs: baseMs))
        _ = gesture.handle(.optionCombination(atMs: baseMs + 40))
        if gate.consume(sampleTime: baseSec + 0.05, gesture: gesture, clickStarted: false) {
            comboCueCount += 1
        }
        _ = gesture.handle(.optionUp(atMs: baseMs + 80))
    }
    Tally.expect(comboCueCount == 0, "simulated: 20 Option combinations emit 0 cues")

    // 3. Simulated hold: silent while tentative, fires once on first buffer after threshold, silent on retries.
    var holdGesture = DictationGesture()
    var holdGate = RecordingCueGate()
    var holdCues = 0
    _ = holdGesture.handle(.optionDown(atMs: 1_000))
    holdGate.arm(at: 1.0)
    if holdGate.consume(sampleTime: 1.250, gesture: holdGesture, clickStarted: false) { holdCues += 1 }
    _ = holdGesture.handle(.tick(atMs: 1_251))
    if holdGate.consume(sampleTime: 1.300, gesture: holdGesture, clickStarted: false) { holdCues += 1 }
    if holdGate.consume(sampleTime: 1.450, gesture: holdGesture, clickStarted: false) { holdCues += 1 }
    if holdGate.consume(sampleTime: 1.800, gesture: holdGesture, clickStarted: false) { holdCues += 1 }
    Tally.expect(holdCues == 1, "simulated: hold fires cue once after threshold and stays silent on subsequent buffers")

    // 4. Simulated double-tap: first tap silent, hands-free latch fires once, stop tap silent.
    var hfGesture = DictationGesture()
    var hfGate = RecordingCueGate()
    var hfCues = 0
    _ = hfGesture.handle(.optionDown(atMs: 2_000))
    hfGate.arm(at: 2.0)
    _ = hfGesture.handle(.optionUp(atMs: 2_080))
    if hfGate.consume(sampleTime: 2.090, gesture: hfGesture, clickStarted: false) { hfCues += 1 }
    _ = hfGesture.handle(.optionDown(atMs: 2_180))
    hfGate.arm(at: 2.180)
    _ = hfGesture.handle(.optionUp(atMs: 2_250))
    if hfGate.consume(sampleTime: 2.400, gesture: hfGesture, clickStarted: false) { hfCues += 1 }
    if hfGate.consume(sampleTime: 2.600, gesture: hfGesture, clickStarted: false) { hfCues += 1 }
    _ = hfGesture.handle(.optionDown(atMs: 3_000))
    _ = hfGesture.handle(.optionUp(atMs: 3_080))
    if hfGate.consume(sampleTime: 3.090, gesture: hfGesture, clickStarted: false) { hfCues += 1 }
    Tally.expect(hfCues == 1, "simulated: double-tap hands-free fires cue once and stop tap stays silent")

    // 5. Simulated click/toggle start fires once on first buffer; cancel suppresses cue.
    var clickGate = RecordingCueGate()
    clickGate.arm(at: 4.0)
    Tally.expect(
        !clickGate.consume(sampleTime: 3.99, gesture: DictationGesture(), clickStarted: true),
        "simulated: buffer timestamped before arm does not fire click cue"
    )
    Tally.expect(
        clickGate.consume(sampleTime: 4.05, gesture: DictationGesture(), clickStarted: true)
            && !clickGate.consume(sampleTime: 4.10, gesture: DictationGesture(), clickStarted: true),
        "simulated: click/toggle fires cue once on first valid buffer"
    )
    clickGate.arm(at: 5.0)
    clickGate.cancel()
    Tally.expect(
        !clickGate.consume(sampleTime: 5.10, gesture: DictationGesture(), clickStarted: true),
        "simulated: cancelled click session never plays cue"
    )

    // 6. Documented gap in timestamp-only RecordingCueGate (motivation for A7 session-ID gating):
    //    If session 1's onLevel callback is preempted after releasing AudioRecorder's lock and
    //    reads ProcessInfo.processInfo.systemUptime after session 2 arms cueGate, the stale
    //    callback incorrectly satisfies `sampleTime >= armedAt` while session 2 has no buffer yet.
    var raceGesture = DictationGesture()
    var raceGate = RecordingCueGate()
    // Session 2 starts and arms at t = 10.000 s (before session 2 gets any buffer).
    _ = raceGesture.handle(.optionDown(atMs: 10_000))
    _ = raceGesture.handle(.tick(atMs: 10_251))
    raceGate.arm(at: 10.000)
    // Preempted session-1 callback finally reads systemUptime = 10.260 s and calls consume().
    let staleCallbackPassed = raceGate.consume(
        sampleTime: 10.260,
        gesture: raceGesture,
        clickStarted: false
    )
    Tally.expect(
        staleCallbackPassed,
        "reproduces gap: timestamp-only RecordingCueGate cannot reject a preempted session-1 callback stamped after session-2 arms"
    )
}

runCueWaveAuditTests()
runSimulatedCueGateTests()

print("\nRecordingCueAuditTests: \(Tally.passed) passed, \(Tally.failed) failed")
if Tally.failed > 0 {
    exit(1)
}
