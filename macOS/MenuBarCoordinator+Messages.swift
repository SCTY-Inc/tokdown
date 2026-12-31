import Foundation

// Pure status-message and naming helpers, kept apart from the coordinator's state machine.
extension MenuBarCoordinator {
    nonisolated static func meetingsStatusMessage(
        for accessState: CalendarService.CalendarReadAccessState,
        currentStatusMessage: String?
    ) -> String? {
        if let currentStatusMessage,
           !isCalendarStatusMessage(currentStatusMessage) {
            return currentStatusMessage
        }

        switch accessState {
        case .allowed:
            return nil
        case .upgradeRequired:
            return calendarUpgradeMessage
        case .denied:
            return calendarDeniedMessage
        }
    }

    nonisolated private static let calendarUpgradeMessage = "Calendar access upgrade required to read upcoming meetings."
    nonisolated private static let calendarDeniedMessage = "Calendar access denied. Enable Calendar access in System Settings to load upcoming meetings."

    nonisolated private static func isCalendarStatusMessage(_ message: String) -> Bool {
        message == calendarUpgradeMessage || message == calendarDeniedMessage
    }

    nonisolated static func cleanupStatusMessage(
        currentStatusMessage: String?,
        cleanupResult: FileCleanupResult
    ) -> String? {
        guard case let .failed(message) = cleanupResult else { return currentStatusMessage }
        return "Saved transcript, but failed to delete session audio: \(message)"
    }

    /// Grace period before warning that a track looks silent. Long enough to ignore the
    /// first second of warm-up / leading silence, short enough to let the user fix the
    /// route (or stop) before losing the whole recording.
    nonisolated static let silenceGraceSeconds = 8

    /// The most urgent live warning, or nil when the capture looks healthy. Order: data
    /// loss now (write error, low disk), a track that stopped, a track that never heard
    /// anything, then a routing change that may lose part of the meeting.
    nonisolated static func captureWarningMessage(for health: CaptureHealth) -> String? {
        if let writeError = health.writeError {
            return "Audio is not being saved: \(writeError). Stop and check free disk space."
        }
        if health.lowDisk {
            return "Disk space is under 1 GB. Stop soon so the recording is not cut off."
        }
        if health.systemStalled && health.microphoneStopped {
            return "System audio and microphone both stopped arriving. Stop and record again."
        }
        if health.systemStalled {
            // Reassure about the microphone only when it is actually healthy.
            let microphone = health.microphoneSilent
                ? " The microphone hears nothing either — check System Settings ▸ Sound."
                : " Your microphone is still being recorded."
            return "System audio stopped arriving — the output device may have been disconnected." + microphone
        }
        if health.microphoneStopped {
            return "Microphone recording stopped unexpectedly. Stop and record again."
        }
        if health.microphoneSilent {
            return "Microphone hears nothing — check the input device in System Settings ▸ Sound."
        }
        // Reached only when the microphone is neither stopped nor silent, so the
        // reassurance below is true.
        if health.systemSilent {
            return "No system audio yet — your microphone is still being recorded. Check output routing in System Settings ▸ Sound."
        }
        if health.outputChanged {
            return "Audio output changed mid-recording; system audio may be incomplete."
        }
        return nil
    }

    nonisolated static func retentionStatusMessage(
        didWriteTranscript: Bool,
        retainedAudioURLs: [URL]
    ) -> String? {
        guard !retainedAudioURLs.isEmpty else {
            return didWriteTranscript
                ? "Empty transcript; failed to keep the audio file."
                : "No transcript saved and failed to keep the audio file."
        }
        let names = retainedAudioURLs.map(\.lastPathComponent).joined(separator: " and ")
        return didWriteTranscript
            ? "Empty transcript — kept audio as \(names) to re-transcribe or listen back."
            : "No transcript saved — kept audio as \(names)."
    }

    nonisolated static func retainedAudioSuffix(_ outcome: RetentionOutcome) -> String {
        var suffix = outcome.kept.isEmpty ? "" : " Kept the audio in the save folder."
        if !outcome.isComplete {
            suffix += " Some audio could not be moved and stayed in TokDown's session storage; TokDown will try again next launch."
        }
        return suffix
    }

    /// Status after a usable transcript: capture warnings, what audio was kept, and any
    /// failure to clean up. Nil when everything went to plan.
    nonisolated static func finishedStatusMessage(warning: String, outcome: RetentionOutcome) -> String? {
        let message = warning.isEmpty && outcome.isComplete
            ? nil
            : (warning + retainedAudioSuffix(outcome)).trimmingCharacters(in: .whitespaces)
        guard let cleanup = outcome.cleanup else { return message }
        return cleanupStatusMessage(currentStatusMessage: message, cleanupResult: cleanup)
    }

    /// Status when no usable transcript was saved and the audio went to the save folder.
    nonisolated static func noTranscriptStatusMessage(didWriteTranscript: Bool, outcome: RetentionOutcome) -> String? {
        if outcome.kept.isEmpty && outcome.isComplete { return "No audio was captured." }
        let base = retentionStatusMessage(didWriteTranscript: didWriteTranscript, retainedAudioURLs: outcome.kept) ?? ""
        return outcome.isComplete
            ? base
            : base + " The audio stayed in TokDown's session storage; TokDown will try again next launch."
    }

    /// Warning for a microphone track that did not run to the end, or nil when it did.
    nonisolated static func microphoneIncompleteWarning(_ microphone: MicrophoneCaptureSnapshot?) -> String? {
        guard let microphone else { return nil }
        if let writeError = microphone.writeError {
            return "Microphone audio stopped saving (\(writeError)); the microphone track is incomplete."
        }
        if !microphone.isRunning {
            return "The microphone stopped before the recording ended; the microphone track is incomplete."
        }
        return nil
    }

    nonisolated static func microphoneSwitchedMessage(deviceName: String) -> String {
        "Microphone switched to \(deviceName)."
    }
}
