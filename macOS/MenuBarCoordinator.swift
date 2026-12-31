import Foundation
import AppKit
import EventKit
import OSLog

@MainActor
@Observable
final class MenuBarCoordinator {
    private(set) var state: RecordingState = .idle
    private(set) var elapsedSeconds: Int = 0
    private(set) var upcomingMeetings: [UpcomingMeeting] = []
    private(set) var latestTranscriptURL: URL?
    var statusMessage: String?
    private(set) var statusMessageIsError = true
    /// Live warning shown during recording when a track looks silent, stalled, or at risk.
    private(set) var captureWarning: String?

    let settingsStore: SettingsStore

    private let calendarService = CalendarService()
    let recordingService = RecordingService()
    let meetingMicrophoneRecorder = RecordingService()
    let systemAudioService = SystemAudioService()
    private let transcriptionService = TranscriptionService()
    let storageService = StorageService()
    private let transcriptFormatter = TranscriptFormatter()
    /// Preview only: never affects capture, recovery, or the saved transcript.
    let liveCaptions = LiveCaptionController()

    private var activeSession: RecordingSession?
    private var activeFiles: SessionFiles?
    private var timerTask: Task<Void, Never>?
    @ObservationIgnored private var healthTracker: CaptureHealthTracker?
    private var isHandlingRecordingAction = false
    @ObservationIgnored private var calendarChangeObserver: NSObjectProtocol?

    private static let log = Logger(subsystem: "com.scty.tokdown", category: "Recording")
    /// One failed attempt can be a fluke. A second means the session may be what is killing
    /// the app, so its audio goes to the save folder rather than crash-looping every launch.
    private static let maxRecoveryAttempts = 2

    var activeTitle: String? { activeSession?.title }

    var isStarting: Bool { state == .idle && isHandlingRecordingAction }

    var menuTitle: String {
        state == .recording ? formattedElapsed : ""
    }

