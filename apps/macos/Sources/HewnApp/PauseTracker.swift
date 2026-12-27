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
    private var lastFrame: [Float] = []
    /// Running sums of the frame energies, one more than there are frames.
    private var sums = [SIMD4<Double>.zero]
    private var floor = SIMD4<Float>(repeating: .infinity)
    private let transform = Transform()
    private let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: Self.frame, isHalfWindow: false)

    mutating func append(_ samples: some Collection<Float>) {
        count += samples.count
        lastFrame = Array((lastFrame + samples.suffix(Self.frame)).suffix(Self.frame))
        pending.append(contentsOf: samples)
        var start = 0
        while start + Self.frame <= pending.count {
            add(bandEnergy(pending[start..<start + Self.frame]))
            start += Self.hop
        }
        pending.removeFirst(start)
    }

    private mutating func add(_ bands: SIMD4<Float>) {
        sums.append(sums.last! + SIMD4<Double>(bands))
        let averaged = Self.limits.last!.frames
        if frames >= Self.settling + averaged {
            floor = pointwiseMin(floor, pointwiseMax(average(averaged, upTo: frames), Self.lowestFloor))
        }
    }

    private var frames: Int { sums.count - 1 }

    private func average(_ count: Int, upTo end: Int) -> SIMD4<Float> {
        SIMD4<Float>((sums[end] - sums[end - count]) / Double(count))
    }

    /// Whether nothing but the room can be heard from `start` to the last sample.
    func isQuiet(from start: Int) -> Bool {
        guard floor.x.isFinite, start >= 0, count - start >= Self.frame else { return false }
        let first = start / Self.hop
        for (length, margin) in Self.limits where first + length <= frames {
            for end in (first + length)...frames where any(average(length, upTo: end) .> floor * margin) { return false }
        }
        // The last samples do not fill a frame yet.
        return all(bandEnergy(lastFrame[...]) .<= floor * Self.limits[0].margin)
    }

    /// Whether at least 0.05 s from `start` on is much louder than the room.
    func hasSpeech(from start: Int) -> Bool {
        guard floor.x.isFinite else { return false }
        var loud = 0
        for end in stride(from: start / Self.hop + 1, through: frames, by: 1) where any(average(1, upTo: end) .> floor * 20) {
            loud += 1
            if loud == 5 { return true }
        }
        return false
    }

    private func bandEnergy(_ samples: ArraySlice<Float>) -> SIMD4<Float> {
        let input = vDSP.multiply(samples, window)
        var real = [Float](repeating: 0, count: Self.frame / 2), imaginary = real
        var power = real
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
        // The energy of one sample: 4 from zrip, the frame length, and 0.375 of the window.
        return bands / (4 * Float(Self.frame * Self.frame) * 0.375 / 2)
    }
}
