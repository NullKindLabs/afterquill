import Accelerate
import AVFAudio
import Darwin
import Foundation
import os

private let sampleRate = 16_000
@MainActor private enum Tally {
    static var passed = 0
    static var failed = 0

    static func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        if condition() {
            passed += 1
        } else {
            failed += 1
            print("FAIL [line \(line)]: \(message)")
        }
    }
}

@MainActor private func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
    Tally.expect(condition(), message, line: line)
}

private func samples(seconds: Double) -> Int {
    Int((seconds * Double(sampleRate)).rounded())
}

private func appendTone(to buf: inout [Float], seconds: Double, amplitude: Float = 0.2, freq: Double = 220) {
    let count = samples(seconds: seconds)
    buf.reserveCapacity(buf.count + count)
    for i in 0..<count {
        let t = Double(i) / Double(sampleRate)
        buf.append(amplitude * Float(sin(2.0 * .pi * freq * t)))
    }
}

private func appendSilence(to buf: inout [Float], seconds: Double, noise: Float = 0.0) {
    let count = samples(seconds: seconds)
    buf.reserveCapacity(buf.count + count)
    if noise == 0 {
        buf.append(contentsOf: repeatElement(0, count: count))
        return
    }
    var seed: UInt32 = 0x1234_5678
    for _ in 0..<count {
        seed = seed &* 1_664_525 &+ 1_013_904_223
        let unit = Float(seed) / Float(UInt32.max) * 2.0 - 1.0
        buf.append(unit * noise)
    }
}

private func readLE16(_ data: Data, at offset: Int) -> UInt16 {
    UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
}

private func readLE32(_ data: Data, at offset: Int) -> UInt32 {
    UInt32(data[offset])
        | (UInt32(data[offset + 1]) << 8)
        | (UInt32(data[offset + 2]) << 16)
        | (UInt32(data[offset + 3]) << 24)
}

// 1. Short audio returns nil.
do {
    var buf: [Float] = []
    appendTone(to: &buf, seconds: 5.5)
    appendSilence(to: &buf, seconds: 0.8)
    expect(
        RecordingSegments.findStableSegmentEnd(in: buf) == nil,
        "Short capture (< 6.0s + 0.5s reserve) must return nil"
    )
}

// 2. Natural 300ms pause after >= 6s with >= 0.5s reserve emits cleanly inside the pause.
do {
    var buf: [Float] = []
    appendTone(to: &buf, seconds: 6.5)
    appendSilence(to: &buf, seconds: 0.4)
    appendTone(to: &buf, seconds: 0.6)
    let end = RecordingSegments.findStableSegmentEnd(in: buf)
    expect(end != nil, "Should emit at 400ms pause past 6s")
    if let end {
        expect(end >= samples(seconds: 6.65), "Should keep >= 150ms silence at end of segment, got \(end)")
        expect(end <= samples(seconds: 6.75), "Should keep >= 150ms silence before resumed speech, got \(end)")
        expect(buf.count - end >= samples(seconds: 0.50), "Should reserve >= 0.5s tail")
    }
    let seg = RecordingSegments.nextStableSegment(in: buf, after: 0)
    expect(seg?.count == end, "nextStableSegment length must match findStableSegmentEnd")
}

// 3. Exact 300ms pause emits at midpoint once reserve is met.
do {
    var buf: [Float] = []
    appendTone(to: &buf, seconds: 6.5)
    appendSilence(to: &buf, seconds: 0.30)
    appendTone(to: &buf, seconds: 0.50)
    let end = RecordingSegments.findStableSegmentEnd(in: buf)
    expect(end == samples(seconds: 6.65), "Exact 300ms pause should cut at 6.65s, got \(String(describing: end))")
}

// 4. Short breath pause (200ms < 300ms) must NOT trigger a cut.
do {
    var buf: [Float] = []
    appendTone(to: &buf, seconds: 7.0)
    appendSilence(to: &buf, seconds: 0.20)
    appendTone(to: &buf, seconds: 2.0)
    expect(
        RecordingSegments.findStableSegmentEnd(in: buf) == nil,
        "200ms pause is shorter than 300ms minimum and must not cut"
    )
}

// 5. Continuous speech past 12s produces NO hard speech cut.
do {
    var buf: [Float] = []
    appendTone(to: &buf, seconds: 15.0)
    expect(
        RecordingSegments.findStableSegmentEnd(in: buf) == nil,
        "Continuous speech without a 300ms pause must never hard-cut"
    )
}

// 6. Continuous speech past 12s cuts cleanly once a pause arrives.
do {
    var buf: [Float] = []
    appendTone(to: &buf, seconds: 14.0)
    appendSilence(to: &buf, seconds: 0.50)
    appendTone(to: &buf, seconds: 0.50)
    let end = RecordingSegments.findStableSegmentEnd(in: buf)
    expect(end != nil, "Overdue continuous speech should emit once a pause arrives")
    if let end {
        expect(end >= samples(seconds: 14.15) && end <= samples(seconds: 14.35), "Overdue cut should fall inside pause")
    }
}

// 7. Multiple pauses inside 6-12s picks the latest valid pause in [6s, 12s].
do {
    var buf: [Float] = []
    appendTone(to: &buf, seconds: 7.0)
    appendSilence(to: &buf, seconds: 0.40) // 7.0-7.4
    appendTone(to: &buf, seconds: 2.6)     // 7.4-10.0
    appendSilence(to: &buf, seconds: 0.40) // 10.0-10.4
    appendTone(to: &buf, seconds: 2.6)     // 10.4-13.0
    appendSilence(to: &buf, seconds: 0.40) // 13.0-13.4
    appendTone(to: &buf, seconds: 0.6)     // 13.4-14.0
    let end = RecordingSegments.findStableSegmentEnd(in: buf)
    expect(end != nil, "Should select a pause in [6s, 12s]")
    if let end {
        expect(end >= samples(seconds: 10.15) && end <= samples(seconds: 10.25), "Should pick latest pause in [6s, 12s], got \(Double(end) / Double(sampleRate))s")
    }
}

