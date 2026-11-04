import Foundation
import AVFoundation

@MainActor
final class RecordingService {
    private var recorder: AVAudioRecorder?

    nonisolated static func microphoneAccessGranted(for status: AVAuthorizationStatus) -> Bool? {
        switch status {
        case .authorized: return true
        case .denied, .restricted: return false
        case .notDetermined: return nil
        @unknown default: return false
        }
    }

    func requestMicrophonePermission() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if let resolved = Self.microphoneAccessGranted(for: status) { return resolved }

        return await AVCaptureDevice.requestAccess(for: .audio)
    }

    func startRecording(to url: URL) throws {
        stopRecording()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        recorder = try AVAudioRecorder(
            url: url,
            settings: CaptureAudioFormat.settings(sampleRate: 44_100, channels: 1)
        )
        recorder?.prepareToRecord()
        guard recorder?.record() == true else {
            throw RecordingError.couldNotStart
        }
    }

    func stopRecording() {
        recorder?.stop()
        recorder = nil
    }
}

enum RecordingError: LocalizedError {
    case couldNotStart

    var errorDescription: String? {
        "Could not start recorder."
    }
}
