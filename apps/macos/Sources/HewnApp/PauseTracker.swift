import Accelerate
import Foundation

/// Finds out whether a part of a recording is surely free of speech.
///
/// Each frame is split into speech bands and compared with the quietest moment of the whole
/// recording. A soft last word or a breathy last syllable may be hardly louder than the room, but
/// it stands out in at least one band. Every doubt counts as speech: a wrong "quiet" would lose
/// words, a wrong "speech" only costs time.
struct PauseTracker: Sendable {
    private static let hop = 160, frame = 512
    /// Speech bands in FFT bins of 31.25 Hz: 200-800, 800-2000, 2000-4000 and 4000-7500 Hz.
    private static let bands = [6..<26, 26..<64, 64..<128, 128..<240]
    /// How many frames are averaged, and how far quiet ones may then be above the quietest 0.2 s:
    /// 6.5 dB for one frame, 4 dB for 0.08 s and 3 dB for 0.2 s. Steady noise varies almost as much.
    private static let limits: [(frames: Int, margin: Float)] = [(1, 4.5), (8, 2.5), (20, 2)]
    /// About -85 dB. Digital silence has no level of its own to compare with.
    private static let lowestFloor = SIMD4<Float>(repeating: 3e-9)
    /// Microphones often start with a few silent or rising buffers.
    private static let settling = 30

    /// The tables of the transform never change, so threads may share them.
    private struct Transform: @unchecked Sendable {
        let fft = vDSP.FFT(log2n: 9, radix: .radix2, ofType: DSPSplitComplex.self)!
    }

