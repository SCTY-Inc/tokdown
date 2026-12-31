import XCTest
@testable import TokDown

final class MenuBarCoordinatorTests: XCTestCase {
    func testMeetingsStatusMessageClearsCalendarWarningsAfterAccessAllowed() {
        XCTAssertNil(
            MenuBarCoordinator.meetingsStatusMessage(
                for: .allowed,
                currentStatusMessage: "Calendar access upgrade required to read upcoming meetings."
            )
        )

        XCTAssertNil(
            MenuBarCoordinator.meetingsStatusMessage(
                for: .allowed,
                currentStatusMessage: "Calendar access denied. Enable Calendar access in System Settings to load upcoming meetings."
            )
        )
    }

    func testMeetingsStatusMessagePreservesNonCalendarMessageWhenAccessAllowed() {
        XCTAssertEqual(
            MenuBarCoordinator.meetingsStatusMessage(
                for: .allowed,
                currentStatusMessage: "Saved transcript, but failed to delete temporary audio: permissions"
            ),
            "Saved transcript, but failed to delete temporary audio: permissions"
        )
    }

    func testMeetingsStatusMessagePreservesNonCalendarMessageWhenAccessDenied() {
        XCTAssertEqual(
            MenuBarCoordinator.meetingsStatusMessage(
                for: .denied,
                currentStatusMessage: "Transcription failed. Temporary audio was deleted."
            ),
            "Transcription failed. Temporary audio was deleted."
        )
    }

    func testMeetingsStatusMessageReturnsClearUpgradeAndDeniedMessages() {
        XCTAssertEqual(
            MenuBarCoordinator.meetingsStatusMessage(
                for: .upgradeRequired,
                currentStatusMessage: nil
            ),
            "Calendar access upgrade required to read upcoming meetings."
        )

        XCTAssertEqual(
            MenuBarCoordinator.meetingsStatusMessage(
                for: .denied,
                currentStatusMessage: nil
            ),
            "Calendar access denied. Enable Calendar access in System Settings to load upcoming meetings."
        )
    }

    func testCleanupStatusMessageReportsFailureAfterSavedTranscript() {
        XCTAssertEqual(
            MenuBarCoordinator.cleanupStatusMessage(currentStatusMessage: nil, cleanupResult: .failed("busy")),
            "Saved transcript, but failed to delete session audio: busy"
        )
    }

    func testCleanupStatusMessagePreservesExistingStatusWhenCleanupSucceeds() {
        XCTAssertEqual(
            MenuBarCoordinator.cleanupStatusMessage(currentStatusMessage: "System audio failed", cleanupResult: .deleted),
            "System audio failed"
        )
    }

    // MARK: - Capture warnings

    func testHealthyCaptureHasNoWarning() {
        XCTAssertNil(MenuBarCoordinator.captureWarningMessage(for: CaptureHealth()))
    }

    func testSystemSilenceWarningConfirmsMicrophoneIsStillRecording() {
        XCTAssertEqual(
            MenuBarCoordinator.captureWarningMessage(for: CaptureHealth(systemSilent: true)),
            "No system audio yet — your microphone is still being recorded. Check output routing in System Settings ▸ Sound."
        )
    }

    /// Regression: both tracks stopped, yet the warning said the microphone was recording.
    func testSystemAndMicrophoneStoppedTogetherIsOneCombinedWarning() {
        let message = MenuBarCoordinator.captureWarningMessage(for: CaptureHealth(systemStalled: true, microphoneStopped: true))
        XCTAssertEqual(message, "System audio and microphone both stopped arriving. Stop and record again.")
    }

    func testStalledSystemReassuresOnlyAboutAHealthyMicrophone() {
        let healthyMic = MenuBarCoordinator.captureWarningMessage(for: CaptureHealth(systemStalled: true))
        XCTAssertTrue(healthyMic?.contains("still being recorded") == true)

        let silentMic = MenuBarCoordinator.captureWarningMessage(for: CaptureHealth(systemStalled: true, microphoneSilent: true))
        XCTAssertFalse(silentMic?.contains("still being recorded") ?? true)
        XCTAssertTrue(silentMic?.contains("hears nothing") == true)
    }

    func testMicrophoneSilenceWarningNamesInputDevice() {
        XCTAssertEqual(
            MenuBarCoordinator.captureWarningMessage(for: CaptureHealth(microphoneSilent: true)),
            "Microphone hears nothing — check the input device in System Settings ▸ Sound."
        )
    }

    func testOutputChangeWarning() {
        XCTAssertEqual(
            MenuBarCoordinator.captureWarningMessage(for: CaptureHealth(outputChanged: true)),
            "Audio output changed mid-recording; system audio may be incomplete."
        )
    }