// 8. Reserve and trailing-silence guard while still paused.
do {
    var buf: [Float] = []
    appendTone(to: &buf, seconds: 6.5)
    appendSilence(to: &buf, seconds: 0.60) // total 7.1s -> maxCutEnd 6.6s < 6.65s
    expect(
        RecordingSegments.findStableSegmentEnd(in: buf) == nil,
        "Must wait until trailing silence and 0.5s reserve are both satisfied"
    )
    appendSilence(to: &buf, seconds: 0.10) // total 7.2s -> maxCutEnd 6.7s >= 6.65s
    let end = RecordingSegments.findStableSegmentEnd(in: buf)
    expect(end != nil, "Should emit once 0.15s trailing silence + 0.5s reserve exist")
    if let end {
        expect(end >= samples(seconds: 6.65) && end <= samples(seconds: 6.70), "Cut should stay in [6.65s, 6.70s]")
    }
}

// 9. Sequential polling consumes contiguous non-overlapping chunks.
do {
    var buf: [Float] = []
    appendTone(to: &buf, seconds: 6.5)
    appendSilence(to: &buf, seconds: 0.5)  // pause 1: 6.5-7.0
    appendTone(to: &buf, seconds: 6.5)     // 7.0-13.5
    appendSilence(to: &buf, seconds: 0.5)  // pause 2: 13.5-14.0
    appendTone(to: &buf, seconds: 0.6)     // 14.0-14.6

    var offset = 0
    guard let seg1 = RecordingSegments.nextStableSegment(in: buf, after: offset) else {
        fatalError("Expected first segment")
    }
    expect(seg1 == Array(buf[0..<seg1.count]), "First segment must match prefix")
    offset += seg1.count

    guard let seg2 = RecordingSegments.nextStableSegment(in: buf, after: offset) else {
        fatalError("Expected second segment")
    }
    expect(seg2 == Array(buf[offset..<(offset + seg2.count)]), "Second segment must match slice after offset")
    offset += seg2.count

    expect(
        RecordingSegments.nextStableSegment(in: buf, after: offset) == nil,
        "Remaining short tail should return nil"
    )
    expect(buf.count - offset >= samples(seconds: 0.50), "Reserved tail remains >= 0.5s")
}

// 10. Pure silence and leading-silence-only do not emit.
do {
    var pureSilence: [Float] = []
    appendSilence(to: &pureSilence, seconds: 9.0)
    expect(RecordingSegments.findStableSegmentEnd(in: pureSilence) == nil, "Pure silence must return nil")

    var leadingSilence: [Float] = []
    appendSilence(to: &leadingSilence, seconds: 7.0)
    appendTone(to: &leadingSilence, seconds: 1.0)
    expect(
        RecordingSegments.findStableSegmentEnd(in: leadingSilence) == nil,
        "Must not emit a pure-silence leading segment when speech only began at 7s"
    )
}

// 11. Room-tone pause is detected; continuous quiet speech is not cut.
do {
    var buf: [Float] = []
    appendTone(to: &buf, seconds: 6.5, amplitude: 0.18)
    appendSilence(to: &buf, seconds: 0.40, noise: 0.010)
    appendTone(to: &buf, seconds: 0.60, amplitude: 0.18)
    expect(
        RecordingSegments.findStableSegmentEnd(in: buf) != nil,
        "Quiet room-tone pause should be detected as silence"
    )

    var quietContinuous: [Float] = []
    // Amplitude 0.017 sine -> RMS ~ 0.012 (at silence threshold), no real speech above minSpeechRMS.
    appendTone(to: &quietContinuous, seconds: 9.0, amplitude: 0.017)
    expect(
        RecordingSegments.findStableSegmentEnd(in: quietContinuous) == nil,
        "Continuous low-level audio must not emit a cut"
    )
}

// 12. Silence spanning across minSegmentSeconds cuts cleanly inside [min, pauseEnd - leading].
do {
    var buf: [Float] = []
    appendTone(to: &buf, seconds: 5.8)
    appendSilence(to: &buf, seconds: 0.70) // 5.8-6.5
    appendTone(to: &buf, seconds: 0.60)    // 6.5-7.1
    let end = RecordingSegments.findStableSegmentEnd(in: buf)
    expect(end != nil, "Pause spanning across 6.0s should be usable")
    if let end {
        expect(end >= samples(seconds: 6.0) && end <= samples(seconds: 6.35), "Cut should stay within [6.0s, 6.35s]")
    }
}

// 13. Single-frame click in silence does not trigger speech emission.
do {
    var buf: [Float] = []
    appendSilence(to: &buf, seconds: 3.0)
    buf.append(contentsOf: repeatElement(Float(0.5), count: 160)) // 10ms click
    appendSilence(to: &buf, seconds: 6.0)
    expect(
        RecordingSegments.findStableSegmentEnd(in: buf) == nil,
        "A brief click during silence must not count as speech"
    )
}

// PauseTracker: only the room after the last word counts as quiet.
private func room(seconds: Double, level: Float = 0.0012, seed: UInt64 = 1) -> [Float] {
    var state = seed
    return (0..<samples(seconds: seconds)).map { _ in
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return (Float(state >> 40) / Float(1 << 24) * 2 - 1) * level * 1.732
    }
}

private func tracked(_ audio: [Float], chunk: Int = 320) -> PauseTracker {
    var tracker = PauseTracker()
    for start in stride(from: 0, to: audio.count, by: chunk) {
        tracker.append(audio[start..<min(start + chunk, audio.count)])
    }
    return tracker
}

/// 1.5 s of a loud vowel in a room, a pause, and `tail` from second 2.7 on.
private func recording(tail: (Int) -> Float = { _ in 0 }, noise: Float = 0.0012) -> [Float] {
    var audio = room(seconds: 4, level: noise)
    for i in 0..<samples(seconds: 1.5) {
        let t = Double(i) / Double(sampleRate)
        audio[samples(seconds: 0.5) + i] += Float(0.1 * sin(2 * .pi * 220 * t) + 0.05 * sin(2 * .pi * 1_100 * t))
    }
    for i in samples(seconds: 2.7)..<samples(seconds: 3) { audio[i] += tail(i) }
    return audio
}

