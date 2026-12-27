import Foundation

/// Immutable view over one or more contiguous chunks of 16 kHz mono Float32 samples.
/// Lets capture hand off ranges to live transcription and WAV encoding without flattening
/// into a contiguous `[Float]` or holding a CoW reference to the active recording tail.
struct AudioChunkSlice: Sendable, Equatable {
    let pieces: [ArraySlice<Float>]
    let count: Int

    static let empty = AudioChunkSlice(pieces: [])

    init(pieces: [ArraySlice<Float>]) {
        var nonEmpty: [ArraySlice<Float>] = []
        var total = 0
        nonEmpty.reserveCapacity(pieces.count)
        for piece in pieces where !piece.isEmpty {
            nonEmpty.append(piece)
            total += piece.count
        }
        self.pieces = nonEmpty
        self.count = total
    }

    init(_ samples: [Float]) {
        if samples.isEmpty {
            self.pieces = []
            self.count = 0
        } else {
            self.pieces = [samples[...]]
            self.count = samples.count
        }
    }

    var isEmpty: Bool { count == 0 }

    func dropFirst(_ n: Int) -> AudioChunkSlice {
        guard n > 0 else { return self }
        guard n < count else { return .empty }
        var remaining = n
        var out: [ArraySlice<Float>] = []
        out.reserveCapacity(pieces.count)
        for piece in pieces {
            if remaining >= piece.count {
                remaining -= piece.count
                continue
            }
            out.append(piece.dropFirst(remaining))
            remaining = 0
        }
        return AudioChunkSlice(pieces: out)
    }

    func toArray() -> [Float] {
        guard count > 0 else { return [] }
        if pieces.count == 1, pieces[0].startIndex == 0 {
            return Array(pieces[0])
        }
        var out: [Float] = []
        out.reserveCapacity(count)
        for piece in pieces {
            out.append(contentsOf: piece)
        }
        return out
    }

    func contains(from offset: Int, where predicate: (Float) -> Bool) -> Bool {
        var pos = 0
        for piece in pieces {
            let pieceEnd = pos + piece.count
            if pieceEnd <= offset {
                pos = pieceEnd
                continue
            }
            let localStart = max(0, offset - pos)
            let found = piece.withUnsafeBufferPointer { buf -> Bool in
                for i in localStart..<buf.count {
                    if predicate(buf[i]) { return true }
                }
                return false
            }
            if found { return true }
            pos = pieceEnd
        }
        return false
    }
}

/// Pure speech-pause segmentation for live 16 kHz mono Float32 dictation capture.
///
/// Finds stable split points ending inside natural pauses so the consumer can transcribe
/// earlier chunks while recording continues, without cutting mid-speech or modifying the
/// underlying sample buffer.
enum RecordingSegments {
    struct Config: Equatable, Sendable {
        var sampleRate: Int
        var frameDurationMs: Int
        var minSegmentSeconds: Double
        var maxSegmentSeconds: Double
        var minSilenceSeconds: Double
        var reserveSeconds: Double
        var trailingSilenceSeconds: Double
        var leadingSilenceSeconds: Double
        var silenceRMS: Float
        var minSpeechRMS: Float
        var minSpeechDurationSeconds: Double

        static let `default` = Config(
            sampleRate: 16_000,
            frameDurationMs: 20,
            minSegmentSeconds: 6.0,
            maxSegmentSeconds: 12.0,
            minSilenceSeconds: 0.30,
            reserveSeconds: 0.50,
            trailingSilenceSeconds: 0.15,
            leadingSilenceSeconds: 0.15,
            silenceRMS: 0.012,
            minSpeechRMS: 0.020,
            minSpeechDurationSeconds: 0.10
        )

        var frameSamples: Int {
            max(1, sampleRate * frameDurationMs / 1_000)
        }

        var minSegmentSamples: Int {
            Int((Double(sampleRate) * minSegmentSeconds).rounded())
        }

        var maxSegmentSamples: Int {
            Int((Double(sampleRate) * maxSegmentSeconds).rounded())
        }

