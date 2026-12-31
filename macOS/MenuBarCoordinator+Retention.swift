import Foundation

// What happens to a session's audio once it stops, kept apart from the state machine.
// The rules themselves live in `StorageService` (SessionRetention.swift); this is the glue
// that picks names and reports the outcome.
extension MenuBarCoordinator {
    /// Ends a transcribed session. `usableTranscribedTracks` is nil when there is no usable
    /// transcript; then every file that holds audio is kept, never deleted.
    func closeSession(
        _ session: RecordingSession,
        files: SessionFiles,
        transcriptURL: URL?,
        usableTranscribedTracks: Set<URL>?,
        warning: String
    ) {
        let baseName = transcriptURL?.deletingPathExtension().lastPathComponent
            ?? StorageService.baseName(title: session.title, startTime: session.startTime)

        if let transcriptURL, let transcribed = usableTranscribedTracks {
            // Tracks that failed outright, or were never transcribed, are kept so the
            // missing side can be re-transcribed.
            let outcome = storageService.closeAfterTranscript(
                session,
                files: files,
                transcribed: transcribed,
                transcriptName: transcriptURL.lastPathComponent,
                baseName: baseName,
                in: settingsStore.saveFolderURL
            )
            setStatusMessage(Self.finishedStatusMessage(warning: warning, outcome: outcome))
        } else {
            let outcome = retainAllAudio(of: session, files: files, baseName: baseName)
            setStatusMessage(
                Self.noTranscriptStatusMessage(didWriteTranscript: transcriptURL != nil, outcome: outcome),
                isError: outcome.kept.isEmpty || !outcome.isComplete
            )
        }
    }

    /// Moves every file of the session that holds audio to the save folder. The session
    /// folder goes only when all of them moved.
    func retainAllAudio(of session: RecordingSession, files: SessionFiles, baseName: String? = nil) -> RetentionOutcome {
        storageService.retainAudio(
            of: files,
            files.audioFiles(for: session.audioSource),
            baseName: baseName ?? StorageService.baseName(title: session.title, startTime: session.startTime),
            in: settingsStore.saveFolderURL
        )
    }

    /// Recovery of a session whose transcript was saved but whose audio did not all move:
    /// only moves what is left, named after the transcript. Never re-transcribes.
    func retainLeftoverAudio(of session: RecordingSession, files: SessionFiles, transcriptName: String) {
        let outcome = retainAllAudio(
            of: session,
            files: files,
            baseName: (transcriptName as NSString).deletingPathExtension
        )
        guard !outcome.kept.isEmpty || !outcome.isComplete else { return }
        setStatusMessage(
            "Moved leftover audio for \(session.title).\(Self.retainedAudioSuffix(outcome))",
            isError: !outcome.isComplete
        )
    }
}
