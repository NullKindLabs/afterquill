import Foundation
import os

@MainActor private enum Tally { static var passed = 0, failed = 0 }
@MainActor private func expect(_ condition: Bool, _ message: String, line: Int = #line) {
    if condition { Tally.passed += 1 } else { Tally.failed += 1; print("FAIL [line \(line)]: \(message)") }
}

private let rate = 16_000

/// Plays a fixed recording: 50 ms more at each look.
private final class Replay: LiveAudio {
    private struct State { var heard = 0; var recording = true }
    private let state = OSAllocatedUnfairLock(initialState: State())
    let samples: [Float]

    init(_ samples: [Float]) { self.samples = samples }

    func isRecording() -> Bool {
        state.withLock { s in
            guard s.recording else { return false }
            s.heard = min(samples.count, s.heard + rate / 20)
            return true
        }
    }
    func audio(from offset: Int) -> [Float] { Array(samples[..<state.withLock(\.heard)].dropFirst(offset)) }
    func nextStableSegment(after offset: Int) -> [Float]? {
        let heard = audio(from: 0)
        guard let end = RecordingSegments.findStableSegmentEnd(in: heard, after: offset),
              heard[end...].contains(where: { abs($0) > 0.025 }) else { return nil }
        return Array(heard[offset..<end])
    }
    func writeSegment(_ samples: [Float], in directory: URL) throws -> URL { directory.appending(path: "\(samples.count)") }

    func release() async -> [Float] {
        while state.withLock(\.heard) < samples.count { try? await Task.sleep(for: .milliseconds(1)) }
        state.withLock { $0.recording = false }
        return samples
    }
}

/// Answers with the number of samples. One request at a time, like the helper.
private final class Helper: Sendable {
    struct State { var running = 0, most = 0, stop = false, stopped = 0; var asked: [Int] = [] }
    let state = OSAllocatedUnfairLock(initialState: State())
    let looks: Int
    let review: Bool

    /// `looks` is how long a request takes, in steps of 1 ms.
    init(looks: Int = 5, review: Bool = false) { self.looks = looks; self.review = review }

    func transcribe(_ url: URL) throws -> TranscriptionResponse {
        let count = Int(url.lastPathComponent)!
        state.withLock { $0.running += 1; $0.most = max($0.most, $0.running); $0.stop = false; $0.asked.append(count) }
        defer { state.withLock { $0.running -= 1 } }
        for _ in 0..<looks {
            usleep(1_000)
            if state.withLock(\.stop) {
                state.withLock { $0.stopped += 1 }
                throw CancellationError()
            }
        }
        var response = TranscriptionResponse(text: "\(count)", elapsedMs: 1, modelId: "m")
        if review { response.reviewReason = "missing words" }
        return response
    }
    func stop() { state.withLock { $0.stop = true } }
}

/// Noise everywhere, and a loud tone in `words` (in seconds).
private func recording(_ seconds: Double, words: [ClosedRange<Double>], level: Double = 0.1) -> [Float] {
    var random = SystemRandomNumberGenerator()
    return (0..<Int(seconds * Double(rate))).map { i in
        let t = Double(i) / Double(rate)
        let tone = words.contains { $0.contains(t) } ? level * sin(2 * .pi * 300 * t) : 0
        return Float(tone + Double.random(in: -0.002...0.002, using: &random))
    }
}

private func live(_ replay: Replay, _ helper: Helper, joinsParts: Bool = false) -> LiveTranscription {
    LiveTranscription(
        recorder: replay, directory: FileManager.default.temporaryDirectory, joinsParts: joinsParts, poll: .milliseconds(2),
        transcribe: { try helper.transcribe($0) }, stopRequest: { helper.stop() }
    )
}

// The answer of the last pause is used, and covers everything up to that pause.
do {
    let replay = Replay(recording(2.2, words: [0.5...1.5])), helper = Helper()
    let ready = try await live(replay, helper).finish(await replay.release())
    expect(ready.tail?.start == 0 && ready.prefix.count == 0, "the answer covers the whole recording")
    let heard = Int(ready.tail?.response.text ?? "0")!
    expect(heard >= Int(1.65 * Double(rate)) && heard < replay.samples.count, "asked after the last word, before the release")
    expect(helper.state.withLock(\.asked).count == 1, "one pause is tried once")
}

// Words after the pause make the first answer useless. It must never be used.
do {
    let replay = Replay(recording(3.4, words: [0.5...1.5, 2.0...2.6])), helper = Helper()
    let ready = try await live(replay, helper).finish(await replay.release())
    expect(Int(ready.tail?.response.text ?? "0")! > Int(2.6 * Double(rate)), "only an answer with all words is used")
}