        var minSilenceFrames: Int {
            max(1, Int((minSilenceSeconds * 1_000.0 / Double(frameDurationMs)).rounded(.up)))
        }

        var reserveSamples: Int {
            max(0, Int((Double(sampleRate) * reserveSeconds).rounded()))
        }

        var trailingSilenceSamples: Int {
            max(0, Int((Double(sampleRate) * trailingSilenceSeconds).rounded()))
        }

        var leadingSilenceSamples: Int {
            max(0, Int((Double(sampleRate) * leadingSilenceSeconds).rounded()))
        }

        var minSpeechFrames: Int {
            max(1, Int((minSpeechDurationSeconds * 1_000.0 / Double(frameDurationMs)).rounded(.up)))
        }
    }

    /// Returns the absolute sample end index of the next stable segment starting at `offset`,
    /// or `nil` when not enough audio or no natural pause is available yet.
    ///
    /// Guarantees:
    /// - Never returns a hard cut inside speech.
    /// - Returned `end` satisfies `offset + minSegmentSamples <= end <= samples.count - reserveSamples`.
    /// - Leaves at least `trailingSilenceSeconds` of silence at the end of the segment and
    ///   `leadingSilenceSeconds` of silence at the start of the reserved tail.
    /// - Prefers the latest qualifying pause within `[minSegmentSeconds, maxSegmentSeconds]`.
    ///   If continuous speech exceeds `maxSegmentSeconds`, returns the first qualifying pause
    ///   once it arrives.
    static func findStableSegmentEnd(
        in samples: [Float],
        after offset: Int = 0,
        config: Config = .default
    ) -> Int? {
        samples.withUnsafeBufferPointer { buffer in
            findStableSegmentEnd(in: buffer, after: offset, config: config)
        }
    }

    /// Zero-allocation overload operating directly on an `UnsafeBufferPointer<Float>`.
    static func findStableSegmentEnd(
        in samples: UnsafeBufferPointer<Float>,
        after offset: Int = 0,
        config: Config = .default
    ) -> Int? {
        guard offset >= 0, offset < samples.count else { return nil }
        let available = samples.count - offset
        guard var scanner = SegmentScanner(available: available, config: config) else { return nil }

        let frameSamples = config.frameSamples
        for frame in 0..<scanner.frameCount {
            let start = offset + frame * frameSamples
            let end = start + frameSamples
            var sumSq: Float = 0
            for i in start..<end {
                let s = samples[i]
                sumSq += s * s
            }
            if scanner.step(frame: frame, sumSq: sumSq) {
                break
            }
        }
        return scanner.finish(offset: offset)
    }

    /// Zero-copy overload operating directly on chunked audio slices.
    static func findStableSegmentEnd(
        in samples: AudioChunkSlice,
        after offset: Int = 0,
        config: Config = .default
    ) -> Int? {
        guard offset >= 0, offset < samples.count else { return nil }
        let available = samples.count - offset
        guard var scanner = SegmentScanner(available: available, config: config) else { return nil }

        let frameSamples = config.frameSamples
        let pieces = samples.pieces
        var pieceIdx = 0
        var piecePos = 0

        // Advance cursor to `offset`.
        var skip = offset
        while pieceIdx < pieces.count && skip >= pieces[pieceIdx].count {
            skip -= pieces[pieceIdx].count
            pieceIdx += 1
        }
        piecePos = skip

        for frame in 0..<scanner.frameCount {
            var remaining = frameSamples
            var sumSq: Float = 0
            while remaining > 0 && pieceIdx < pieces.count {
                let piece = pieces[pieceIdx]
                let take = min(remaining, piece.count - piecePos)
                sumSq += piece.withUnsafeBufferPointer { buf -> Float in
                    var acc: Float = 0
                    let end = piecePos + take
                    for i in piecePos..<end {
                        let s = buf[i]
                        acc += s * s
                    }
                    return acc
                }
                piecePos += take
                remaining -= take
                if piecePos == piece.count {
                    pieceIdx += 1
                    piecePos = 0
                }
            }
            if scanner.step(frame: frame, sumSq: sumSq) {
                break
            }
        }
        return scanner.finish(offset: offset)
    }

