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
    /// Live warning shown during recording when a system-audio capture appears silent.
    private(set) var captureWarning: String?

    let settingsStore: SettingsStore

    private let calendarService = CalendarService()
    private let recordingService = RecordingService()
    private let meetingMicrophoneRecorder = RecordingService()
    private let systemAudioService = SystemAudioService()
    private let audioMixingService = AudioMixingService()
    private let transcriptionService = TranscriptionService()
    private let storageService = StorageService()
    private let transcriptFormatter = TranscriptFormatter()

    private var activeSession: RecordingSession?
    private var activeFiles: SessionFiles?
    private var timerTask: Task<Void, Never>?
    private var isHandlingRecordingAction = false
    @ObservationIgnored private var calendarChangeObserver: NSObjectProtocol?

    private static let log = Logger(subsystem: "com.scty.tokdown", category: "Recording")
    /// One failed attempt can be a fluke. A second means the session may be what is killing
    /// the app, so its audio goes to the save folder rather than crash-looping every launch.
    private static let maxRecoveryAttempts = 2

    var activeTitle: String? { activeSession?.title }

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

        if await transcriptionService.modelNeedsDownload() {
            setStatusMessage("Preparing local speech model...", isError: false)
        }

        do {
            try await transcriptionService.ensureModelAvailable()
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
            state = .recording
            elapsedSeconds = 0
            startElapsedTimer()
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
        stopElapsedTimer()
        captureWarning = nil

        var systemCaptureError: Error?
        if session.audioSource == .systemAudio {
            meetingMicrophoneRecorder.stopRecording()
            do {
                try await systemAudioService.stopCapture()
            } catch {
                systemCaptureError = error
            }
        } else {
            recordingService.stopRecording()
        }

        await finish(session, files: files, endTime: Date(), systemCaptureError: systemCaptureError)
        await loadMeetings()
    }

    /// Finishes sessions an earlier run left behind. The capture format stays readable after
    /// any kind of process death, so restart, crash, and power loss all recover the same way.
    func recoverInterruptedSessions() async {
        guard state == .idle, !isHandlingRecordingAction else { return }
        isHandlingRecordingAction = true
        defer { isHandlingRecordingAction = false }

        for (interrupted, files) in storageService.interruptedSessions() {
            var session = interrupted
            Self.log.notice("Recovering interrupted session, attempt \(session.recoveryAttempts + 1)")

            guard session.recoveryAttempts < Self.maxRecoveryAttempts else {
                let kept = retainSourceAudio(of: session, files: files)
                setStatusMessage("Could not recover \(session.title).\(Self.retainedAudioSuffix(kept))")
                continue
            }

            session.recoveryAttempts += 1
            try? storageService.saveSession(session, in: files)
            setStatusMessage("Recovering interrupted recording: \(session.title)", isError: false)
            await finish(
                session,
                files: files,
                endTime: storageService.lastAudioWrite(in: files) ?? session.startTime
            )
            if statusMessage == nil {
                setStatusMessage("Recovered interrupted recording: \(session.title)", isError: false)
            }
        }

        await loadMeetings()
    }

    // MARK: - Finishing a session

    private struct TranscriptionInput {
        let audioURL: URL
        let audioSource: AudioSource
        let warning: String?
    }

    /// Takes a stopped session from raw tracks to a saved transcript. Every track stays on
    /// disk until the transcript exists, so dying at any point here is recoverable.
    private func finish(
        _ session: RecordingSession,
        files: SessionFiles,
        endTime: Date,
        systemCaptureError: Error? = nil
    ) async {
        state = .transcribing
        defer { resetSessionState() }

        guard let input = await prepareTranscriptionInput(
            session,
            files: files,
            systemCaptureError: systemCaptureError
        ) else { return }

        var lines: [TranscriptLine] = []
        var fullText = ""
        var transcriptionSucceeded = false

        do {
            let result = try await transcriptionService.transcribe(audioURL: input.audioURL)
            fullText = result.fullText
            lines = result.lines
            transcriptionSucceeded = true
            setStatusMessage(input.warning)
        } catch {
            setStatusMessage("Transcription: \(error.localizedDescription)")
            fullText = TranscriptFormatter.failedPlaceholder
        }

        var didWriteTranscript = false
        var transcriptURL: URL?
        let document = transcriptFormatter.makeDocument(
            fallbackTitle: session.title,
            startTime: session.startTime,
            endTime: endTime,
            audioSource: input.audioSource,
            meeting: session.meeting,
            fullText: fullText,
            lines: lines
        )
        do {
            let url = try storageService.transcriptURL(
                folderBase: settingsStore.saveFolderURL,
                title: document.title,
                startTime: session.startTime
            )
            try storageService.writeTranscript(document.markdown, to: url)
            didWriteTranscript = true
            transcriptURL = url
            latestTranscriptURL = url
        } catch {
            setStatusMessage("Save failed: \(error.localizedDescription)")
        }

        // Keep the audio when there is no usable transcript; otherwise delete it.
        if didWriteTranscript && transcriptionSucceeded && !TranscriptFormatter.isPlaceholder(fullText) {
            let cleanupResult = storageService.deleteSession(files)
            let message = Self.cleanupStatusMessage(
                currentStatusMessage: statusMessage,
                cleanupResult: cleanupResult
            )
            if message != statusMessage { setStatusMessage(message) }
        } else {
            let baseName = transcriptURL?.deletingPathExtension().lastPathComponent
                ?? StorageService.baseName(title: session.title, startTime: session.startTime)
            let retained = storageService.retainAudio(
                input.audioURL,
                baseName: baseName,
                in: settingsStore.saveFolderURL
            )
            setStatusMessage(
                Self.retentionStatusMessage(didWriteTranscript: didWriteTranscript, retainedAudioURL: retained),
                isError: retained == nil
            )
            if retained != nil { storageService.deleteSession(files) }
        }

        Self.log.notice("Session finished: transcript=\(didWriteTranscript), usable=\(transcriptionSucceeded)")
    }

    /// Picks the audio to transcribe from whichever tracks are usable. Returns nil when the
    /// session cannot produce a transcript, after reporting why and keeping what exists.
    private func prepareTranscriptionInput(
        _ session: RecordingSession,
        files: SessionFiles,
        systemCaptureError: Error?
    ) async -> TranscriptionInput? {
        guard session.audioSource == .systemAudio else {
            guard files.hasAudio(at: files.primaryAudio) else {
                setStatusMessage("No audio was captured.")
                storageService.deleteSession(files)
                return nil
            }
            return TranscriptionInput(audioURL: files.primaryAudio, audioSource: .microphone, warning: nil)
        }

        let systemUsable = systemCaptureError == nil && files.hasAudio(at: files.primaryAudio)
        let microphoneUsable = files.hasAudio(at: files.microphoneAudio)
        let systemFailure = (systemCaptureError ?? SystemAudioError.noAudioCaptured).localizedDescription

        switch (systemUsable, microphoneUsable) {
        case (true, true):
            do {
                setStatusMessage("Combining meeting audio...", isError: false)
                // A run that died mid-export leaves a partial file the exporter refuses to replace.
                storageService.deleteFile(files.mixedAudio)
                let mixed = try await audioMixingService.mix(
                    systemAudioURL: files.primaryAudio,
                    microphoneURL: files.microphoneAudio,
                    outputURL: files.mixedAudio
                )
                return TranscriptionInput(audioURL: mixed, audioSource: .systemAudio, warning: nil)
            } catch {
                let kept = retainSourceAudio(of: session, files: files)
                setStatusMessage("Could not combine meeting audio: \(error.localizedDescription)\(Self.retainedAudioSuffix(kept))")
                return nil
            }

        case (false, true):
            let baseName = StorageService.baseName(title: session.title, startTime: session.startTime)
            let kept = files.hasAudio(at: files.primaryAudio)
                ? storageService.retainAudio(files.primaryAudio, baseName: "\(baseName)-system", in: settingsStore.saveFolderURL)
                : nil
            return TranscriptionInput(
                audioURL: files.microphoneAudio,
                audioSource: .microphone,
                warning: "System audio failed; transcript contains microphone audio only: \(systemFailure)\(Self.retainedAudioSuffix(kept.map { [$0] } ?? []))"
            )

        case (true, false):
            let kept = retainSourceAudio(of: session, files: files)
            setStatusMessage("Meeting recording incomplete: no microphone audio was captured.\(Self.retainedAudioSuffix(kept))")
            return nil

        case (false, false):
            let kept = retainSourceAudio(of: session, files: files)
            setStatusMessage("Meeting recording failed: \(systemFailure)\(Self.retainedAudioSuffix(kept))")
            return nil
        }
    }

    /// Moves a session's raw tracks to the save folder, then removes the session unless a
    /// track failed to move: that audio stays put for the next launch.
    private func retainSourceAudio(of session: RecordingSession, files: SessionFiles) -> [URL] {
        let baseName = StorageService.baseName(title: session.title, startTime: session.startTime)
        let tracks = session.audioSource == .systemAudio
            ? [(files.primaryAudio, "\(baseName)-system"), (files.microphoneAudio, "\(baseName)-microphone")]
            : [(files.primaryAudio, "\(baseName)-microphone")]
        let audible = tracks.filter { files.hasAudio(at: $0.0) }
        let kept = audible.compactMap { url, name in
            storageService.retainAudio(url, baseName: name, in: settingsStore.saveFolderURL)
        }
        if kept.count == audible.count { storageService.deleteSession(files) }
        return kept
    }

    private func resetSessionState() {
        activeSession = nil
        activeFiles = nil
        state = .idle
    }

    func openRecordingsFolder() {
        storageService.openFolder(settingsStore.saveFolderURL)
    }

    func openLatestTranscript() {
        guard let latestTranscriptURL else { return }
        storageService.openFile(latestTranscriptURL)
    }

    private func setStatusMessage(_ message: String?, isError: Bool = true) {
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
                elapsedSeconds = Int(Date().timeIntervalSince(session.startTime))

                if session.audioSource == .systemAudio {
                    captureWarning = Self.silenceWarningMessage(
                        elapsedSeconds: elapsedSeconds,
                        hasAudibleSignal: systemAudioService.hasCapturedAudibleSignal()
                    )
                }
            }
        }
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