    func testCaptureWarningsFollowPriorityOrder() {
        var health = CaptureHealth(
            writeError: "disk full",
            lowDisk: true,
            systemStalled: true,
            microphoneStopped: true,
            microphoneSilent: true,
            systemSilent: true,
            outputChanged: true
        )
        var seen: [String] = []
        let steps: [(inout CaptureHealth) -> Void] = [
            { $0.writeError = nil }, { $0.lowDisk = false }, { $0.systemStalled = false },
            { $0.microphoneStopped = false }, { $0.microphoneSilent = false },
            { $0.systemSilent = false }, { $0.outputChanged = false }
        ]
        for clear in steps {
            seen.append(MenuBarCoordinator.captureWarningMessage(for: health) ?? "")
            clear(&health)
        }
        XCTAssertNil(MenuBarCoordinator.captureWarningMessage(for: health))
        XCTAssertTrue(seen[0].contains("disk full"))
        XCTAssertTrue(seen[1].contains("under 1 GB"))
        XCTAssertTrue(seen[2].contains("stopped arriving"))
        XCTAssertTrue(seen[3].contains("Microphone recording stopped"))
        XCTAssertTrue(seen[4].contains("Microphone hears nothing"))
        XCTAssertTrue(seen[5].contains("No system audio yet"))
        XCTAssertTrue(seen[6].contains("Audio output changed"))
    }

    // MARK: - Audio retention

    func testRetentionMessageReportsKeptAudioWithTranscript() {
        let url = URL(fileURLWithPath: "/tmp/Transcripts/2026-05-30_14-50_Syra.m4a")
        XCTAssertEqual(
            MenuBarCoordinator.retentionStatusMessage(didWriteTranscript: true, retainedAudioURLs: [url]),
            "Empty transcript — kept audio as 2026-05-30_14-50_Syra.m4a to re-transcribe or listen back."
        )
    }

    func testRetentionMessageReportsKeptAudioWithoutTranscript() {
        let url = URL(fileURLWithPath: "/tmp/Transcripts/clip.m4a")
        XCTAssertEqual(
            MenuBarCoordinator.retentionStatusMessage(didWriteTranscript: false, retainedAudioURLs: [url]),
            "No transcript saved — kept audio as clip.m4a."
        )
    }

    func testRetentionMessageNamesEveryKeptTrack() {
        let urls = [
            URL(fileURLWithPath: "/tmp/Transcripts/a-system.caf"),
            URL(fileURLWithPath: "/tmp/Transcripts/a-microphone.caf")
        ]
        XCTAssertEqual(
            MenuBarCoordinator.retentionStatusMessage(didWriteTranscript: false, retainedAudioURLs: urls),
            "No transcript saved — kept audio as a-system.caf and a-microphone.caf."
        )
    }

    func testRetentionMessageReportsFailureToKeepAudio() {
        XCTAssertEqual(
            MenuBarCoordinator.retentionStatusMessage(didWriteTranscript: true, retainedAudioURLs: []),
            "Empty transcript; failed to keep the audio file."
        )
    }

    func testNoAudioAtAllSaysSo() {
        XCTAssertEqual(
            MenuBarCoordinator.noTranscriptStatusMessage(didWriteTranscript: false, outcome: RetentionOutcome(cleanup: .deleted)),
            "No audio was captured."
        )
    }

    func testStrandedAudioSaysItStayedInSessionStorage() {
        let stranded = URL(fileURLWithPath: "/tmp/session/primary.caf")
        let noTranscript = MenuBarCoordinator.noTranscriptStatusMessage(
            didWriteTranscript: false,
            outcome: RetentionOutcome(stranded: [stranded])
        )
        XCTAssertTrue(noTranscript?.contains("stayed in TokDown's session storage") == true)

        let afterTranscript = MenuBarCoordinator.finishedStatusMessage(
            warning: "",
            outcome: RetentionOutcome(stranded: [stranded])
        )
        XCTAssertTrue(afterTranscript?.contains("stayed in TokDown's session storage") == true)
    }

    func testCleanFinishHasNoStatus() {
        XCTAssertNil(MenuBarCoordinator.finishedStatusMessage(warning: "", outcome: RetentionOutcome(cleanup: .deleted)))
    }

    // MARK: - Microphone track completeness

    func testMicrophoneThatRanToTheEndHasNoWarning() {
        let healthy = MicrophoneCaptureSnapshot(frames: 48_000, heardAudio: true, writeError: nil, isRunning: true)
        XCTAssertNil(MenuBarCoordinator.microphoneIncompleteWarning(healthy))
        XCTAssertNil(MenuBarCoordinator.microphoneIncompleteWarning(nil))
    }

    func testMicrophoneStoppedOrFailingWritesIsIncomplete() {
        let stopped = MicrophoneCaptureSnapshot(frames: 48_000, heardAudio: true, writeError: nil, isRunning: false)
        XCTAssertTrue(MenuBarCoordinator.microphoneIncompleteWarning(stopped)?.contains("microphone track is incomplete") == true)

        let failing = MicrophoneCaptureSnapshot(frames: 48_000, heardAudio: true, writeError: "disk full", isRunning: true)
        let warning = MenuBarCoordinator.microphoneIncompleteWarning(failing)
        XCTAssertTrue(warning?.contains("disk full") == true)
        XCTAssertTrue(warning?.contains("microphone track is incomplete") == true)
    }

    func testFallbackAudioBaseNameSanitizesTitle() {
        var components = DateComponents()
        components.year = 2026
        components.month = 5
        components.day = 30
        components.hour = 14
        components.minute = 50
        let date = Calendar(identifier: .gregorian).date(from: components)!

        let base = StorageService.baseName(title: "A/B: Meeting", startTime: date)
        XCTAssertEqual(base, "2026-05-30_14-50_A_B_ Meeting")

        let long = StorageService.baseName(title: String(repeating: "x", count: 200), startTime: date)
        XCTAssertEqual(long, "2026-05-30_14-50_" + String(repeating: "x", count: 60))
    }
}
