import Foundation

/// Problems detected in a live recording. Each flag is independent; the coordinator shows
/// only the most urgent one (`MenuBarCoordinator.captureWarningMessage`).
struct CaptureHealth: Equatable, Sendable {
    var writeError: String?
    var lowDisk = false
    var systemStalled = false
    var microphoneStopped = false
    var microphoneSilent = false
    var systemSilent = false
    var outputChanged = false
}

/// Per-recording state behind `CaptureHealth`: when each track's frames last advanced.
/// A value type with no I/O; the coordinator feeds it one reading per timer tick.
struct CaptureHealthTracker {
    /// Frames that have not advanced for this long mean a track stopped delivering.
    static let stallSeconds: TimeInterval = 5
    /// Free space is read at most this often while recording.
    static let diskCheckIntervalSeconds: TimeInterval = 30

    let startedAt: Date
    private var lastFrames: Int64 = 0
    private var lastFrameAdvance: Date
    private var lastMicrophoneFrames: Int64 = 0
    private var lastMicrophoneAdvance: Date
    private var lastDiskCheck: Date?
    private(set) var lowDisk = false

    init(startedAt: Date) {
        self.startedAt = startedAt
        lastFrameAdvance = startedAt
        lastMicrophoneAdvance = startedAt
    }

    mutating func update(
        now: Date,
        system: SystemCaptureSnapshot?,
        microphone: MicrophoneCaptureSnapshot?
    ) -> CaptureHealth {
        let elapsed = now.timeIntervalSince(startedAt)
        let pastGrace = elapsed >= TimeInterval(MenuBarCoordinator.silenceGraceSeconds)
        var health = CaptureHealth(lowDisk: lowDisk)

        if let system {
            if system.frames != lastFrames {
                lastFrames = system.frames
                lastFrameAdvance = now
            }
            health.writeError = system.writeError
            health.systemStalled = now.timeIntervalSince(lastFrameAdvance) >= Self.stallSeconds
            health.systemSilent = pastGrace && !system.heardAudio
            health.outputChanged = system.outputDeviceChanged
        }

        if let microphone {
            if microphone.frames != lastMicrophoneFrames {
                lastMicrophoneFrames = microphone.frames
                lastMicrophoneAdvance = now
            }
            // A microphone write failure is the same data loss as a system one.
            health.writeError = health.writeError ?? microphone.writeError
            health.microphoneStopped = !microphone.isRunning
                || now.timeIntervalSince(lastMicrophoneAdvance) >= Self.stallSeconds
            // "Heard" means some sample rose above -50 dBFS: a working microphone's room
            // noise sits above it; a dead or muted input reads -120 to -160.
            health.microphoneSilent = pastGrace && !microphone.heardAudio
        }

        return health
    }

    /// True when free space is due for another read; records the read time.
    mutating func shouldCheckDisk(now: Date) -> Bool {
        if let lastDiskCheck, now.timeIntervalSince(lastDiskCheck) < Self.diskCheckIntervalSeconds {
            return false
        }
        lastDiskCheck = now
        return true
    }

    mutating func recordDiskSpace(availableBytes: Int64?) {
        lowDisk = DiskSpace.isLowWhileRecording(availableBytes: availableBytes)
    }
}

/// Free-space thresholds. Meeting Audio writes about 1 GB per hour uncompressed.
enum DiskSpace {
    static let minimumToStartBytes: Int64 = 2_000_000_000
    static let warningWhileRecordingBytes: Int64 = 1_000_000_000

    /// Message refusing to start, or nil when there is room. Unknown space does not block.
    static func startRefusal(availableBytes: Int64?) -> String? {
        guard let availableBytes, availableBytes < minimumToStartBytes else { return nil }
        return "Not enough disk space to record: \(gigabytes(availableBytes)) free, 2 GB needed."
    }

    static func isLowWhileRecording(availableBytes: Int64?) -> Bool {
        guard let availableBytes else { return false }
        return availableBytes < warningWhileRecordingBytes
    }

    static func gigabytes(_ bytes: Int64) -> String {
        String(format: "%.1f GB", Double(bytes) / 1_000_000_000)
    }
}