do {
    let afterSpeech = samples(seconds: 2.1)
    let quiet = tracked(recording())
    expect(quiet.count == samples(seconds: 4), "Every sample is counted")
    expect(quiet.isQuiet(from: afterSpeech), "Room noise after the last word is quiet")
    expect(!quiet.isQuiet(from: samples(seconds: 1.9)), "The end of the last word is not quiet")
    expect(quiet.hasSpeech(from: 0), "The vowel is speech")
    expect(!quiet.hasSpeech(from: afterSpeech), "Room noise is not speech")
    expect(!quiet.isQuiet(from: samples(seconds: 4) - 100), "Too little audio to judge is not quiet")
    expect(tracked(recording(noise: 0)).isQuiet(from: afterSpeech), "Digital silence is quiet")
    expect(
        tracked(recording(), chunk: 1_601).isQuiet(from: afterSpeech),
        "The size of the audio buffers does not matter"
    )

    // 40 dB below the vowel, and not louder than the room.
    let vowel = tracked(recording(tail: { 0.0015 * Float(sin(2 * .pi * 300 * Double($0) / 16_000)) }))
    expect(!vowel.isQuiet(from: afterSpeech), "A very soft last word is not quiet")
    var hiss = room(seconds: 1, level: 0.002, seed: 9)
    for i in stride(from: hiss.count - 1, to: 0, by: -1) { hiss[i] -= hiss[i - 1] }
    let breath = tracked(recording(tail: { hiss[$0 % hiss.count] }))
    expect(!breath.isQuiet(from: afterSpeech), "A breathy last sound is not quiet")
    let click = tracked(recording(tail: { $0 < samples(seconds: 2.705) ? 0.02 : 0 }))
    expect(!click.isQuiet(from: afterSpeech), "Even a short click is not quiet")

    // Speech that is still going on when the recording ends.
    let cut = Array(recording(tail: { 0.002 * Float(sin(2 * .pi * 900 * Double($0) / 16_000)) }).prefix(samples(seconds: 2.73)))
    expect(!tracked(cut).isQuiet(from: afterSpeech), "The onset of a word in the last frame is not quiet")
    expect(!tracked(room(seconds: 0.4)).isQuiet(from: 0), "No judgement before the room is known")
}

// AudioRecorder.audio(from:) never reads outside the recording.
do {
    expect(AudioRecorder().audio(from: 0).isEmpty, "Idle recorder has no audio")
    expect(AudioRecorder().audio(from: 1_000).isEmpty, "An offset past the end gives no audio")
}

// 14. Invalid offsets return nil.
do {
    var buf: [Float] = []
    appendTone(to: &buf, seconds: 6.5)
    appendSilence(to: &buf, seconds: 0.5)
    appendTone(to: &buf, seconds: 0.5)
    expect(RecordingSegments.findStableSegmentEnd(in: buf, after: -1) == nil, "Negative offset returns nil")
    expect(RecordingSegments.findStableSegmentEnd(in: buf, after: buf.count) == nil, "Offset == count returns nil")
    expect(RecordingSegments.findStableSegmentEnd(in: buf, after: buf.count + 100) == nil, "Offset > count returns nil")
}

// Engine teardown runs in the background, in order, and a new capture can wait for it.
do {
    let queue = DispatchQueue(label: "teardown-test")
    let teardown = EngineTeardown()
    expect(teardown.wait(atMost: 0), "Nothing pending must not block a new capture")

    let gate = DispatchSemaphore(value: 0)
    let order = OSAllocatedUnfairLock(initialState: [Int]())
    teardown.run(on: queue) { gate.wait(); order.withLock { $0.append(1) } }
    teardown.run(on: queue) { order.withLock { $0.append(2) } }
    expect(order.withLock { $0.isEmpty }, "run must return before the teardown finishes")
    expect(!teardown.wait(atMost: 0.05), "wait must give up on a stuck teardown")
    gate.signal()
    expect(teardown.wait(atMost: 5), "wait must return once teardown is done")
    expect(order.withLock { $0 } == [1, 2], "Teardowns must run in order")
}

