import Foundation
import Speech
import AVFoundation
import CoreMedia

@MainActor
final class TranscriptionService {
    /// Most contextual strings passed to the analyzer. Calendar invites can list hundreds of
    /// attendees; the hint helps names and rare terms, not a whole directory.
    nonisolated static let maxContextualStrings = 100

    /// Accurate, final-only results for finished files. The progressive preset adds
    /// `.fastResults`, which trades word accuracy for latency TokDown never uses.
    private nonisolated static func makeTranscriber(locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: [.audioTimeRange]
        )
    }

    /// Resolves the speech locale and installs its model if needed. `onDownload` runs once,
    /// before a download starts, so the caller can show progress.
    @discardableResult
    func prepareModel(onDownload: () -> Void = {}) async throws -> Locale {
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current) else {
            throw TranscriptionError.modelNotInstalled(Locale.current.identifier)
        }
        let transcriber = Self.makeTranscriber(locale: locale)
        switch await AssetInventory.status(forModules: [transcriber]) {
        case .installed:
            return locale
        case .supported, .downloading:
            onDownload()
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
            return locale
        case .unsupported:
            throw TranscriptionError.modelNotInstalled(locale.identifier)
        @unknown default:
            return locale
        }
    }

    /// Final transcript lines for one audio file, without speaker labels.
    func transcribe(audioURL: URL, contextualStrings: [String] = []) async throws -> [TranscriptLine] {
        let locale = try await prepareModel()

        // Scale the watchdog to the recording length. A fixed 5-min cap silently
        // failed long recordings ("(Transcription failed)" on good audio); on-device
        // transcription runs faster than real time, so duration + generous slack is
        // a safe upper bound that still catches a genuinely hung analyzer.
        let timeoutSeconds = Self.transcriptionTimeoutSeconds(forAudioAt: audioURL)

        return try await withThrowingTaskGroup(of: [TranscriptLine].self) { group in
            group.addTask {
                let transcriber = Self.makeTranscriber(locale: locale)
                let options = SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .lingering)
                let analyzer = SpeechAnalyzer(modules: [transcriber], options: options)
                if !contextualStrings.isEmpty {
                    let context = AnalysisContext()
                    context.contextualStrings[.general] = contextualStrings
                    try await analyzer.setContext(context)
                }
                let audioFile = try AVAudioFile(forReading: audioURL)
                try await analyzer.start(inputAudioFile: audioFile, finishAfterFile: true)

                var lines: [TranscriptLine] = []
                for try await result in transcriber.results where result.isFinal {
                    let seconds = CMTimeGetSeconds(result.range.start)
                    let text = String(result.text.characters)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        lines.append(TranscriptLine(timestamp: seconds, text: text))
                    }
                }
                _ = analyzer  // must follow the async loop — prevents ARC from dropping before pipeline drains
                return lines
            }

            group.addTask {
                try await Task.sleep(for: .seconds(timeoutSeconds))
                throw TranscriptionError.timeout
            }

            defer { group.cancelAll() }
            guard let result = try await group.next() else {
                throw TranscriptionError.timeout
            }
            return result
        }
    }

    /// Releases speech models kept warm across sequential tracks once a session is done.
    func releaseRetainedModels() async {
        await SpeechModels.endRetention()
    }

    /// Recognition hints: meeting title, organizer and attendee names, then the user's
    /// vocabulary. Trimmed, de-duplicated case-insensitively, capped.
    nonisolated static func contextualStrings(meeting: UpcomingMeeting?, vocabulary: [String]) -> [String] {
        var candidates: [String] = []
        if let meeting {
            candidates.append(meeting.title)
            candidates.append(contentsOf: ([meeting.organizer] + meeting.attendees).compactMap { $0?.name })
        }
        candidates.append(contentsOf: vocabulary)

        var seen = Set<String>()
        var strings: [String] = []
        for candidate in candidates {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { continue }
            strings.append(trimmed)
            if strings.count == maxContextualStrings { break }
        }
        return strings
    }

    /// Watchdog budget: at least 5 min, otherwise ~2x the audio duration plus a
    /// 60s floor for model warm-up. Falls back to a long default if duration is
    /// unreadable rather than risking a premature timeout.
    nonisolated static func transcriptionTimeoutSeconds(forAudioAt url: URL) -> Int {
        guard let duration = audioDurationSeconds(at: url), duration > 0 else {
            return unknownDurationTimeoutSeconds
        }
        return transcriptionTimeoutSeconds(forDurationSeconds: duration)
    }

    /// Long default when duration is unreadable — never risk a premature timeout on
    /// a recording we simply couldn't measure.
    nonisolated static let unknownDurationTimeoutSeconds = 1_800

    nonisolated static func transcriptionTimeoutSeconds(forDurationSeconds duration: Double) -> Int {
        guard duration > 0 else { return unknownDurationTimeoutSeconds }
        return max(300, Int(duration * 2) + 60)
    }

    private nonisolated static func audioDurationSeconds(at url: URL) -> Double? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let sampleRate = file.fileFormat.sampleRate
        guard sampleRate > 0 else { return nil }
        return Double(file.length) / sampleRate
    }
}

enum TranscriptionError: LocalizedError {
    case modelNotInstalled(String)
    case timeout

    var errorDescription: String? {
        switch self {
        case .modelNotInstalled(let locale):
            return "Speech model not available for \(locale)."
        case .timeout:
            return "Transcription timed out. The speech model may be unavailable or the recording too long."
        }
    }
}
