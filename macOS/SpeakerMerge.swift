import Foundation

/// One track's transcription in a session: the speaker label applied to its lines and
/// either the lines or the error that stopped it.
struct TrackTranscription {
    let speaker: String?
    let audioURL: URL
    let result: Result<[TranscriptLine], Error>
}

/// Lines from every track that produced text, plus what to tell the user about the rest.
struct CombinedTranscript {
    let lines: [TranscriptLine]
    /// Tracks whose transcription threw while another track still produced text.
    let failedAudioURLs: [URL]
    let warning: String?
    let firstError: Error?
}

/// Pure merging of per-speaker transcripts. No audio, no I/O.
enum SpeakerMerge {
    /// Matching window for echo detection, in seconds either side of a "Me" line.
    static let echoWindowSeconds: TimeInterval = 5
    /// Share of a "Me" line's words that must appear in a nearby "Them" line to drop it.
    static let echoWordShare = 0.6
    /// Shorter "Me" lines ("yeah", "sounds good") are never treated as echo.
    static let echoMinimumWords = 3

    /// Labels each track's lines, drops microphone echo of the remote side, and orders the
    /// result by time. A track that failed or produced nothing yields a warning when
    /// another track still produced text.
    static func combine(_ tracks: [TrackTranscription]) -> CombinedTranscript {
        var labeled: [[TranscriptLine]] = []
        var problems: [(track: TrackTranscription, error: Error?)] = []
        for track in tracks {
            switch track.result {
            case .success(let lines) where !lines.isEmpty:
                labeled.append(lines.map {
                    TranscriptLine(timestamp: $0.timestamp, text: $0.text, speaker: track.speaker)
                })
            case .success:
                problems.append((track, nil))
            case .failure(let error):
                problems.append((track, error))
            }
        }

        let firstError = problems.lazy.compactMap(\.error).first
        guard !labeled.isEmpty else {
            return CombinedTranscript(lines: [], failedAudioURLs: [], warning: nil, firstError: firstError)
        }

        let all = labeled.flatMap { $0 }
        let them = all.filter { $0.speaker == TranscriptLine.them }
        let others = all.filter { $0.speaker != TranscriptLine.them }
        let merged = merge(them + removingEchoes(from: others, matching: them))

        let warning = problems.map { problem in
            let side = problem.track.speaker == TranscriptLine.them ? "system audio" : "microphone"
            if let error = problem.error {
                return "Could not transcribe \(side): \(error.localizedDescription)"
            }
            return "No speech found in \(side) audio."
        }.joined(separator: " ")

        return CombinedTranscript(
            lines: merged,
            failedAudioURLs: problems.filter { $0.error != nil }.map(\.track.audioURL),
            warning: warning.isEmpty ? nil : warning,
            firstError: firstError
        )
    }

    /// Orders lines by timestamp; equal timestamps keep their input order.
    static func merge(_ lines: [TranscriptLine]) -> [TranscriptLine] {
        lines.enumerated()
            .sorted { ($0.element.timestamp, $0.offset) < ($1.element.timestamp, $1.offset) }
            .map(\.element)
    }

    /// Drops "Me" lines that repeat a nearby "Them" line: the microphone hearing the remote
    /// side through speakers. A line goes when at least 60% of its words appear in one
    /// "Them" line starting within ±5 s. Lines under three words always stay.
    static func removingEchoes(from me: [TranscriptLine], matching them: [TranscriptLine]) -> [TranscriptLine] {
        let theirWords = them.map { (timestamp: $0.timestamp, words: Set(normalizedWords($0.text))) }
        return me.filter { line in
            let words = normalizedWords(line.text)
            guard words.count >= echoMinimumWords else { return true }
            let isEcho = theirWords.contains { candidate in
                guard abs(candidate.timestamp - line.timestamp) <= echoWindowSeconds else { return false }
                let shared = words.filter { candidate.words.contains($0) }.count
                return Double(shared) / Double(words.count) >= echoWordShare
            }
            return !isEcho
        }
    }

    static func normalizedWords(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }
}