    private struct SegmentScanner {
        let frameSamples: Int
        let frameCount: Int
        let minCutOffset: Int
        let maxCutOffset: Int
        let minSilenceFrames: Int
        let preferredMaxCutOffset: Int
        let trailingSilence: Int
        let leadingSilence: Int
        let silenceRMS: Float
        let minSpeechRMS: Float
        let minSpeechFrames: Int

        var speechFrames = 0
        var silenceRunStart: Int?
        var bestPreferredCut: Int?
        var earliestOverdueCut: Int?

        init?(available: Int, config: Config) {
            let minCutOffset = config.minSegmentSamples
            let maxCutOffset = available - config.reserveSamples
            guard minCutOffset > 0, maxCutOffset >= minCutOffset else { return nil }
            let frameSamples = config.frameSamples
            let frameCount = available / frameSamples
            guard frameCount > 0 else { return nil }

            self.frameSamples = frameSamples
            self.frameCount = frameCount
            self.minCutOffset = minCutOffset
            self.maxCutOffset = maxCutOffset
            self.minSilenceFrames = config.minSilenceFrames
            self.preferredMaxCutOffset = max(minCutOffset, config.maxSegmentSamples)
            self.trailingSilence = config.trailingSilenceSamples
            self.leadingSilence = config.leadingSilenceSamples
            self.silenceRMS = config.silenceRMS
            self.minSpeechRMS = config.minSpeechRMS
            self.minSpeechFrames = config.minSpeechFrames
        }

        mutating func considerPause(runStart: Int, runEnd: Int) {
            guard runEnd - runStart >= minSilenceFrames else { return }
            guard speechFrames >= minSpeechFrames else { return }

            let pauseStart = runStart * frameSamples
            let pauseEnd = runEnd * frameSamples
            let pauseEarliest = pauseStart + trailingSilence
            let pauseLatest = pauseEnd - leadingSilence
            guard pauseEarliest <= pauseLatest else { return }

            let earliest = max(minCutOffset, pauseEarliest)
            let latest = min(maxCutOffset, pauseLatest)
            guard earliest <= latest else { return }

            let pauseMid = pauseStart + (pauseEnd - pauseStart) / 2

            if earliest <= preferredMaxCutOffset {
                let latestPreferred = min(latest, preferredMaxCutOffset)
                let cut = min(max(pauseMid, earliest), latestPreferred)
                bestPreferredCut = cut
            } else if earliestOverdueCut == nil {
                let cut = min(max(pauseMid, earliest), latest)
                earliestOverdueCut = cut
            }
        }

        /// Returns `true` when scanning can stop early.
        mutating func step(frame: Int, sumSq: Float) -> Bool {
            let rms = (sumSq / Float(frameSamples)).squareRoot()
            let isSilent = rms.isFinite && rms <= silenceRMS

            if isSilent {
                if silenceRunStart == nil {
                    silenceRunStart = frame
                }
            } else {
                if let runStart = silenceRunStart {
                    considerPause(runStart: runStart, runEnd: frame)
                    silenceRunStart = nil
                }
                if rms.isFinite && rms >= minSpeechRMS {
                    speechFrames += 1
                }
            }

            // Once we already have a preferred pause in [min, max] and we've moved past the
            // preferred window, no later pause can replace it.
            if bestPreferredCut != nil && frame * frameSamples > preferredMaxCutOffset {
                return true
            }
            // If speech ran past maxSegmentSeconds and we found the first valid pause after it,
            // stop scanning immediately.
            return earliestOverdueCut != nil
        }

        mutating func finish(offset: Int) -> Int? {
            if let runStart = silenceRunStart {
                considerPause(runStart: runStart, runEnd: frameCount)
            }
            if let cut = bestPreferredCut {
                return offset + cut
            }
            if let cut = earliestOverdueCut {
                return offset + cut
            }
            return nil
        }
    }

