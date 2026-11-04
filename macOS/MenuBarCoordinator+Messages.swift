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

    /// Grace period before warning that a system-audio capture looks silent. Long enough
    /// to ignore the first second of model warm-up / leading silence, short enough to let
    /// the user fix the output route (or stop) before losing the whole recording.
    nonisolated static let silenceGraceSeconds = 8

    nonisolated static func silenceWarningMessage(
        elapsedSeconds: Int,
        hasAudibleSignal: Bool
    ) -> String? {
        guard elapsedSeconds >= silenceGraceSeconds, !hasAudibleSignal else { return nil }
        return "No system audio yet — your microphone is still being recorded. Check output routing in System Settings ▸ Sound."
    }

    nonisolated static func retentionStatusMessage(
        didWriteTranscript: Bool,
        retainedAudioURL: URL?
    ) -> String? {
        guard let retainedAudioURL else {
            return didWriteTranscript
                ? "Empty transcript; failed to keep the audio file."
                : "No transcript saved and failed to keep the audio file."
        }
        let name = retainedAudioURL.lastPathComponent
        return didWriteTranscript
            ? "Empty transcript — kept audio as \(name) to re-transcribe or listen back."
            : "No transcript saved — kept audio as \(name)."
    }

    nonisolated static func retainedAudioSuffix(_ kept: [URL]) -> String {
        kept.isEmpty ? "" : " Kept the audio in the save folder."
    }
}