    init(settingsStore: SettingsStore) {
        self.settingsStore = settingsStore
        calendarChangeObserver = NotificationCenter.default.addObserver(
            forName: .EKEventStoreChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.state == .idle else { return }
                await self.loadMeetings()
            }
        }
    }

    isolated deinit {
        if let observer = calendarChangeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - Meetings

    func loadMeetings() async {
        let result = await calendarService.upcomingMeetings(limit: 3)
        upcomingMeetings = result.meetings
        let updatedStatusMessage = Self.meetingsStatusMessage(
            for: result.accessState,
            currentStatusMessage: statusMessage
        )
        if updatedStatusMessage != statusMessage {
            setStatusMessage(updatedStatusMessage)
        }
    }

    // MARK: - Recording

    func startRecording(meeting: UpcomingMeeting? = nil) async {
        guard state == .idle, !isHandlingRecordingAction else { return }
        isHandlingRecordingAction = true
        defer { isHandlingRecordingAction = false }
        setStatusMessage(nil)

        let sessionAudioSource = settingsStore.settings.audioSource
        let label = meeting?.title ?? sessionAudioSource.title
        let useSystemAudio = sessionAudioSource == .systemAudio

        if let refusal = DiskSpace.startRefusal(availableBytes: storageService.availableCapacity()) {
            setStatusMessage(refusal)
            return
        }

        let locale: Locale
        do {
            locale = try await transcriptionService.prepareModel {
                setStatusMessage("Preparing local speech model...", isError: false)
            }
        } catch {
            setStatusMessage("Speech model unavailable: \(error.localizedDescription)")
            return
        }

        setStatusMessage(nil)

        let microphoneRecorder = useSystemAudio ? meetingMicrophoneRecorder : recordingService
        guard await microphoneRecorder.requestMicrophonePermission() else {
            let message = useSystemAudio
                ? "Microphone permission denied. Meeting Audio needs it to record you."
                : "Microphone permission denied."
            setStatusMessage(message)
            return
        }

        let session = RecordingSession(
            startTime: Date(),
            title: label,
            audioSource: sessionAudioSource,
            meeting: meeting
        )
        var createdFiles: SessionFiles?
        do {
            let files = try storageService.createSession(session)
            createdFiles = files

            if useSystemAudio {
                try await systemAudioService.startCapture(to: files.primaryAudio)
                do {
                    try meetingMicrophoneRecorder.startRecording(to: files.microphoneAudio)
                } catch {
                    try? await systemAudioService.stopCapture()
                    throw error
                }
            } else {
                try recordingService.startRecording(to: files.primaryAudio)
            }

            activeSession = session
            activeFiles = files
            captureWarning = nil
            healthTracker = CaptureHealthTracker(startedAt: Date())
            state = .recording
            elapsedSeconds = 0
            startElapsedTimer()
            startLiveCaptions(for: session, locale: locale)
            Self.log.notice("Recording started: \(sessionAudioSource.rawValue, privacy: .public)")
        } catch {
            if let createdFiles { storageService.deleteSession(createdFiles) }
            setStatusMessage("Failed: \(error.localizedDescription)")
        }
    }

    func stopRecording() async {
        guard state == .recording, !isHandlingRecordingAction,
              let session = activeSession, let files = activeFiles else { return }
        isHandlingRecordingAction = true
        defer { isHandlingRecordingAction = false }
        liveCaptions.end()
        stopElapsedTimer()
        captureWarning = nil

        var systemCaptureError: Error?
        let microphone: MicrophoneCaptureSnapshot?
        if session.audioSource == .systemAudio {
            microphone = meetingMicrophoneRecorder.stopRecording()
            do {
                try await systemAudioService.stopCapture()
            } catch {
                systemCaptureError = error
            }
        } else {
            microphone = recordingService.stopRecording()
        }

        await finish(
            session,
            files: files,
            endTime: Date(),
            systemCaptureError: systemCaptureError,
            microphoneWarning: Self.microphoneIncompleteWarning(microphone)
        )
        await loadMeetings()
    }

    /// Finishes sessions an earlier run left behind. The capture format stays readable after
    /// any kind of process death, so restart, crash, and power loss all recover the same way.
    func recoverInterruptedSessions() async {
        guard state == .idle, !isHandlingRecordingAction else { return }
        isHandlingRecordingAction = true
        defer { isHandlingRecordingAction = false }

        let interrupted = storageService.interruptedSessions()
        if !interrupted.isEmpty {
            state = .transcribing
        }
        defer { state = .idle }

        var firstError: String?
        for (item, files) in interrupted {
            var session = item
            Self.log.notice("Recovering interrupted session, attempt \(session.recoveryAttempts + 1)")

            if let transcriptName = session.savedTranscript {
                retainLeftoverAudio(of: session, files: files, transcriptName: transcriptName)
                if statusMessageIsError, let msg = statusMessage, firstError == nil { firstError = msg }
                continue
            }
            guard session.recoveryAttempts < Self.maxRecoveryAttempts else {
                let outcome = retainAllAudio(of: session, files: files)
                let msg = "Could not recover \(session.title).\(Self.retainedAudioSuffix(outcome))"
                setStatusMessage(msg)
                if firstError == nil { firstError = msg }
                continue
            }

            session.recoveryAttempts += 1
            try? storageService.saveSession(session, in: files)
            setStatusMessage("Recovering interrupted recording: \(session.title)", isError: false)
            await finish(
                session,
                files: files,
                endTime: storageService.lastAudioWrite(in: files) ?? session.startTime,
                resetStateToIdle: false
            )
            if statusMessageIsError, let msg = statusMessage, firstError == nil {
                firstError = msg
            } else if statusMessage == nil {
                setStatusMessage("Recovered interrupted recording: \(session.title)", isError: false)
            }
        }
        if let firstError {
            setStatusMessage(firstError)
        }

        await loadMeetings()
    }

    // MARK: - Finishing a session

    private struct TrackInput {
        let url: URL
        let speaker: String?
    }

    private struct TranscriptionInput {
        let tracks: [TrackInput]
        let audioSource: AudioSource
        let warning: String?
    }

    /// Takes a stopped session from raw tracks to a saved transcript. Every track stays on
    /// disk until the transcript exists, so dying at any point here is recoverable.
    private func finish(
        _ session: RecordingSession,
        files: SessionFiles,
        endTime: Date,
        systemCaptureError: Error? = nil,
        microphoneWarning: String? = nil,
        resetStateToIdle: Bool = true
    ) async {
        state = .transcribing
        defer { resetSessionState(setIdle: resetStateToIdle) }

        guard let input = prepareTranscriptionInput(
            session,
            files: files,
            systemCaptureError: systemCaptureError,
            microphoneWarning: microphoneWarning
        ) else { return }

        // Tracks run one after another: the analyzer is the bottleneck, and two at once
        // would double peak memory for no wall-clock gain on long meetings.
        let hints = TranscriptionService.contextualStrings(
            meeting: session.meeting,
            vocabulary: settingsStore.settings.vocabulary
        )
        var results: [TrackTranscription] = []
        for track in input.tracks {
            let result: Result<[TranscriptLine], Error>
            do {
                result = .success(try await transcriptionService.transcribe(audioURL: track.url, contextualStrings: hints))
            } catch {
                Self.log.error("Transcription failed for \(track.url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
                result = .failure(error)
            }
            results.append(TrackTranscription(speaker: track.speaker, audioURL: track.url, result: result))
        }
        await transcriptionService.releaseRetainedModels()

        let combined = SpeakerMerge.combine(results)
        let usable = !combined.lines.isEmpty
        let fullText = usable
            ? combined.lines.map(\.text).joined(separator: " ")
            : (combined.firstError == nil ? "" : TranscriptFormatter.failedPlaceholder)

        var transcriptURL: URL?
        let document = transcriptFormatter.makeDocument(
            fallbackTitle: session.title,
            startTime: session.startTime,
            endTime: endTime,
            audioSource: input.audioSource,
            meeting: session.meeting,
            fullText: fullText,
            lines: combined.lines
        )
        do {
            let url = try storageService.transcriptURL(
                folderBase: settingsStore.saveFolderURL,
                title: document.title,
                startTime: session.startTime
            )
            try storageService.writeTranscript(document.markdown, to: url)
            transcriptURL = url
            if usable { latestTranscriptURL = url }
        } catch {
            setStatusMessage("Save failed: \(error.localizedDescription)")
        }

        let warning = [input.warning, combined.warning].compactMap { $0 }.joined(separator: " ")
        closeSession(
            session,
            files: files,
            transcriptURL: transcriptURL,
            usableTranscribedTracks: usable
                ? Set(input.tracks.map(\.url)).subtracting(combined.failedAudioURLs)
                : nil,
            warning: warning
        )
        Self.log.notice("Session finished: transcript=\(transcriptURL != nil), usable=\(usable)")
    }

    /// Picks the tracks to transcribe from whichever are readable. Returns nil when the
    /// session cannot produce a transcript, after reporting why and keeping what exists.
    /// Tracks left out here are kept by `finish` once the transcript is saved.
    private func prepareTranscriptionInput(
        _ session: RecordingSession,
        files: SessionFiles,
        systemCaptureError: Error?,
        microphoneWarning: String?
    ) -> TranscriptionInput? {
        guard session.audioSource == .systemAudio else {
            guard files.hasAudio(at: files.primaryAudio) else {
                let outcome = retainAllAudio(of: session, files: files)
                setStatusMessage(Self.noTranscriptStatusMessage(didWriteTranscript: false, outcome: outcome))
                return nil
            }
            return TranscriptionInput(
                tracks: [TrackInput(url: files.primaryAudio, speaker: nil)],
                audioSource: .microphone,
                warning: microphoneWarning
            )
        }

        let systemUsable = systemCaptureError == nil && files.hasAudio(at: files.primaryAudio)
        let microphoneUsable = files.hasAudio(at: files.microphoneAudio)
        let systemFailure = (systemCaptureError ?? SystemAudioError.noAudioCaptured).localizedDescription

        switch (systemUsable, microphoneUsable) {
        case (true, true):
            return TranscriptionInput(
                tracks: [
                    TrackInput(url: files.primaryAudio, speaker: TranscriptLine.them),
                    TrackInput(url: files.microphoneAudio, speaker: TranscriptLine.me)
                ],
                audioSource: .systemAudio,
                warning: microphoneWarning
            )

        case (false, true):
            let systemWarning = "System audio failed; transcript contains microphone audio only: \(systemFailure)"
            return TranscriptionInput(
                tracks: [TrackInput(url: files.microphoneAudio, speaker: nil)],
                audioSource: .microphone,
                warning: [systemWarning, microphoneWarning].compactMap { $0 }.joined(separator: " ")
            )

        case (true, false):
            let micMissing = "Microphone audio was not captured; transcript contains system audio only."
            return TranscriptionInput(
                tracks: [TrackInput(url: files.primaryAudio, speaker: TranscriptLine.them)],
                audioSource: .systemAudio,
                warning: [micMissing, microphoneWarning].compactMap { $0 }.joined(separator: " ")
            )

        case (false, false):
            let outcome = retainAllAudio(of: session, files: files)
            setStatusMessage("Meeting recording failed: \(systemFailure)\(Self.retainedAudioSuffix(outcome))")
            return nil
        }
    }

    private func resetSessionState(setIdle: Bool = true) {
        activeSession = nil
        activeFiles = nil
        healthTracker = nil
        if setIdle { state = .idle }
    }

    func openRecordingsFolder() {
        storageService.open(settingsStore.saveFolderURL)
    }

    func openLatestTranscript() {
        guard let latestTranscriptURL else { return }
        storageService.open(latestTranscriptURL)
    }

    func setStatusMessage(_ message: String?, isError: Bool = true) {
        statusMessage = message
        statusMessageIsError = message == nil ? true : isError
    }

    // MARK: - Timer

    private func startElapsedTimer() {
        timerTask?.cancel()
        timerTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let session = activeSession, state == .recording else { break }
                let now = Date()
                elapsedSeconds = Int(now.timeIntervalSince(session.startTime))
                updateCaptureHealth(for: session, now: now)
            }
        }
    }

    private func updateCaptureHealth(for session: RecordingSession, now: Date) {
        guard var tracker = healthTracker else { return }
        if tracker.shouldCheckDisk(now: now) {
            tracker.recordDiskSpace(availableBytes: storageService.availableCapacity())
        }
        let isMeeting = session.audioSource == .systemAudio
        let microphone = isMeeting ? meetingMicrophoneRecorder : recordingService
        // Before the snapshot, so a successful restart never shows as a stopped microphone.
        if let device = microphone.restartIfInterrupted() {
            setStatusMessage(Self.microphoneSwitchedMessage(deviceName: device), isError: false)
        }
        let health = tracker.update(
            now: now,
            system: isMeeting ? systemAudioService.captureSnapshot() : nil,
            microphone: microphone.captureSnapshot()
        )
        healthTracker = tracker
        let warning = Self.captureWarningMessage(for: health)
        if warning != captureWarning { captureWarning = warning }
    }

    private func stopElapsedTimer() {
        timerTask?.cancel()
        timerTask = nil
        elapsedSeconds = 0
    }

    private var formattedElapsed: String {
        let m = (elapsedSeconds % 3600) / 60
        let s = elapsedSeconds % 60
        return elapsedSeconds >= 3600
            ? String(format: "%d:%02d:%02d", elapsedSeconds / 3600, m, s)
            : String(format: "%02d:%02d", m, s)
    }
}
