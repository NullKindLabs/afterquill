import Foundation
import os

/// The two pipeline tasks share this holder rather than capturing the samples directly.
/// A rejected partial transcript can still require the original full recording.
struct PendingRecording: Sendable {
    private let storage: OSAllocatedUnfairLock<AudioChunkSlice?>

    init(_ audio: AudioChunkSlice) {
        storage = OSAllocatedUnfairLock(initialState: audio)
    }

    func snapshot() throws -> AudioChunkSlice {
        guard let audio = storage.withLock({ $0 }) else { throw CancellationError() }
        return audio
    }

    func release() {
        storage.withLock { $0 = nil }
    }

    func write(from offset: Int, using writer: (AudioChunkSlice) throws -> URL) throws -> URL {
        defer { if offset == 0 { release() } }
        return try writer(snapshot())
    }
}

/// What working ahead needs from the recorder.
protocol LiveAudio: Sendable {
    func isRecording() -> Bool
    func audio(from offset: Int) -> [Float]
    func nextStableSegment(after offset: Int) -> [Float]?
    func nextStableSegmentEnd(after offset: Int) -> Int?
    func sampleSlice(in range: Range<Int>) -> AudioChunkSlice?
    func writeSegment(_ samples: [Float], in directory: URL) throws -> URL
    func writeSegment(_ samples: AudioChunkSlice, in directory: URL) throws -> URL
}

extension LiveAudio {
    func nextStableSegmentEnd(after offset: Int) -> Int? {
        nextStableSegment(after: offset).map { offset + $0.count }
    }

    func sampleSlice(in range: Range<Int>) -> AudioChunkSlice? {
        let samples = Array(audio(from: range.lowerBound).prefix(range.count))
        guard samples.count == range.count else { return nil }
        return AudioChunkSlice(samples)
    }

    func writeSegment(_ samples: AudioChunkSlice, in directory: URL) throws -> URL {
        try writeSegment(samples.toArray(), in: directory)
    }
}

extension AudioRecorder: LiveAudio {}

/// Works ahead while the user is still speaking. One worker per capture. Nothing from it reaches the
/// clipboard until the ordinary whole-session rendering and delivery checks succeed.
///
/// At each pause it sends the request that a release at that moment would send. If the user then
/// releases without another sound, the answer is ready or on its way. If not, it is thrown away and
/// the ordinary pass runs. English can also keep it: finished parts are joined, so that only the
/// last one is left at release.
final class LiveTranscription: Sendable {
    /// What is known at release. `tail` is the answer for everything from `start` on.
    struct Ready: Sendable {
        var prefix = TranscriptPrefix()
        var tail: (start: Int, response: TranscriptionResponse)?
    }

    private static let rate = 16_000
    /// A pause this long is worth a try. Shorter ones are mostly gaps inside a sentence.
    private static let pause = rate * 23 / 100
    /// The end of that pause, which is judged again with the audio that follows it. Its start may
    /// still hold the fading last sound, and that is part of the request.
    private static let overlap = rate / 10
    /// The silence that must follow the end of a part before the next words.
    private static let gapAfterPart = rate * 3 / 20
    /// Limits the extra work: a few passes at once, then a quarter of the recording time. In a room
    /// with uneven noise it stops after two useless tries.
    private static let freeSeconds = 3.0, share = 0.25

    private let worker: Task<Progress, Never>
    private let stopRequest: @Sendable () -> Void
    private let cancelled = OSAllocatedUnfairLock(initialState: false)

    private static var isSavingPower: Bool {
        let info = ProcessInfo.processInfo
        return info.isLowPowerModeEnabled || info.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    }

    /// `transcribe` must send exactly the request of the ordinary pass, and `stopRequest` must end it
    /// early with an error. `joinsParts` is only for languages that do not need the full context.
    init(
        recorder: any LiveAudio,
        directory: URL,
        joinsParts: Bool,
        poll: Duration = .milliseconds(50),
        transcribe: @escaping @Sendable (URL) throws -> TranscriptionResponse,
        stopRequest: @escaping @Sendable () -> Void
    ) {
        self.stopRequest = stopRequest
        worker = Task.detached(priority: .utility) {
            var progress = Progress(joinsParts: joinsParts)
            func start(_ range: Range<Int>, isPart: Bool) {
                guard let slice = recorder.sampleSlice(in: range), slice.count == range.count else { return }
                // Release the slice reference deterministically once the WAV is written, before
                // transcription blocks inside `transcribe(url)`.
                let pending = OSAllocatedUnfairLock<AudioChunkSlice?>(initialState: slice)
                progress.start(Job(range: range, isPart: isPart) {
                    func prepareURL() throws -> URL {
                        guard let chunk = pending.withLock({ let s = $0; $0 = nil; return s }) else {
                            throw CancellationError()
                        }
                        return try recorder.writeSegment(chunk, in: directory)
                    }
                    let url = try prepareURL()
                    defer { try? FileManager.default.removeItem(at: url) }
                    return try transcribe(url)
                })
            }
            var ticks = 0
            while !Task.isCancelled && recorder.isRecording() {
                progress.tracker.append(recorder.audio(from: progress.tracker.count))
                await progress.update(stopRequest)
                if progress.canStart {
                    if progress.joinsParts, ticks % 9 == 0,
                       let end = recorder.nextStableSegmentEnd(after: progress.prefix.count) {
                        start(progress.prefix.count..<end, isPart: true)
                    } else if progress.shouldTry(), !Self.isSavingPower {
                        start(progress.prefix.count..<progress.tracker.count, isPart: false)
                    }
                }
                ticks += 1
                try? await Task.sleep(for: poll)
            }
            return progress
        }
    }