// Release during the last word, with the request of the pause before still running.
do {
    let replay = Replay(recording(2.3, words: [0.5...1.5, 1.9...2.3])), helper = Helper(looks: 5_000)
    let started = ContinuousClock.now
    let ready = try await live(replay, helper).finish(await replay.release())
    expect(ready.tail == nil && ready.prefix.count == 0, "an old answer is not used")
    expect(helper.state.withLock { $0.running == 0 && $0.stopped == 1 }, "the helper is free for the ordinary pass")
    expect(ContinuousClock.now - started < .seconds(3), "a useless request is stopped, not awaited")
}

// A last word far softer than the others.
do {
    var soft = recording(2.6, words: [0.5...1.5])
    for i in Int(2.0 * Double(rate))..<Int(2.3 * Double(rate)) { soft[i] += Float(0.002 * sin(2 * .pi * 500 * Double(i) / Double(rate))) }
    let replay = Replay(soft), helper = Helper()
    let ready = try await live(replay, helper).finish(await replay.release())
    expect(ready.tail.map { Int($0.response.text)! > Int(2.3 * Double(rate)) } ?? true, "a soft last word is not lost")
}

// An answer that needs a review, or no answer at all, leaves the work to the ordinary pass.
do {
    let replay = Replay(recording(2.2, words: [0.5...1.5])), helper = Helper(review: true)
    let ready = try await live(replay, helper).finish(await replay.release())
    expect(ready.tail == nil, "a suspect answer is not used")
    let silent = Replay(recording(2, words: [])), idle = Helper()
    _ = try await live(silent, idle).finish(await silent.release())
    expect(idle.state.withLock(\.asked).isEmpty, "silence is not transcribed")
}

// English keeps finished parts; the last request covers only the rest.
do {
    let replay = Replay(recording(10, words: [0.5...7, 7.8...9.2])), helper = Helper()
    let ready = try await live(replay, helper, joinsParts: true).finish(await replay.release())
    expect(ready.prefix.count > 7 * rate && ready.prefix.count < Int(7.8 * Double(rate)), "the first part ends in the pause")
    expect(ready.tail?.start == ready.prefix.count, "the last request starts after the part")
    let text = try ready.prefix.finalize { offset in
        guard let tail = ready.tail, tail.start == offset else { throw CocoaError(.fileReadUnknown) }
        return tail.response
    }.text
    expect(text == "\(ready.prefix.count) \(ready.tail?.response.text ?? "")", "both parts, in order")
}

// Other languages always get the full context.
do {
    let replay = Replay(recording(10, words: [0.5...7, 7.8...9.2])), helper = Helper()
    let ready = try await live(replay, helper).finish(await replay.release())
    expect(ready.prefix.count == 0 && ready.tail?.start == 0, "nothing is joined")
}

// Useless answers do not end the work ahead while the user keeps speaking.
do {
    let words = [0.5...1.2, 1.6...2.3, 2.7...3.4, 3.8...4.5]
    let replay = Replay(recording(5.1, words: words)), helper = Helper()
    let ready = try await live(replay, helper).finish(await replay.release())
    expect(Int(ready.tail?.response.text ?? "0")! > Int(4.5 * Double(rate)), "the last pause is tried as well")
    expect(helper.state.withLock(\.asked).count == words.count, "each pause is tried")
}

// Many pauses do not cause unlimited work, and requests never overlap.
do {
    let words = stride(from: 0.4, to: 19, by: 0.6).map { $0...($0 + 0.2) }
    let replay = Replay(recording(20, words: words)), helper = Helper(looks: 1)
    _ = try await live(replay, helper).finish(await replay.release())
    expect(helper.state.withLock(\.most) == 1, "one request at a time")

    // Knocks in the room: too short for words.
    var knocks = recording(12, words: [0.5...1.5])
    for second in 2..<11 { for i in 0..<200 { knocks[second * rate + i] += i % 2 == 0 ? 0.05 : -0.05 } }
    let noisy = Replay(knocks), patient = Helper()
    _ = try await live(noisy, patient).finish(await noisy.release())
    expect(patient.state.withLock(\.asked).count <= 3, "noises end the work ahead")
}

// A cancelled dictation stops its request and never returns text.
do {
    let replay = Replay(recording(2.2, words: [0.5...1.5])), helper = Helper(looks: 5_000)
    let session = live(replay, helper)
    let captured = await replay.release()
    session.cancel()
    let ready = try? await session.finish(captured)
    expect(ready == nil, "a cancelled dictation gives nothing")
    expect(helper.state.withLock(\.running) == 0, "its request is stopped")
}