    /// Returns a copy of the next stable segment starting at `offset`, or `nil` if none is ready.
    static func nextStableSegment(
        in samples: [Float],
        after offset: Int = 0,
        config: Config = .default
    ) -> [Float]? {
        guard let end = findStableSegmentEnd(in: samples, after: offset, config: config) else {
            return nil
        }
        return Array(samples[offset..<end])
    }
}

/// Fixed 1 s (64 KB) immutable chunks prevent full-buffer CoW copies on the audio tap thread
/// and avoid doubling allocations as a recording grows up to 120 s.
struct CaptureSampleBuffer {
    static let chunkSamples = 16_000
    private var sealed: [[Float]] = []
    private var tail: [Float] = []
    private(set) var count = 0

    mutating func reset(reserveFirstChunk: Bool, maxSamples: Int) {
        sealed.removeAll(keepingCapacity: false)
        tail.removeAll(keepingCapacity: false)
        count = 0
        if reserveFirstChunk {
            let maxChunks = max(1, (maxSamples + Self.chunkSamples - 1) / Self.chunkSamples)
            sealed.reserveCapacity(maxChunks)
            tail.reserveCapacity(Self.chunkSamples)
        }
    }

    mutating func append(_ buffer: UnsafeBufferPointer<Float>, limit: Int) {
        let remaining = limit - count
        guard remaining > 0, let base = buffer.baseAddress else { return }
        var copied = 0
        let toCopy = min(buffer.count, remaining)
        while copied < toCopy {
            if tail.isEmpty && tail.capacity < Self.chunkSamples {
                tail.reserveCapacity(Self.chunkSamples)
            }
            let space = Self.chunkSamples - tail.count
            let take = min(space, toCopy - copied)
            tail.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: copied), count: take))
            copied += take
            count += take
            if tail.count == Self.chunkSamples {
                let full = tail
                tail = []
                sealed.append(full)
            }
        }
    }

    /// Returns immutable references to full chunks plus a copy of only the overlapping active
    /// tail (<= 64 KB), so callers never share a CoW reference with the tap thread.
    func slice(in range: Range<Int>) -> AudioChunkSlice {
        let lo = max(0, min(count, range.lowerBound))
        let hi = max(lo, min(count, range.upperBound))
        guard lo < hi else { return .empty }

        let firstChunk = lo / Self.chunkSamples
        let lastChunk = (hi - 1) / Self.chunkSamples
        var pieces: [ArraySlice<Float>] = []
        pieces.reserveCapacity(lastChunk - firstChunk + 1)

        var chunkIdx = firstChunk
        while chunkIdx < sealed.count {
            let chunkStart = chunkIdx * Self.chunkSamples
            if chunkStart >= hi { break }
            let localStart = max(0, lo - chunkStart)
            let localEnd = min(Self.chunkSamples, hi - chunkStart)
            if localStart < localEnd {
                pieces.append(sealed[chunkIdx][localStart..<localEnd])
            }
            chunkIdx += 1
        }

        let tailStart = sealed.count * Self.chunkSamples
        if hi > tailStart {
            let localStart = max(0, lo - tailStart)
            let localEnd = min(tail.count, hi - tailStart)
            if localStart < localEnd {
                var tailCopy: [Float] = []
                tailCopy.reserveCapacity(localEnd - localStart)
                tailCopy.append(contentsOf: tail[localStart..<localEnd])
                pieces.append(tailCopy[...])
            }
        }
        return AudioChunkSlice(pieces: pieces)
    }

    mutating func drain() -> AudioChunkSlice {
        let oldSealed = sealed
        let oldTail = tail
        sealed = []
        tail = []
        count = 0
        guard !oldSealed.isEmpty || !oldTail.isEmpty else { return .empty }
        var pieces: [ArraySlice<Float>] = []
        pieces.reserveCapacity(oldSealed.count + (oldTail.isEmpty ? 0 : 1))
        for chunk in oldSealed {
            pieces.append(chunk[...])
        }
        if !oldTail.isEmpty {
            pieces.append(oldTail[...])
        }
        return AudioChunkSlice(pieces: pieces)
    }
}
