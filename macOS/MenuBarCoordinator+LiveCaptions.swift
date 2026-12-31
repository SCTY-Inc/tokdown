import Foundation

// Live-caption wiring, kept apart from the coordinator's state machine. Only a recording the
// user starts gets captions; `recoverInterruptedSessions` never calls into this.
extension MenuBarCoordinator {
    var liveCaptionsVisible: Bool { settingsStore.settings.showLiveCaptions }

    /// Toggles captions for the current recording and remembers the choice.
    func toggleLiveCaptions() {
        setLiveCaptionsVisible(!settingsStore.settings.showLiveCaptions)
    }

    /// The menu toggle and Settings both land here, so an active recording starts or
    /// stops its captions at once. No effect on capture when idle beyond saving.
    func setLiveCaptionsVisible(_ visible: Bool) {
        settingsStore.settings.showLiveCaptions = visible
        settingsStore.save()
        liveCaptions.setVisible(visible)
    }

    /// Saves the choice and applies it to the caption panel of an active recording.
    func setCaptionsHiddenFromScreenShare(_ hidden: Bool) {
        settingsStore.settings.hideCaptionsFromScreenShare = hidden
        settingsStore.save()
        liveCaptions.setHiddenFromScreenShare(hidden)
    }

    func startLiveCaptions(for session: RecordingSession, locale: Locale) {
        let sources: [LiveCaptionSource]
        if session.audioSource == .systemAudio {
            let system = systemAudioService
            let microphone = meetingMicrophoneRecorder
            sources = [
                LiveCaptionSource(speaker: TranscriptLine.them, naturalFormat: system.captureFormat) { system.setLiveSink($0) },
                LiveCaptionSource(speaker: TranscriptLine.me, naturalFormat: microphone.captureFormat) { microphone.setLiveSink($0) }
            ]
        } else {
            let microphone = recordingService
            sources = [LiveCaptionSource(speaker: TranscriptLine.me, naturalFormat: microphone.captureFormat) { microphone.setLiveSink($0) }]
        }
        let settings = settingsStore.settings
        liveCaptions.begin(
            sources: sources,
            locale: locale,
            contextualStrings: TranscriptionService.contextualStrings(
                meeting: session.meeting,
                vocabulary: settings.vocabulary
            ),
            visible: settings.showLiveCaptions,
            hideFromScreenShare: settings.hideCaptionsFromScreenShare
        )
    }
}