// 15. AudioRecorder API & private temporary WAV writing (no microphone needed).
do {
    let recorder = AudioRecorder()
    expect(recorder.nextStableSegment(after: 0) == nil, "Idle recorder returns nil segment")

    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("afterquill-seg-tests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let pcmSamples: [Float] = [0.0, 0.5, -0.5, 2.0, -2.0]
    let url = try recorder.writeSegment(pcmSamples, in: tmpDir)
    var st = stat()
    let statResult = url.path.withCString { stat($0, &st) }
    expect(statResult == 0, "Segment WAV file must exist on disk")
    expect((st.st_mode & 0o777) == 0o600, "Segment WAV must have 0600 permissions, got \(String(st.st_mode & 0o777, radix: 8))")

    let data = try Data(contentsOf: url)
    expect(data.count == 44 + pcmSamples.count * 2, "WAV size must be header + PCM16 bytes")
    expect(String(decoding: data[0..<4], as: UTF8.self) == "RIFF", "RIFF header present")
    expect(String(decoding: data[8..<12], as: UTF8.self) == "WAVE", "WAVE header present")
    expect(readLE16(data, at: 22) == 1, "Mono channel")
    expect(readLE32(data, at: 24) == 16_000, "16 kHz sample rate")
    expect(readLE16(data, at: 34) == 16, "16-bit PCM")
    expect(readLE32(data, at: 40) == UInt32(pcmSamples.count * 2), "Data chunk byte count")
    expect(Int16(bitPattern: readLE16(data, at: 44)) == 0, "Sample 0 == 0")
    expect(Int16(bitPattern: readLE16(data, at: 50)) == 32_767, "Positive clipping clamped to Int16.max")
    expect(Int16(bitPattern: readLE16(data, at: 52)) == -32_767, "Negative clipping clamped")

    var emptyThrew = false
    do {
        _ = try recorder.writeSegment([], in: tmpDir)
    } catch let error as NSError {
        emptyThrew = error.domain == "HewnAudio" && error.code == 2
    }
    expect(emptyThrew, "Empty writeSegment must throw HewnAudio code 2")

    var stopDefaultThrew = false
    do {
        _ = try recorder.writeRecording(recorder.stopCapture(), in: tmpDir)
    } catch let error as NSError {
        stopDefaultThrew = error.domain == "HewnAudio" && error.code == 2
    }
    expect(stopDefaultThrew, "writeRecording default droppingFirst=0 throws code 2 when idle")

    var stopDropThrew = false
    do {
        _ = try recorder.writeRecording(recorder.stopCapture(), in: tmpDir, droppingFirst: 1234)
    } catch let error as NSError {
        stopDropThrew = error.domain == "HewnAudio" && error.code == 2
    }
    expect(stopDropThrew, "writeRecording(in:droppingFirst:) throws code 2 when idle")
}

// 16. PCM16 WAV encoder matches reference byte-for-byte across edge floats, empty slices,
// nonzero slice offsets, varied waveforms, and sample rates.
do {
    func referenceEncodePCM16Wav(samples: ArraySlice<Float>, sampleRate: Int) -> Data {
        let numSamples = samples.count
        let dataSize = UInt32(numSamples * 2)
        let fileSize = UInt32(36) + dataSize
        var data = Data(capacity: Int(44 + dataSize))

        func appendASCII(_ s: String) {
            data.append(contentsOf: s.utf8)
        }
        func appendU32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendU16(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        appendASCII("RIFF")
        appendU32(fileSize)
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendU32(16)
        appendU16(1)
        appendU16(1)
        appendU32(UInt32(sampleRate))
        appendU32(UInt32(sampleRate * 2))
        appendU16(2)
        appendU16(16)
        appendASCII("data")
        appendU32(dataSize)

        for s in samples {
            let clamped = max(-1.0, min(1.0, s))
            let i16 = Int16(clamped * 32767.0).littleEndian
            withUnsafeBytes(of: i16) { data.append(contentsOf: $0) }
        }
        return data
    }

    let edgeSamples: [Float] = [
        0.0, -0.0, 1.0, -1.0, 1.00001, -1.00001, 2.0, -2.0, 1000.0, -1000.0,
        .infinity, -.infinity, .nan, -.nan,
        0.5, -0.5, 0.25, -0.25, 0.1234567, -0.1234567,
        0.99999, -0.99999, 1.0 / 32767.0, -1.0 / 32767.0,
        1.5 / 32767.0, -1.5 / 32767.0, 32766.9 / 32767.0, -32766.9 / 32767.0,
        .leastNormalMagnitude, -.leastNormalMagnitude, .leastNonzeroMagnitude, -.leastNonzeroMagnitude
    ]
    var padded = [Float](repeating: 0.77, count: 17)
    padded.append(contentsOf: edgeSamples)
    padded.append(contentsOf: [Float](repeating: -0.77, count: 19))

    let emptySlice: ArraySlice<Float> = []
    let emptyData = AudioRecorder.encodePCM16Wav(samples: emptySlice, sampleRate: 16_000)
    expect(emptyData.count == 44, "Empty WAV must contain exact 44-byte header")
    expect(emptyData == referenceEncodePCM16Wav(samples: emptySlice, sampleRate: 16_000), "Empty WAV matches reference")
    expect(
        AudioRecorder.encodePCM16Wav(samples: padded[17..<17], sampleRate: 16_000)
            == referenceEncodePCM16Wav(samples: padded[17..<17], sampleRate: 16_000),
        "Empty nonzero-offset slice matches reference"
    )

    let edgeWav = AudioRecorder.encodePCM16Wav(samples: edgeSamples[...], sampleRate: 16_000)
    expect(edgeWav == referenceEncodePCM16Wav(samples: edgeSamples[...], sampleRate: 16_000), "Edge floats match reference")
    expect(Int16(bitPattern: readLE16(edgeWav, at: 44 + 12 * 2)) == 32_767, "NaN clamps to +32767 matching original min/max order")
    expect(Int16(bitPattern: readLE16(edgeWav, at: 44 + 14 * 2)) == 16_383, "+0.5 truncates toward zero to 16383")
    expect(Int16(bitPattern: readLE16(edgeWav, at: 44 + 15 * 2)) == -16_383, "-0.5 truncates toward zero to -16383")

    let offsetEdgeSlice = padded[17..<(17 + edgeSamples.count)]
    expect(
        AudioRecorder.encodePCM16Wav(samples: offsetEdgeSlice, sampleRate: 16_000)
            == referenceEncodePCM16Wav(samples: offsetEdgeSlice, sampleRate: 16_000),
        "Odd-offset edge slice matches reference"
    )

    for sr in [8_000, 16_000, 44_100, 48_000] {
        expect(
            AudioRecorder.encodePCM16Wav(samples: edgeSamples[...], sampleRate: sr)
                == referenceEncodePCM16Wav(samples: edgeSamples[...], sampleRate: sr),
            "Sample rate \(sr) header and payload match reference"
        )
    }

    var synthetic: [Float] = []
    synthetic.reserveCapacity(12_000)
    appendTone(to: &synthetic, seconds: 0.25, amplitude: 0.8, freq: 440)
    appendSilence(to: &synthetic, seconds: 0.10, noise: 0.02)
    appendSilence(to: &synthetic, seconds: 0.15, noise: 1.5)
    synthetic.append(contentsOf: [Float](repeating: 0.3333333, count: 500))
    synthetic.append(contentsOf: (0..<500).map { $0 % 2 == 0 ? Float(1.0) : Float(-1.0) })
    synthetic.append(contentsOf: [0.0, 1.2, -1.2, 0.0, -0.0, 0.75, -0.75])

    for slice in [synthetic[...], synthetic[1...2], synthetic[123..<7_654], synthetic[4_001...]] {
        expect(
            AudioRecorder.encodePCM16Wav(samples: slice, sampleRate: 16_000)
                == referenceEncodePCM16Wav(samples: slice, sampleRate: 16_000),
            "Synthetic slice [\(slice.startIndex)..<\(slice.endIndex)] matches reference"
        )
    }

    let recorder = AudioRecorder()
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("afterquill-wav-tests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let drop = 333
    let url = try recorder.writeRecording(synthetic, in: tmpDir, droppingFirst: drop)
    var st = stat()
    expect(url.path.withCString { stat($0, &st) } == 0, "writeRecording WAV exists")
    expect((st.st_mode & 0o777) == 0o600, "writeRecording WAV keeps 0600 permissions")
    let diskData = try Data(contentsOf: url)
    expect(
        diskData == referenceEncodePCM16Wav(samples: synthetic[drop...], sampleRate: 16_000),
        "writeRecording(droppingFirst:) on-disk bytes match reference"
    )

    // Multi-chunk streaming WAV (> 32,768 samples) matches reference byte-for-byte with 0600 mode.
    var longAudio: [Float] = []
    appendTone(to: &longAudio, seconds: 2.2, amplitude: 0.7, freq: 330)
    appendSilence(to: &longAudio, seconds: 2.2, noise: 0.03)
    longAudio.append(contentsOf: [1.5, -1.5, 0.0, .nan, .infinity, -.infinity, 0.25, -0.25])
    var longPieces: [ArraySlice<Float>] = []
    var p = 0
    for step in [16_000, 16_000, 17_111, 12_345, 8_952] where p < longAudio.count {
        let end = min(longAudio.count, p + step)
        longPieces.append(longAudio[p..<end])
        p = end
    }
    if p < longAudio.count { longPieces.append(longAudio[p...]) }
    let chunked = AudioChunkSlice(pieces: longPieces)
    expect(chunked.count == longAudio.count, "AudioChunkSlice preserves total count")
    expect(
        chunked.toArray().map(\.bitPattern) == longAudio.map(\.bitPattern),
        "AudioChunkSlice.toArray matches source bit-for-bit"
    )
    expect(
        chunked.dropFirst(16_333).toArray().map(\.bitPattern) == Array(longAudio.dropFirst(16_333)).map(\.bitPattern),
        "AudioChunkSlice.dropFirst crosses chunk boundary bit-for-bit"
    )
    expect(chunked.dropFirst(chunked.count).isEmpty, "AudioChunkSlice.dropFirst(count) is empty")
    expect(chunked.contains(from: longAudio.count - 8, where: { $0 == 1.5 }), "AudioChunkSlice.contains finds value near end")
    expect(!chunked.contains(from: longAudio.count - 4, where: { $0 == 1.5 }), "AudioChunkSlice.contains respects offset")

    let streamedURL = try recorder.writeRecording(chunked, in: tmpDir, droppingFirst: 15_999)
    var stStream = stat()
    expect(streamedURL.path.withCString { stat($0, &stStream) } == 0, "Streamed WAV exists")
    expect((stStream.st_mode & 0o777) == 0o600, "Streamed WAV keeps 0600 permissions")
    let streamedData = try Data(contentsOf: streamedURL)
    expect(
        streamedData == referenceEncodePCM16Wav(samples: longAudio[15_999...], sampleRate: 16_000),
        "Streamed multi-chunk WAV matches reference byte-for-byte"
    )
    let segURL = try recorder.writeSegment(chunked, in: tmpDir)
    let segData = try Data(contentsOf: segURL)
    expect(
        segData == referenceEncodePCM16Wav(samples: longAudio[...], sampleRate: 16_000),
        "Streamed writeSegment(AudioChunkSlice) matches reference byte-for-byte"
    )
}

// 17. Chunked RecordingSegments matches contiguous array across aligned and straddling offsets.
do {
    var buf: [Float] = []
    appendTone(to: &buf, seconds: 6.5)
    appendSilence(to: &buf, seconds: 0.45)
    appendTone(to: &buf, seconds: 7.0)
    appendSilence(to: &buf, seconds: 0.40)
    appendTone(to: &buf, seconds: 1.0)
    var pieces: [ArraySlice<Float>] = []
    let chunkSize = 16_000
    for s in stride(from: 0, to: buf.count, by: chunkSize) {
        pieces.append(buf[s..<min(buf.count, s + chunkSize)])
    }
    let chunked = AudioChunkSlice(pieces: pieces)
    for offset in [0, 333, 15_900, 16_000, 31_950, 100_000, buf.count - 1, buf.count, buf.count + 100, -1] {
        expect(
            RecordingSegments.findStableSegmentEnd(in: chunked, after: offset)
                == RecordingSegments.findStableSegmentEnd(in: buf, after: offset),
            "Chunked findStableSegmentEnd matches contiguous at offset \(offset)"
        )
    }
    // Irregular piece boundaries that split 320-sample frames.
    var oddPieces: [ArraySlice<Float>] = []
    var cursor = 0
    var strideLen = 197
    while cursor < buf.count {
        let end = min(buf.count, cursor + strideLen)
        oddPieces.append(buf[cursor..<end])
        cursor = end
        strideLen = (strideLen == 197) ? 16_013 : 197
    }
    let oddChunked = AudioChunkSlice(pieces: oddPieces)
    for offset in [0, 123, 16_000, 110_000] {
        expect(
            RecordingSegments.findStableSegmentEnd(in: oddChunked, after: offset)
                == RecordingSegments.findStableSegmentEnd(in: buf, after: offset),
            "Odd-boundary chunked findStableSegmentEnd matches contiguous at offset \(offset)"
        )
    }
}

// 18. Differential check: PauseTracker matches reference implementation across varied chunks and dropping noise floor.
do {
    struct ReferencePauseTracker {
        static let hop = 160, frame = 512
        static let bands = [6..<26, 26..<64, 64..<128, 128..<240]
        static let limits: [(frames: Int, margin: Float)] = [(1, 4.5), (8, 2.5), (20, 2)]
        static let lowestFloor = SIMD4<Float>(repeating: 3e-9)
        static let settling = 30
        final class Transform: @unchecked Sendable {
            let fft = vDSP.FFT(log2n: 9, radix: .radix2, ofType: DSPSplitComplex.self)!
        }
        var count = 0
        var pending: [Float] = []
        var lastFrame: [Float] = []
        var sums = [SIMD4<Double>.zero]
        var floor = SIMD4<Float>(repeating: .infinity)
        let transform = Transform()
        let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: frame, isHalfWindow: false)
        var frames: Int { sums.count - 1 }
        func average(_ c: Int, upTo end: Int) -> SIMD4<Float> { SIMD4<Float>((sums[end] - sums[end - c]) / Double(c)) }
        mutating func append(_ samples: some Collection<Float>) {
            count += samples.count
            lastFrame = Array((lastFrame + samples.suffix(Self.frame)).suffix(Self.frame))
            pending.append(contentsOf: samples)
            var start = 0
            while start + Self.frame <= pending.count {
                let bands = bandEnergy(pending[start..<start + Self.frame])
                sums.append(sums.last! + SIMD4<Double>(bands))
                let averaged = Self.limits.last!.frames
                if frames >= Self.settling + averaged {
                    floor = pointwiseMin(floor, pointwiseMax(average(averaged, upTo: frames), Self.lowestFloor))
                }
                start += Self.hop
            }
            pending.removeFirst(start)
        }
        func isQuiet(from start: Int) -> Bool {
            guard floor.x.isFinite, start >= 0, count - start >= Self.frame else { return false }
            let first = start / Self.hop
            for (length, margin) in Self.limits where first + length <= frames {
                for end in (first + length)...frames where any(average(length, upTo: end) .> floor * margin) { return false }
            }
            return all(bandEnergy(lastFrame[...]) .<= floor * Self.limits[0].margin)
        }
        func hasSpeech(from start: Int) -> Bool {
            guard floor.x.isFinite else { return false }
            var loud = 0
            for end in stride(from: start / Self.hop + 1, through: frames, by: 1) where any(average(1, upTo: end) .> floor * 20) {
                loud += 1
                if loud == 5 { return true }
            }
            return false
        }
        func bandEnergy(_ samples: ArraySlice<Float>) -> SIMD4<Float> {
            let input = vDSP.multiply(samples, window)
            var real = [Float](repeating: 0, count: Self.frame / 2), imaginary = real, power = real
            real.withUnsafeMutableBufferPointer { real in
                imaginary.withUnsafeMutableBufferPointer { imaginary in
                    var split = DSPSplitComplex(realp: real.baseAddress!, imagp: imaginary.baseAddress!)
                    input.withUnsafeBytes { vDSP.convert(interleavedComplexVector: Array($0.bindMemory(to: DSPComplex.self)), toSplitComplexVector: &split) }
                    transform.fft.forward(input: split, output: &split)
                    vDSP.squareMagnitudes(split, result: &power)
                }
            }
            var bands = SIMD4<Float>.zero
            for (i, band) in Self.bands.enumerated() { bands[i] = vDSP.sum(power[band]) }
            return bands / (4 * Float(Self.frame * Self.frame) * 0.375 / 2)
        }
    }

    var dropping = room(seconds: 12, level: 0.004, seed: 42)
    for i in samples(seconds: 0.5)..<samples(seconds: 2.0) {
        let t = Double(i) / Double(sampleRate)
        dropping[i] += Float(0.1 * sin(2 * .pi * 240 * t) + 0.05 * sin(2 * .pi * 1200 * t))
    }
    for seg in 2..<12 {
        let scale = powf(0.75, Float(seg - 1))
        for i in samples(seconds: Double(seg))..<samples(seconds: Double(seg + 1)) {
            dropping[i] *= scale
        }
    }
    // Add a soft word late during the quieter room.
    for i in samples(seconds: 9.0)..<samples(seconds: 9.2) {
        dropping[i] += Float(0.004 * sin(2 * .pi * 600 * Double(i) / Double(sampleRate)))
    }

    for chunk in [341, 800, 1_601] {
        var fast = PauseTracker()
        var ref = ReferencePauseTracker()
        var mismatches = 0
        for s in stride(from: 0, to: dropping.count, by: chunk) {
            let slice = dropping[s..<min(dropping.count, s + chunk)]
            fast.append(slice)
            ref.append(slice)
            for offset in [0, samples(seconds: 2.2), samples(seconds: 5.0), max(0, fast.count - 3680), fast.count - 200] {
                if fast.isQuiet(from: offset) != ref.isQuiet(from: offset) { mismatches += 1 }
                if fast.hasSpeech(from: offset) != ref.hasSpeech(from: offset) { mismatches += 1 }
            }
        }
        expect(mismatches == 0, "PauseTracker matches reference across dropping floor (chunk=\(chunk)), mismatches=\(mismatches)")
    }
}

// 19. TapConverter scoped borrowed pointers match baseline converter across passthrough,
// alternating frame sizes, and 16/44.1/48 kHz mono/stereo format changes.
do {
    final class ReferenceTapConverter {
        private let targetFormat: AVAudioFormat
        private var converter: AVAudioConverter?
        private var inputFormat: AVAudioFormat?

        init(targetFormat: AVAudioFormat) {
            self.targetFormat = targetFormat
        }

        func convert(_ buffer: AVAudioPCMBuffer) -> [Float] {
            let format = buffer.format
            guard buffer.frameLength > 0, format.sampleRate > 0, format.channelCount > 0 else {
                return []
            }
            if format.commonFormat == .pcmFormatFloat32,
               format.channelCount == 1,
               format.sampleRate == targetFormat.sampleRate,
               let ch = buffer.floatChannelData?[0] {
                return Array(UnsafeBufferPointer(start: ch, count: Int(buffer.frameLength)))
            }
            let activeConverter: AVAudioConverter?
            if let existing = converter,
               let cachedFormat = inputFormat,
               cachedFormat.sampleRate == format.sampleRate,
               cachedFormat.channelCount == format.channelCount,
               cachedFormat.commonFormat == format.commonFormat,
               cachedFormat.isInterleaved == format.isInterleaved {
                activeConverter = existing
            } else {
                let created = AVAudioConverter(from: format, to: targetFormat)
                converter = created
                inputFormat = created == nil ? nil : format
                activeConverter = created
            }
            guard let activeConverter else { return [] }
            let ratio = targetFormat.sampleRate / format.sampleRate
            guard ratio.isFinite, ratio > 0 else { return [] }
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 32)
            guard capacity > 0,
                  let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
                return []
            }
            var provided = false
            var error: NSError?
            activeConverter.convert(to: outBuffer, error: &error) { _, outStatus in
                if provided {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                provided = true
                outStatus.pointee = .haveData
                return buffer
            }
            if error != nil || outBuffer.frameLength == 0 {
                return []
            }
            guard let ch = outBuffer.floatChannelData?[0] else { return [] }
            return Array(UnsafeBufferPointer(start: ch, count: Int(outBuffer.frameLength)))
        }
    }

    func makePCMBuffer(
        sampleRate: Double,
        channels: AVAudioChannelCount,
        interleaved: Bool,
        frameLength: AVAudioFrameCount,
        phase: Int
    ) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: channels,
            interleaved: interleaved
        )!
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: max(1, frameLength))!
        buf.frameLength = frameLength
        if frameLength == 0 { return buf }
        if interleaved {
            let ptr = buf.floatChannelData![0]
            let chCount = Int(channels)
            for i in 0..<Int(frameLength) {
                let t = Double(phase + i) / sampleRate
                for c in 0..<chCount {
                    let freq = c == 0 ? 310.0 : 520.0
                    ptr[i * chCount + c] = Float(0.35 * sin(2.0 * .pi * freq * t) + 0.15 * sin(2.0 * .pi * 990.0 * t))
                }
            }
        } else {
            for c in 0..<Int(channels) {
                let ptr = buf.floatChannelData![c]
                let freq = c == 0 ? 310.0 : 520.0
                for i in 0..<Int(frameLength) {
                    let t = Double(phase + i) / sampleRate
                    ptr[i] = Float(0.35 * sin(2.0 * .pi * freq * t) + 0.15 * sin(2.0 * .pi * 990.0 * t))
                }
            }
        }
        return buf
    }

    func compareStep(
        label: String,
        fast: AudioRecorder.TapConverter,
        ref: ReferenceTapConverter,
        buffer: AVAudioPCMBuffer,
        expectNonEmpty: Bool = true
    ) {
        let expected = ref.convert(buffer)
        var actual: [Float] = []
        var calls = 0
        fast.withConvertedSamples(from: buffer) { ptr in
            calls += 1
            actual = Array(ptr)
        }
        if expectNonEmpty {
            expect(!expected.isEmpty && calls == 1, "\(label): produced samples (got expected=\(expected.count), calls=\(calls))")
        } else {
            expect(expected.isEmpty && calls == 0, "\(label): empty buffer skips body (expected=\(expected.count), calls=\(calls))")
        }
        expect(actual.count == expected.count, "\(label): sample count matches baseline (\(actual.count) vs \(expected.count))")
        expect(
            actual.map(\.bitPattern) == expected.map(\.bitPattern),
            "\(label): sample bytes match baseline bit-for-bit"
        )
    }

    let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000.0,
        channels: 1,
        interleaved: false
    )!

    // 19a. Passthrough 16 kHz mono Float32 with alternating frame sizes + zero-length buffer.
    do {
        let fast = AudioRecorder.TapConverter(targetFormat: targetFormat)
        let ref = ReferenceTapConverter(targetFormat: targetFormat)
        var phase = 0
        for frames in [1024, 256, 1536, 333, 64, 4096, 512, 1, 0, 1024] as [AVAudioFrameCount] {
            let buf = makePCMBuffer(sampleRate: 16_000, channels: 1, interleaved: false, frameLength: frames, phase: phase)
            compareStep(label: "passthrough 16k/\(frames)", fast: fast, ref: ref, buffer: buf, expectNonEmpty: frames > 0)
            phase += Int(frames)
        }
    }

    // 19b. Converted streams across alternating frame sizes (48 kHz & 44.1 kHz, mono & stereo).
    let conversionCases: [(String, Double, AVAudioChannelCount, Bool)] = [
        ("48k-mono", 48_000, 1, false),
        ("44.1k-mono", 44_100, 1, false),
        ("48k-stereo-nonint", 48_000, 2, false),
        ("44.1k-stereo-int", 44_100, 2, true),
    ]
    for (name, sr, ch, interleaved) in conversionCases {
        let fast = AudioRecorder.TapConverter(targetFormat: targetFormat)
        let ref = ReferenceTapConverter(targetFormat: targetFormat)
        var phase = 0
        var totalSamples = 0
        for frames in [512, 1024, 256, 1536, 333, 4096, 128, 64, 2048, 1024] as [AVAudioFrameCount] {
            let buf = makePCMBuffer(sampleRate: sr, channels: ch, interleaved: interleaved, frameLength: frames, phase: phase)
            let expected = ref.convert(buf)
            var actual: [Float] = []
            fast.withConvertedSamples(from: buf) { actual = Array($0) }
            expect(actual.count == expected.count, "\(name)/\(frames): count \(actual.count) == \(expected.count)")
            expect(actual.map(\.bitPattern) == expected.map(\.bitPattern), "\(name)/\(frames): bytes match baseline")
            totalSamples += actual.count
            phase += Int(frames)
        }
        expect(totalSamples > 0, "\(name): produced non-empty audio")
    }

    // 19c. Format-change sequence on a single TapConverter instance (including capacity shrink).
    do {
        let fast = AudioRecorder.TapConverter(targetFormat: targetFormat)
        let ref = ReferenceTapConverter(targetFormat: targetFormat)
        let sequence: [(Double, AVAudioChannelCount, Bool, AVAudioFrameCount)] = [
            (16_000, 1, false, 512),
            (44_100, 1, false, 1024),
            (48_000, 1, false, 256),
            (48_000, 1, false, 4096),
            (48_000, 1, false, 64),
            (16_000, 1, false, 333),
            (48_000, 2, false, 1024),
            (44_100, 2, true, 512),
            (48_000, 1, false, 1536),
            (16_000, 1, false, 1024),
            (16_000, 1, false, 0),
        ]
        var phase = 0
        for (idx, step) in sequence.enumerated() {
            let buf = makePCMBuffer(
                sampleRate: step.0,
                channels: step.1,
                interleaved: step.2,
                frameLength: step.3,
                phase: phase
            )
            compareStep(
                label: "format-switch[\(idx)] \(Int(step.0))/\(step.1)ch/\(step.2 ? "int" : "ni")/\(step.3)",
                fast: fast,
                ref: ref,
                buffer: buf,
                expectNonEmpty: step.3 > 0
            )
            phase += Int(step.3)
        }
    }
}

