import AVFoundation
import Foundation

/// On-disk record of one capture, written before audio starts. A folder that still exists at
/// launch is a recording that never reached a transcript: restart, crash, or power loss.
struct RecordingSession: Codable {
    let startTime: Date
    let title: String
    let audioSource: AudioSource
    let meeting: UpcomingMeeting?
    var recoveryAttempts = 0
    /// Name of the transcript already saved for this session. Set only when a track could
    /// not be moved after a usable transcript; recovery then moves audio, never re-transcribes.
    var savedTranscript: String?
}

/// Fixed layout of one session folder under TokDown's Application Support directory.
struct SessionFiles {
    let folder: URL

    var manifest: URL { folder.appendingPathComponent("session.json") }
    /// System audio for Meeting Audio; the only track for Microphone Only.
    var primaryAudio: URL { folder.appendingPathComponent("primary.caf") }
    var microphoneAudio: URL { folder.appendingPathComponent("microphone.caf") }

    /// Readable with at least one frame: worth transcribing. Never use this to decide what
    /// to keep; see `StorageService.holdsData`.
    func hasAudio(at url: URL) -> Bool {
        guard let file = try? AVAudioFile(forReading: url) else { return false }
        return file.length > 0
    }
}

enum CaptureAudioFormat {
    /// 16-bit PCM in CAF. A killed process leaves this readable up to the last flush; AAC in
    /// `.m4a` or `.caf` leaves it unreadable. ADTS also survives but misreports duration.
    /// Costs about 1 GB per hour of Meeting Audio until the session is deleted.
    static func settings(sampleRate: Double, channels: AVAudioChannelCount) -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]
    }
}