// Chunked LiveAudio path avoids audio(from: 0) over-copy and nextStableSegment array return.
do {
    final class ChunkedReplay: LiveAudio {
        private struct State {
            var heard = 0
            var recording = true
            var audioFromZeroCount = 0
            var nextSegArrayCount = 0
            var sliceCount = 0
            var writeSliceCount = 0
        }
        private let state = OSAllocatedUnfairLock(initialState: State())
        let samples: [Float]
        init(_ samples: [Float]) { self.samples = samples }
        func isRecording() -> Bool {
            state.withLock { s in
                guard s.recording else { return false }
                s.heard = min(samples.count, s.heard + rate / 20)
                return true
            }
        }
        func audio(from offset: Int) -> [Float] {
            state.withLock { s in
                if offset == 0 { s.audioFromZeroCount += 1 }
                return Array(samples[..<s.heard].dropFirst(offset))
            }
        }
        func nextStableSegment(after offset: Int) -> [Float]? {
            state.withLock { $0.nextSegArrayCount += 1 }
            return nil
        }
        func nextStableSegmentEnd(after offset: Int) -> Int? {
            let heard = state.withLock(\.heard)
            guard let end = RecordingSegments.findStableSegmentEnd(in: Array(samples[..<heard]), after: offset),
                  samples[end..<heard].contains(where: { abs($0) > 0.025 }) else { return nil }
            return end
        }
        func sampleSlice(in range: Range<Int>) -> AudioChunkSlice? {
            state.withLock { s in
                guard range.lowerBound >= 0, range.upperBound <= s.heard else { return nil }
                s.sliceCount += 1
                return AudioChunkSlice(pieces: [samples[range]])
            }
        }
        func writeSegment(_ samples: [Float], in directory: URL) throws -> URL {
            directory.appending(path: "\(samples.count)")
        }
        func writeSegment(_ samples: AudioChunkSlice, in directory: URL) throws -> URL {
            state.withLock { $0.writeSliceCount += 1 }
            return directory.appending(path: "\(samples.count)")
        }
        func releaseChunked() async -> AudioChunkSlice {
            while state.withLock(\.heard) < samples.count { try? await Task.sleep(for: .milliseconds(1)) }
            state.withLock { $0.recording = false }
            var pieces: [ArraySlice<Float>] = []
            for start in stride(from: 0, to: samples.count, by: 16_000) {
                pieces.append(samples[start..<min(samples.count, start + 16_000)])
            }
            return AudioChunkSlice(pieces: pieces)
        }
        var counts: (Int, Int, Int, Int) {
            state.withLock { ($0.audioFromZeroCount, $0.nextSegArrayCount, $0.sliceCount, $0.writeSliceCount) }
        }
    }

    let audio = recording(10, words: [0.5...7, 7.8...9.2])
    let replay = ChunkedReplay(audio)
    let helper = Helper()
    let session = LiveTranscription(
        recorder: replay, directory: FileManager.default.temporaryDirectory, joinsParts: true, poll: .milliseconds(2),
        transcribe: { try helper.transcribe($0) }, stopRequest: { helper.stop() }
    )
    let ready = try await session.finish(await replay.releaseChunked())
    let (_, nextSegArrayCount, sliceCount, writeSliceCount) = replay.counts
    expect(ready.prefix.count > 7 * rate && ready.prefix.count < Int(7.8 * Double(rate)), "chunked path joins part")
    expect(ready.tail?.start == ready.prefix.count, "chunked path finishes tail")
    expect(nextSegArrayCount == 0, "nextStableSegment array overload is unused when end overload exists")
    expect(sliceCount > 0 && writeSliceCount == sliceCount, "chunked slice and write overloads are used")
}

do {
    let audio = AudioChunkSlice([0.1, 0.2, 0.3])
    let pending = PendingRecording(audio)
    let url = FileManager.default.temporaryDirectory
    _ = try pending.write(from: 1) { _ in url }
    expect((try? pending.snapshot()) == audio, "partial export preserves audio for a full retry")
    _ = try pending.write(from: 0) { original in
        expect(original == audio, "full retry receives original samples")
        return url
    }
    expect((try? pending.snapshot()) == nil, "full export releases audio before inference")
    let failed = PendingRecording(audio)
    _ = try? failed.write(from: 0) { _ in throw CancellationError() }
    expect((try? failed.snapshot()) == nil, "failed full export also releases audio")
}

print("LiveTranscriptionTests: \(Tally.passed) passed, \(Tally.failed) failed")
if Tally.failed > 0 { exit(1) }
