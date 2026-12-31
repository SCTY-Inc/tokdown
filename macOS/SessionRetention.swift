import AVFoundation
import Foundation

/// One audio file a session folder may hold, and the suffix it gets when kept in the save folder.
struct SessionAudio: Equatable {
    let url: URL
    let keptNameSuffix: String
}

/// Result of moving a session's audio into the save folder.
struct RetentionOutcome: Equatable {
    var kept: [URL] = []
    /// Audio that could not be moved. It is still in the session folder, which was left in
    /// place so the next launch tries again.
    var stranded: [URL] = []
    /// Set when the session folder was deleted (or deleting it failed).
    var cleanup: FileCleanupResult?

    var isComplete: Bool { stranded.isEmpty }
}

extension SessionFiles {
    /// `mixed.m4a`: written by builds that mixed the tracks before transcribing.
    var legacyMix: URL { folder.appendingPathComponent("mixed.m4a") }

    /// Every file that can hold part of the recording, with its name suffix when kept.
    func audioFiles(for source: AudioSource) -> [SessionAudio] {
        [
            SessionAudio(url: primaryAudio, keptNameSuffix: source == .systemAudio ? "-system" : ""),
            SessionAudio(url: microphoneAudio, keptNameSuffix: "-microphone"),
            SessionAudio(url: legacyMix, keptNameSuffix: "-mixed")
        ]
    }
}

/// The one place that decides what session audio survives. Retention goes by what is on
/// disk, never by whether a file opens: a file AVFoundation cannot read may still hold
/// recoverable audio, and treating it as absent would delete it with the folder.
extension StorageService {
    /// On disk with at least one byte, unless it opens as audio with zero frames (a
    /// header-only capture). A file that does not open at all counts as holding data.
    func holdsData(_ url: URL) -> Bool {
        let size = (try? fileManager.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
        guard (size ?? 0) > 0 else { return false }
        if let file = try? AVAudioFile(forReading: url), file.length == 0 { return false }
        return true
    }

    /// No usable transcript (or the session is being given up on): moves every listed file
    /// that holds data to `folder`, and deletes the session folder only if all of them moved.
    func retainAudio(
        of files: SessionFiles,
        _ audio: [SessionAudio],
        baseName: String,
        in folder: URL
    ) -> RetentionOutcome {
        var outcome = move(audio, baseName: baseName, to: folder)
        if outcome.isComplete { outcome.cleanup = deleteSession(files) }
        return outcome
    }

    /// A usable transcript was saved: keeps every track that was not transcribed (failed,
    /// or never attempted), then deletes the session. If a track cannot be moved, the folder
    /// stays and its manifest records the transcript, so recovery only moves the audio
    /// instead of writing a second transcript; the transcribed tracks are deleted then.
    func closeAfterTranscript(
        _ session: RecordingSession,
        files: SessionFiles,
        transcribed: Set<URL>,
        transcriptName: String,
        baseName: String,
        in folder: URL
    ) -> RetentionOutcome {
        // The legacy mix is derived from the tracks, so a transcript makes it redundant.
        let remaining = files.audioFiles(for: session.audioSource)
            .filter { !transcribed.contains($0.url) && $0.url != files.legacyMix }
        var outcome = move(remaining, baseName: baseName, to: folder)
        if outcome.isComplete {
            outcome.cleanup = deleteSession(files)
            return outcome
        }

        var marked = session
        marked.savedTranscript = transcriptName
        // Unmarked, the next launch re-transcribes everything: a duplicate transcript,
        // never lost audio. So the transcribed tracks go only once the mark is on disk.
        guard (try? saveSession(marked, in: files)) != nil else { return outcome }
        for url in transcribed.union([files.legacyMix]) {
            try? fileManager.removeItem(at: url)
        }
        return outcome
    }

    private func move(_ audio: [SessionAudio], baseName: String, to folder: URL) -> RetentionOutcome {
        var outcome = RetentionOutcome()
        for item in audio where holdsData(item.url) {
            if let kept = retainAudio(item.url, baseName: baseName + item.keptNameSuffix, in: folder) {
                outcome.kept.append(kept)
            } else {
                outcome.stranded.append(item.url)
            }
        }
        return outcome
    }
}