    func cancel() {
        cancelled.withLock { $0 = true }
        worker.cancel()
        Task.detached { [worker, stopRequest] in
            var progress = await worker.value
            await progress.drop(stopRequest)
        }
    }

    func checkCancellation() throws {
        if cancelled.withLock({ $0 }) { throw CancellationError() }
    }

    /// `captured` is the whole recording. Returns only when the helper is free for the next request.
    func finish(_ captured: [Float]) async throws -> Ready {
        try await finish(AudioChunkSlice(captured))
    }

    func finish(_ captured: AudioChunkSlice) async throws -> Ready {
        worker.cancel()
        var progress = await worker.value
        for piece in captured.dropFirst(progress.tracker.count).pieces {
            progress.tracker.append(piece)
        }
        var ready = Ready()
        if let job = progress.job {
            if !job.isPart && progress.isQuiet(after: job) {
                if let response = await job.response(), response.reviewReason == nil, response.translationError == nil {
                    ready.tail = (job.range.lowerBound, response)
                }
            } else if progress.isPart(job) {
                // Even a part that has just started needs no longer than a new pass over its words.
                await progress.join()
            } else {
                await progress.drop(stopRequest)
            }
        }
        try checkCancellation()
        ready.prefix = progress.prefix
        return ready
    }

    /// One request that runs, or that ended with an answer.
    private final class Job: Sendable {
        let range: Range<Int>
        let isPart: Bool
        let startedAt = ProcessInfo.processInfo.systemUptime
        private let task: Task<TranscriptionResponse?, Never>
        private let endedAt = OSAllocatedUnfairLock<TimeInterval?>(initialState: nil)

        init(range: Range<Int>, isPart: Bool, run: @escaping @Sendable () throws -> TranscriptionResponse) {
            self.range = range
            self.isPart = isPart
            task = Task.detached(priority: .userInitiated) { [endedAt] in
                defer { endedAt.withLock { $0 = ProcessInfo.processInfo.systemUptime } }
                return try? run()
            }
        }

        var seconds: Double? { endedAt.withLock { $0 }.map { $0 - startedAt } }
        func response() async -> TranscriptionResponse? { await task.value }

        /// Repeats the signal, because a request that just starts resets it.
        func cancel(_ stopRequest: @escaping @Sendable () -> Void) async {
            await Task.detached {
                while self.seconds == nil {
                    stopRequest()
                    try? await Task.sleep(for: .milliseconds(5))
                }
            }.value
        }
    }

    private struct Progress: Sendable {
        let joinsParts: Bool
        var prefix = TranscriptPrefix()
        var tracker = PauseTracker()
        private(set) var job: Job?
        /// The helper did not answer, or a part was suspect. The ordinary pass still can.
        private var failed = false
        /// End of the silence after the job, as far as it was heard.
        private var quietEnd = 0
        private var triedUpTo = 0
        private var spent = 0.0
        /// How often a noise, and not a word, made an answer useless, and the end of the last useless one.
        private var disturbed = 0
        private var dropped: Int?

        init(joinsParts: Bool) { self.joinsParts = joinsParts }

        /// Whether nobody spoke after the audio of `job`.
        func isQuiet(after job: Job) -> Bool {
            tracker.isQuiet(from: job.range.upperBound - LiveTranscription.overlap)
        }

        func isPart(_ job: Job) -> Bool {
            job.isPart || joinsParts && job.range.count >= RecordingSegments.Config.default.minSegmentSamples
                && quietEnd - job.range.upperBound >= LiveTranscription.gapAfterPart
        }

        /// Keep or drop the job after new audio.
        mutating func update(_ stopRequest: @escaping @Sendable () -> Void) async {
            guard let job else { return }
            if !job.isPart && isQuiet(after: job) {
                quietEnd = tracker.count
            } else if !isPart(job) {
                await drop(stopRequest)
            } else if job.seconds != nil {
                await join()
            }
        }

        mutating func start(_ job: Job) {
            self.job = job
            triedUpTo = job.range.upperBound
            quietEnd = triedUpTo
        }

        /// Wait for a part and add its words.
        mutating func join() async {
            guard let job else { return }
            let response = await job.response()
            end(job)
            guard let response, prefix.append(response, samples: job.range.count) else {
                prefix = TranscriptPrefix()
                failed = true
                return
            }
        }

        mutating func drop(_ stopRequest: @escaping @Sendable () -> Void) async {
            guard let job else { return }
            dropped = job.range.upperBound
            await job.cancel(stopRequest)
            end(job)
        }

        private mutating func end(_ job: Job) {
            spent += job.seconds ?? 0
            self.job = nil
        }

        var canStart: Bool { job == nil && !failed }

        /// Whether the speaker pauses now, after words that were not tried yet, or
        /// after a noise that made the last answer useless.
        mutating func shouldTry() -> Bool {
            guard tracker.isQuiet(from: tracker.count - LiveTranscription.pause) else { return false }
            let wasDropped = dropped != nil
            if let dropped, !tracker.hasSpeech(from: dropped) { disturbed += 1 }
            dropped = nil
            let seconds = Double(tracker.count) / Double(LiveTranscription.rate)
            return disturbed < 2 && spent < LiveTranscription.freeSeconds + LiveTranscription.share * seconds
                && (wasDropped || tracker.hasSpeech(from: triedUpTo))
        }
    }
}