    /// Number of samples seen so far.
    private(set) var count = 0
    private var pending: [Float] = []
    private var pendingStart = 0
    private var lastFrame: [Float] = []
    private var lastFrameBands = SIMD4<Float>.zero
    /// Running sums of the frame energies, one more than there are frames.
    private var sums = [SIMD4<Double>.zero]
    private var floor = SIMD4<Float>(repeating: .infinity)
    private var cacheValid = false
    private var lastLoudEnd = (0, 0, 0)
    private var recentLoud = (0, 0, 0, 0, 0)
    private let transform = Transform()
    private let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: Self.frame, isHalfWindow: false)

    mutating func append(_ samples: some Collection<Float>) {
        guard !samples.isEmpty else { return }
        count += samples.count
        if samples.count >= Self.frame {
            lastFrame.removeAll(keepingCapacity: true)
            if lastFrame.capacity < Self.frame { lastFrame.reserveCapacity(Self.frame) }
            lastFrame.append(contentsOf: samples.suffix(Self.frame))
        } else {
            if lastFrame.capacity < Self.frame { lastFrame.reserveCapacity(Self.frame) }
            let overflow = lastFrame.count + samples.count - Self.frame
            if overflow > 0 {
                lastFrame.removeFirst(overflow)
            }
            lastFrame.append(contentsOf: samples)
        }
        if lastFrame.count == Self.frame {
            lastFrameBands = lastFrame.withUnsafeBufferPointer { bandEnergy($0) }
        }

        pending.append(contentsOf: samples)
        var start = pendingStart
        var floorChangedThisAppend = false
        while start + Self.frame <= pending.count {
            let bands = pending.withUnsafeBufferPointer { buf in
                bandEnergy(UnsafeBufferPointer(start: buf.baseAddress!.advanced(by: start), count: Self.frame))
            }
            if add(bands) {
                floorChangedThisAppend = true
            }
            start += Self.hop
        }
        if start == pending.count {
            pending.removeAll(keepingCapacity: true)
            pendingStart = 0
        } else if start >= Self.frame * 2 && start * 2 >= pending.count {
            pending.removeFirst(start)
            pendingStart = 0
        } else {
            pendingStart = start
        }

        if floorChangedThisAppend {
            cacheValid = false
        } else if !cacheValid && floor.x.isFinite {
            refreshCaches()
        }
    }

    /// Returns `true` if `floor` changed during this frame.
    private mutating func add(_ bands: SIMD4<Float>) -> Bool {
        sums.append(sums.last! + SIMD4<Double>(bands))
        var floorChanged = false
        let averaged = Self.limits.last!.frames
        if frames >= Self.settling + averaged {
            let nextFloor = pointwiseMin(floor, pointwiseMax(average(averaged, upTo: frames), Self.lowestFloor))
            if any(nextFloor .!= floor) {
                floor = nextFloor
                floorChanged = true
            }
        }
        if !floorChanged && cacheValid {
            if frames >= Self.limits[0].frames && any(average(Self.limits[0].frames, upTo: frames) .> floor * Self.limits[0].margin) {
                lastLoudEnd.0 = frames
            }
            if frames >= Self.limits[1].frames && any(average(Self.limits[1].frames, upTo: frames) .> floor * Self.limits[1].margin) {
                lastLoudEnd.1 = frames
            }
            if frames >= Self.limits[2].frames && any(average(Self.limits[2].frames, upTo: frames) .> floor * Self.limits[2].margin) {
                lastLoudEnd.2 = frames
            }
            if any(average(1, upTo: frames) .> floor * 20) {
                recentLoud = (recentLoud.1, recentLoud.2, recentLoud.3, recentLoud.4, frames)
            }
        }
        return floorChanged
    }

    private mutating func refreshCaches() {
        func latestLoud(length: Int, margin: Float) -> Int {
            guard frames >= length else { return 0 }
            let threshold = floor * margin
            for end in stride(from: frames, through: length, by: -1) {
                if any(average(length, upTo: end) .> threshold) {
                    return end
                }
            }
            return 0
        }
        lastLoudEnd = (
            latestLoud(length: Self.limits[0].frames, margin: Self.limits[0].margin),
            latestLoud(length: Self.limits[1].frames, margin: Self.limits[1].margin),
            latestLoud(length: Self.limits[2].frames, margin: Self.limits[2].margin)
        )
        let speechThreshold = floor * 20
        var hits = (0, 0, 0, 0, 0)
        var found = 0
        for end in stride(from: frames, through: 1, by: -1) {
            if any(average(1, upTo: end) .> speechThreshold) {
                switch found {
                case 0: hits.4 = end
                case 1: hits.3 = end
                case 2: hits.2 = end
                case 3: hits.1 = end
                default: hits.0 = end
                }
                found += 1
                if found == 5 { break }
            }
        }
        recentLoud = hits
        cacheValid = true
    }

    private var frames: Int { sums.count - 1 }

    private func average(_ count: Int, upTo end: Int) -> SIMD4<Float> {
        SIMD4<Float>((sums[end] - sums[end - count]) / Double(count))
    }

    /// Whether nothing but the room can be heard from `start` to the last sample.
    func isQuiet(from start: Int) -> Bool {
        guard floor.x.isFinite, start >= 0, count - start >= Self.frame, lastFrame.count == Self.frame else {
            return false
        }
        let first = start / Self.hop
        if cacheValid {
            if first + Self.limits[0].frames <= frames && lastLoudEnd.0 >= first + Self.limits[0].frames {
                return false
            }
            if first + Self.limits[1].frames <= frames && lastLoudEnd.1 >= first + Self.limits[1].frames {
                return false
            }
            if first + Self.limits[2].frames <= frames && lastLoudEnd.2 >= first + Self.limits[2].frames {
                return false
            }
        } else {
            for (length, margin) in Self.limits where first + length <= frames {
                for end in (first + length)...frames where any(average(length, upTo: end) .> floor * margin) { return false }
            }
        }
        // The last samples do not fill a frame yet.
        return all(lastFrameBands .<= floor * Self.limits[0].margin)
    }

    /// Whether at least 0.05 s from `start` on is much louder than the room.
    func hasSpeech(from start: Int) -> Bool {
        guard floor.x.isFinite else { return false }
        if cacheValid && start >= 0 {
            return recentLoud.0 >= start / Self.hop + 1
        }
        var loud = 0
        for end in stride(from: start / Self.hop + 1, through: frames, by: 1) where any(average(1, upTo: end) .> floor * 20) {
            loud += 1
            if loud == 5 { return true }
        }
        return false
    }

    private func bandEnergy(_ samples: UnsafeBufferPointer<Float>) -> SIMD4<Float> {
        let half = Self.frame / 2
        return withUnsafeTemporaryAllocation(of: Float.self, capacity: Self.frame) { input in
            withUnsafeTemporaryAllocation(of: Float.self, capacity: half) { real in
                withUnsafeTemporaryAllocation(of: Float.self, capacity: half) { imaginary in
                    withUnsafeTemporaryAllocation(of: Float.self, capacity: half) { power in
                        window.withUnsafeBufferPointer { windowBuf in
                            vDSP_vmul(
                                samples.baseAddress!, 1,
                                windowBuf.baseAddress!, 1,
                                input.baseAddress!, 1,
                                vDSP_Length(Self.frame)
                            )
                        }
                        var split = DSPSplitComplex(realp: real.baseAddress!, imagp: imaginary.baseAddress!)
                        input.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { complexPtr in
                            vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(half))
                        }
                        transform.fft.forward(input: split, output: &split)
                        vDSP_zvmags(&split, 1, power.baseAddress!, 1, vDSP_Length(half))
                        var bands = SIMD4<Float>.zero
                        let powerBase = power.baseAddress!
                        for (i, band) in Self.bands.enumerated() {
                            var sum: Float = 0
                            vDSP_sve(powerBase.advanced(by: band.lowerBound), 1, &sum, vDSP_Length(band.count))
                            bands[i] = sum
                        }
                        // The energy of one sample: 4 from zrip, the frame length, and 0.375 of the window.
                        return bands / (4 * Float(Self.frame * Self.frame) * 0.375 / 2)
                    }
                }
            }
        }
    }
}