// 20. Short 5 s recordings and repeated start/stop/cancel buffer resets (mic-free).
do {
    let recorder = AudioRecorder()
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("afterquill-short5s-tests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let maxSamples = 120 * sampleRate

    func makeWave(count: Int, freq: Float, amp: Float = 0.25) -> [Float] {
        (0..<count).map { i in amp * sinf(2.0 * .pi * freq * Float(i) / Float(sampleRate)) }
    }

    func feed(_ buffer: inout AudioRecorder.SampleBuffer, source: [Float], step: Int, limit: Int) {
        var pos = 0
        while pos < source.count {
            let end = min(source.count, pos + step)
            source[pos..<end].withUnsafeBufferPointer { ptr in
                buffer.append(ptr, limit: limit)
            }
            pos = end
        }
    }

    func referenceWav(_ samples: ArraySlice<Float>) -> Data {
        let dataSize = UInt32(samples.count * 2)
        var data = Data(capacity: Int(44 + dataSize))
        func u32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
        data.append(contentsOf: "RIFF".utf8); u32(36 + dataSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8); u32(16); u16(1); u16(1); u32(16_000); u32(32_000); u16(2); u16(16)
        data.append(contentsOf: "data".utf8); u32(dataSize)
        for s in samples {
            let clamped = max(-1.0, min(1.0, s))
            var le = Int16(clamped * 32767.0).littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    // Short ~5 s recordings (exact chunk boundary, under, and over).
    var buf = AudioRecorder.SampleBuffer()
    for (durationSamples, step, freq) in [(77_600, 341, Float(260)), (80_000, 341, Float(330)), (82_400, 171, Float(440))] {
        let expected = makeWave(count: durationSamples, freq: freq)
        buf.reset(reserveFirstChunk: true, maxSamples: maxSamples)
        feed(&buf, source: expected, step: step, limit: maxSamples)
        expect(buf.count == durationSamples, "5s buffer count matches \(durationSamples), got \(buf.count)")
        expect(
            buf.slice(in: 15_900..<48_100).toArray().map(\.bitPattern)
                == Array(expected[15_900..<48_100]).map(\.bitPattern),
            "5s slice across chunk boundaries matches source"
        )
        let drained = buf.drain()
        expect(buf.count == 0, "drain clears SampleBuffer count")
        expect(buf.slice(in: 0..<100).isEmpty, "post-drain slice is empty")
        expect(drained.toArray().map(\.bitPattern) == expected.map(\.bitPattern), "5s drained samples match source")
        let url = try recorder.writeRecording(drained, in: tmpDir)
        let wavBytes = try Data(contentsOf: url)
        expect(wavBytes == referenceWav(expected[...]), "5s recording WAV matches reference byte-for-byte")
        try? FileManager.default.removeItem(at: url)
    }

    // Repeated 20x start/stop/cancel/failed-start/truncation reset cycles.
    for cycle in 0..<20 {
        switch cycle % 4 {
        case 0: // 5 s start -> stop
            let expected = makeWave(count: 80_000, freq: Float(220 + cycle * 15))
            buf.reset(reserveFirstChunk: true, maxSamples: maxSamples)
            feed(&buf, source: expected, step: 341, limit: maxSamples)
            let drained = buf.drain()
            expect(drained.count == 80_000, "cycle \(cycle) stop count")
            expect(drained.toArray().map(\.bitPattern) == expected.map(\.bitPattern), "cycle \(cycle) stop bytes")
        case 1: // 2.3 s start -> cancel
            let expected = makeWave(count: 36_800, freq: Float(300 + cycle * 11))
            buf.reset(reserveFirstChunk: true, maxSamples: maxSamples)
            feed(&buf, source: expected, step: 171, limit: maxSamples)
            let drained = buf.drain()
            expect(drained.count == 36_800 && buf.count == 0, "cycle \(cycle) cancel cleared")
            expect(drained.toArray().map(\.bitPattern) == expected.map(\.bitPattern), "cycle \(cycle) cancel bytes")
        case 2: // failed start resets without retaining capacity or samples
            buf.reset(reserveFirstChunk: true, maxSamples: maxSamples)
            buf.reset(reserveFirstChunk: false, maxSamples: 0)
            expect(buf.count == 0 && buf.drain().isEmpty, "cycle \(cycle) failed start empty")
        default: // limit truncation mid-chunk
            let source = makeWave(count: 35_000, freq: Float(400 + cycle * 9))
            let limit = 32_123
            buf.reset(reserveFirstChunk: true, maxSamples: limit)
            feed(&buf, source: source, step: 500, limit: limit)
            expect(buf.count == limit, "cycle \(cycle) clamped at limit")
            let drained = buf.drain()
            expect(drained.toArray().map(\.bitPattern) == Array(source.prefix(limit)).map(\.bitPattern), "cycle \(cycle) truncated bytes")
        }
        expect(buf.count == 0, "cycle \(cycle) leaves count == 0")
    }

    // Idle AudioRecorder cancel/stop/reads never touch mic or retain audio.
    recorder.cancel()
    expect(recorder.stopCaptureChunks().isEmpty, "idle stopCaptureChunks is empty")
    expect(recorder.audio(from: 0).isEmpty, "idle audio(from: 0) is empty")
    expect(recorder.audio(from: 10_000).isEmpty, "idle audio(from: 10_000) is empty")
    expect(recorder.nextStableSegmentEnd(after: 0) == nil, "idle nextStableSegmentEnd is nil")
}

print("RecordingSegmentsTests: \(Tally.passed) passed, \(Tally.failed) failed")
if Tally.failed > 0 {
    exit(1)
}
