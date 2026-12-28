#if canImport(AVFoundation)
import AVFoundation
#endif
import Dispatch
import Foundation

/// The parts of an audio player that the cue needs. Every call can block while the output route
/// opens, so `RecordingCue` makes them only on its own queue.
protocol RecordingCuePlayer: AnyObject {
    func prepare()
    func playFromStart()
    func stopAndRewind()
}

/// Plays a quiet, short, synthesized UI cue when microphone capture is ready.
/// Uses an in-memory PCM WAV buffer with no external assets, files, network access, or
/// microphone usage.
///
/// Opening a sleeping Bluetooth output can block the caller for a long time, whichever microphone
/// is in use. All player work therefore runs on a private serial queue: `play()` and `stop()` return
/// at once, and the recorder animation never waits for the output device.
final class RecordingCue: @unchecked Sendable {
    /// A cue still queued after this long would land in the user's speech, so it is dropped.
    static let maximumQueueDelay: TimeInterval = 0.5

    private let queue: DispatchQueue
    private let makePlayer: () -> (any RecordingCuePlayer)?
    private let now: @Sendable () -> TimeInterval

    private let lock = NSLock()
    /// Guarded by `lock`. Each `play()` or `stop()` makes every earlier queued play stale.
    private var latestRequest: UInt64 = 0

    // Used only on `queue`.
    private var player: (any RecordingCuePlayer)?
    private var hasPlayed = false

    init(
        queue: DispatchQueue = DispatchQueue(label: "dev.nullkind.hewn.audio.cue", qos: .userInteractive),
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        makePlayer: @escaping () -> (any RecordingCuePlayer)?
    ) {
        self.queue = queue
        self.now = now
        self.makePlayer = makePlayer
        // Prepare ahead of the first press so a ready output plays without delay.
        queue.async { [self] in _ = loadPlayer() }
    }

    func play() {
        let request = nextRequest()
        let requestedAt = now()
        queue.async { [self] in
            guard isLatest(request) else { return }
            guard let player = loadPlayer() else { return }
            // Loading can block too, so decide only when the player is ready to start.
            guard isLatest(request), now() - requestedAt <= Self.maximumQueueDelay else { return }
            hasPlayed = true
            player.playFromStart()
        }
    }

    /// Drops a cue that has not started and silences one that has. If a play is blocked in the
    /// audio system, the queued stop runs as soon as that call returns.
    func stop() {
        _ = nextRequest()
        queue.async { [self] in
            guard hasPlayed, let player else { return }
            hasPlayed = false
            player.stopAndRewind()
            player.prepare()
        }
    }

    private func nextRequest() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        latestRequest &+= 1
        return latestRequest
    }

    private func isLatest(_ request: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return latestRequest == request
    }

    private func loadPlayer() -> (any RecordingCuePlayer)? {
        if let player { return player }
        player = makePlayer()
        player?.prepare()
        return player
    }
}

#if canImport(AVFoundation)
extension RecordingCue {
    convenience init() {
        self.init(makePlayer: { SystemRecordingCuePlayer() })
    }
}

private final class SystemRecordingCuePlayer: RecordingCuePlayer {
    private static let volume: Float = 0.85

    private let player: AVAudioPlayer

    init?() {
        guard let player = try? AVAudioPlayer(
            data: RecordingCueWave.makeData(),
            fileTypeHint: AVFileType.wav.rawValue
        ) else { return nil }
        player.numberOfLoops = 0
        player.volume = Self.volume
        self.player = player
    }

    func prepare() {
        player.prepareToPlay()
    }

    func playFromStart() {
        if player.isPlaying {
            player.stop()
        }
        player.currentTime = 0
        player.play()
    }

    func stopAndRewind() {
        player.stop()
        player.currentTime = 0
    }
}
#endif
