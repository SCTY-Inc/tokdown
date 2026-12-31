# AGENTS.md — TokDown

One repo, two apps:
- **macOS menu bar meeting recorder** — the root Swift package. Captures system output and microphone together and saves local markdown transcripts.
- **iOS Limitless Pendant companion** — `iOS/`, an XcodeGen project with its own `CLAUDE.md`. It arrived by subtree merge from tokdown-mobile. Nothing is shared between the apps yet; the next step is extracting a shared `Shared/` target (formatter, transcription protocol, calendar and settings cores).

Product constraints (macOS):
- local transcription only; no cloud, no API keys, no third-party dependencies
- raw audio stays in TokDown-owned session storage and is permanently deleted (not moved to Trash) after a usable transcript; it is kept in the save folder only when transcription returns nothing usable
- a recording is never lost to process death: audio stays on disk until a transcript exists, and interrupted sessions finish on next launch
- output is plain markdown in a user-selected folder
- three states: `idle -> recording -> transcribing -> idle`
- menu bar only (`LSUIElement`), via `MenuBarExtra` with `.menu` style

## Layout

```text
Package.swift
macOS/
  TokDownApp.swift            app entry, menu bar scene, settings window
  MenuBarCoordinator.swift    state machine, permission gating, orchestration
  MenuBarCoordinator+Messages.swift  pure status-message and naming helpers
  MenuBarCoordinator+LiveCaptions.swift  live-caption wiring, menu and Settings toggles
  MenuBarCoordinator+Retention.swift  session close/retention glue and status
  MenuBarViews.swift          menu content and settings UI
  MenuBarIconView.swift       menu bar icon states
  SystemAudioService.swift    Core Audio process tap, output-change listener
  RecordingService.swift      microphone capture (AVAudioEngine input tap), config-change watcher, auto-restart
  CaptureWriter.swift         lock-guarded file writer for both tracks: level, frames, live fan-out, mic conversion, gap fill
  CaptureHealth.swift         live capture-health tracker, disk-space thresholds
  TranscriptionService.swift  SpeechTranscriber / SpeechAnalyzer pipeline, contextual strings
  SpeakerMerge.swift          Me/Them labeling, echo dedupe, merge by timestamp
  LiveTranscriber.swift       streaming SpeechAnalyzer per track for live captions
  LiveCaptionModel.swift      caption window (pure) + observable caption model
  LiveCaptionController.swift live-caption streams, transcriber tasks, overlay lifecycle
  CaptionOverlay.swift        floating non-activating caption panel + SwiftUI view
  TranscriptFormatter.swift   front matter, title inference, markdown
  RecordingSession.swift      session manifest, session folder layout, capture format
  StorageService.swift        transcript paths, session folders
  SessionRetention.swift      the one rule set for which session audio is kept or deleted
  CalendarService.swift       EventKit meetings and access states
  SettingsStore.swift         preferences
  AppModels.swift             data types
  Resources/                  Info.plist, entitlements, TokDownIcon.png (1024px, -> .icns at build)
Tests/                        XCTest + Swift Testing
scripts/
  build-app.sh                build, bundle, sign (dev identity)
  mac-release.sh              Developer ID sign, notarize, staple, zip (copy of the shared ios skill script)
iOS/                          iOS app: App/, Tests/, project.yml (run `xcodegen generate`; .xcodeproj is not tracked)
```

## Commands

```bash
swift test                                  # unit tests
bash scripts/build-app.sh debug && open TokDown.app
pkill -x TokDown
```

Ship a notarized release (needs a `Developer ID Application` identity and a `notary` notarytool profile). Bump `CFBundleShortVersionString` and `CFBundleVersion` in `Info.plist` first:

```bash
bash scripts/build-app.sh release
bash scripts/mac-release.sh TokDown.app macOS/Resources/TokDown.entitlements
gh release create vX.Y.Z TokDown.app.zip
```

Then set `version` and the printed `sha256` in `Casks/tokdown.rb` in `SCTY-Inc/homebrew-tap`.

## Implementation notes

Swift 6 and concurrency:
- `@Observable` only. No `ObservableObject`, `@Published`, `@StateObject`, or `@EnvironmentObject`.
- All services are `@MainActor`. A closure created inside a `@MainActor` type inherits MainActor isolation and SIGTRAPs (`dispatch_assert_queue`) when the system calls it off-main. This has crashed Record twice: the Core Audio IO proc (2026-06-03) and the speech authorization callback (2026-09-30). Prefer the SDK's imported `async` API (`AVCaptureDevice.requestAccess`, `EKEventStore.requestFullAccessToEvents`); otherwise mark the closure `@Sendable`. Never `Task { @MainActor in }` inside a completion handler.
- For non-observed properties used in `deinit` of an `@Observable` class, use `@ObservationIgnored` plus `isolated deinit`, not `nonisolated(unsafe)`.

Audio capture:
- System audio uses a mono global **Core Audio process tap** (`AudioHardwareCreateProcessTap` + private aggregate device on the default output), not ScreenCaptureKit. SCK rode a display-bound stream and captured silence with the lid closed; the tap survives lid-close, and mono halves disk, I/O, and live-caption copies.
- The IO-proc block must be `@convention(block) @Sendable`. It runs on a Core Audio RT thread; `CaptureWriter` (`@unchecked Sendable`) serializes `AVAudioFile` writes, peak metering, and live fan-out with an `NSLock`. Reference: insidegui/AudioCap.
- The microphone uses an `AVAudioEngine` input-node tap (not `AVAudioRecorder`, which gives no buffers), written through the same `CaptureWriter` at the input device's own sample rate; 1-2 channels kept, more summed to mono (`AVAudioConverter.downmix` of a discrete multichannel layout yields silence). The tap block is `@Sendable` for the same reason as the IO proc.
- Mic auto-restart: `AVAudioEngineConfigurationChange` (input switched, headset plugged/unplugged) stops the engine; a `@Sendable` observer sets an `Atomic<Bool>`. On the next 1 s tick, before the health snapshot, `restartIfInterrupted()` builds a new engine on the current default input and keeps writing to the **same** `CaptureWriter`/file, at most `maxRestarts` (3) per recording; after that health reports the mic stopped. The live-caption sink lives on the writer, so it survives. Status shows "Microphone switched to <device>".
- Mic format changes: `CaptureWriter.write` converts any non-matching buffer with an `AVAudioConverter` created lazily per input format, under the writer lock, on the AVAudioEngine tap thread (not a Core Audio RT thread, so allocation is acceptable). The system tap's `ingest` keeps its exact-format fast path and never converts.
- Gap fill: after a restart the writer writes zeros for `(next buffer arrival - its duration) - last buffer arrival` (`CLOCK_UPTIME_RAW`, clamped to 0...30 s) before the first new buffer, so `Me` timestamps stay aligned with `Them`.
- `stopRecording()` returns the final mic snapshot; a write error or an engine not running at stop adds "the microphone track is incomplete" to the status. The transcript is still written.
- `SystemAudioService.stopCapture()` is `async throws`: `.noAudioCaptured` when zero frames were written, `.tapCreationFailed` / `.aggregateCreationFailed` / `.writeFailed` on Core Audio errors.
- After creating the aggregate, its nominal sample rate wins over the tap's if they differ. On the system path `CaptureWriter.ingest` drops (and counts) buffers whose layout does not match the file format instead of writing garbage.
- Meeting Audio records system (`primary.caf`) and mic (`microphone.caf`) in parallel and transcribes each separately: system lines are `Them`, mic lines `Me`, merged by timestamp. No mixing: it added the far-field mic's noise to the clean system track, halved gain, re-encoded lossily, and lost who said what. A `Me` line of 3+ words is dropped as speaker echo when 60% of its words appear in a `Them` line within ±5 s (`SpeakerMerge`).
- If one track's transcription fails or is empty, the transcript comes from the other with a warning; a track that threw, or was never transcribed, is kept in the save folder. If system capture fails, the mic track is transcribed unlabeled; if mic capture fails, the system track is transcribed as `Them` — both with an incomplete-capture warning.

Capture health (each 1 s tick, `CaptureHealthTracker` -> `captureWarningMessage`, highest priority first): write error on either track, disk under 1 GB (read at most every 30 s), system frames stalled 5 s, mic stopped (engine not running, configuration changed, or frames stalled 5 s), mic never above -50 dBFS (sample peak, `CaptureWriter.audibleAmplitude`) after `silenceGraceSeconds` (8), system never audible after 8 s, default output device changed. The output listener is a `@Sendable` block on a private queue that only sets an `Atomic<Bool>`; the timer polls it. Recording refuses to start under 2 GB free.
- Capture format is 16-bit PCM in CAF (`CaptureAudioFormat`), about 0.7–1 GB per hour of Meeting Audio depending on mic channels. Verified with `SIGKILL` 2026-11-04: AAC in `.m4a` or `.caf` is unreadable when the writer dies, because the required index is written on close. ADTS `.aac` survives but `AVURLAsset` misreports duration (46s for 30s), which breaks mixing. `InterruptedCaptureTests` guards this.

Session recovery:
- A restart killed a 49-minute recording on 2026-11-04: audio lived in `$TMPDIR` as `.m4a`, and `loadMeetings()` deleted leftovers. Do not reintroduce a sweep over session folders or tie deletion to a refresh path.
- `createSession` writes `session.json` before capture starts. Finishing a session deletes its folder, so a surviving folder means an unfinished recording. All process death takes this one path; there is deliberately no `applicationShouldTerminate` handler.
- `recoverInterruptedSessions()` runs once at launch and holds `state` at `.transcribing`, so Record is unavailable until it completes. After `maxRecoveryAttempts` (2) a session's audio moves to the save folder instead of crash-looping.
- Source tracks stay until the transcript is written. A `mixed.m4a` left by an older build is kept like a track when there is no usable transcript, and deleted (redundant) after one.

Retention (`SessionRetention.swift`, the only place that decides):
- Decide what to keep by on-disk presence and nonzero size (`holdsData`; only a file that opens with zero frames counts as empty), **never** readability (`hasAudio`). An unreadable file may still hold recoverable audio; `hasAudio` only picks what to transcribe.
- The session folder is deleted only when every file that holds audio was moved (or, after a usable transcript, every untranscribed one). A file that will not move leaves the folder for the next launch and the status says it stayed in TokDown's session storage.
- If that happens after a usable transcript, the manifest gets `savedTranscript` and the transcribed tracks are deleted; recovery then only moves the leftover audio, never writes a second transcript. If the mark cannot be saved, the tracks stay and recovery re-transcribes (duplicate transcript, never lost audio).

Transcription:
- SpeechTranscriber needs no speech-recognition authorization (verified 2026-09-30). Do not reintroduce `SFSpeechRecognizer.requestAuthorization` or `NSSpeechRecognitionUsageDescription`. Only model asset availability is preflighted before recording (`prepareModel`).
- Options: `transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange]`. No preset: `.timeIndexedProgressiveTranscription` includes `.fastResults`, which trades accuracy for latency TokDown never needs on finished files; an A/B on a real clip fixed several word errors at the same ~70x speed.
- Locale comes from `SpeechTranscriber.supportedLocale(equivalentTo: .current)`; nil throws `modelNotInstalled`.
- Contextual strings (meeting title, organizer and attendee names, the Vocabulary setting; deduped, max 100) go in via `analyzer.setContext` before `start(inputAudioFile:finishAfterFile:)`.
- `SpeechAnalyzer` uses `Options(priority: .userInitiated, modelRetention: .lingering)` so sequential tracks stay warm, and `SpeechModels.endRetention()` runs after `finish()` to release RAM on idle. Keep-alive: `_ = analyzer` must come **after** the `for try await` loop (ARC ends lifetime at last use).
- `transcribe()` timeout is `max(300, duration×2 + 60)` seconds (1800 when duration is unreadable), raced in a `withThrowingTaskGroup`; throws `TranscriptionError.timeout`.

Live captions (preview only):
- A floating overlay shows captions while recording. They never touch capture files, recovery, or the saved transcript, which still comes from the accurate file pass. Any live failure is logged and swallowed; the recording continues. `recoverInterruptedSessions` never starts them.
- Fan-out: `CaptureWriter` deep-copies each written buffer and `yield`s it into an `AsyncStream` made with `.bufferingNewest(64)`, so the audio thread never blocks and old buffers drop under load. One copy + yield is the only extra work on the Core Audio RT thread. `CapturedAudio` is an `@unchecked Sendable` box: the copy has one owner after the handoff.
- `LiveTranscriber` runs per track ("Them" system, "Me" mic) on a detached task: `AVAudioConverter` to `SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith:considering:)` with `.whileInUse` model retention, then `analyzer.start(inputSequence:)`. It uses `.progressiveTranscription` **on purpose**: captions want volatile, fast results; the file pass deliberately does not. Same locale (`prepareModel`) and `contextualStrings` as the file pass. The feed loop and the results loop are two children of one task group: whichever ends first (input finished, results stream threw or ended) finishes the feed, calls `cancelAndFinishNow()`, and cancels the other, and the error reaches the controller's log. Stop finishes the stream and cancels the task; `stopRecording` never awaits it. A generation counter drops late results.
- `CaptionWindow` (pure, tested) keeps the last 3 final lines plus one volatile line per speaker, ordered by first appearance.
- `CaptionOverlayPanel`: borderless `.nonactivatingPanel`, `.floating`, `[.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]`, never key or main, movable by background, frame autosaved (default bottom-center), height follows content. `sharingType = .none` when "Hide captions from screen sharing" is on; recent macOS does not honor it for every capture path, so it is best effort.
- Hidden captions (setting off, or the menu toggle) do not transcribe at all. The menu toggle and both Settings toggles go through the coordinator (`setLiveCaptionsVisible`, `setCaptionsHiddenFromScreenShare`), so they start/stop captions and update the panel's `sharingType` mid-recording, and persist the setting.

Storage, calendar, settings:
- `StorageService` records under `~/Library/Application Support/TokDown/Sessions/<date>_<uuid>/` (excluded from backup) and writes only `.md` to the selected folder.
- Filenames: `YYYY-MM-DD_HH-mm_Title[-2].md`, date-first, collision-safe. `latestTranscriptURL` backs "Open Latest Transcript".
- Calendar needs full access; `.writeOnly` is upgrade-required, not success. `EKEventStore.changedNotification` refreshes meetings only when idle.
- `SettingsStore.init(defaults:)` takes a `UserDefaults` suite; tests use `UserDefaults(suiteName: UUID().uuidString)`. New `AppSettings` keys must use `decodeIfPresent` so older stored settings still load.
- TCC permissions depend on code signing. Switching signing identity (dev -> Developer ID) resets grants once.

## Verify

A change is done when `swift test` passes, `build-app.sh debug` produces the app, and the changed workflow works in the running app. TCC, menu bar rendering, and audio capture are runtime-only, so check manually as relevant:
- recording starts and stops; transcript lands in the chosen folder with a meaningful date-first name
- Meeting Audio captures a remote voice (system output) and a local voice (mic), including with headphones
- selected meetings add calendar front matter
- session audio is permanently deleted; the transcript folder holds markdown only
- killing the app mid-recording (`pkill -9 -x TokDown`) and relaunching produces a transcript
- silent system-audio capture fails loudly instead of writing `(No transcript)`
- live warnings appear for a muted mic, an unplugged output device, and an output switch
- live captions appear for both speakers, toggle from the menu, stay off screen shares when set, and never change the saved transcript
- Meeting Audio transcripts label `Me:` and `Them:`; on speakers, your mic's echo of the remote side is not duplicated
- settings persist across relaunch

Update `README.md` when behavior, install, or permissions change.

## Transcript format contract

Keep stable unless there is a clear product reason; document any change in `README.md`.

```markdown
---
title: "Meeting Title"
source: "calendar_selection"
calendar_provider: "apple_calendar"
audio_source: "system_audio_and_microphone"
recording_started_at: "2026-03-09T14:00:00-04:00"
recording_ended_at: "2026-03-09T14:30:00-04:00"
calendar: "Work"
event_id: "abc123"
event_start: "2026-03-09T14:00:00-04:00"
event_end: "2026-03-09T14:30:00-04:00"
location: "Zoom"
url: "https://zoom.us/j/123"
organizer:
  name: "Jane Doe"
  email: "jane@example.com"
attendees:
  - name: "Jane Doe"
    email: "jane@example.com"
notes: |
  Agenda and invite notes.
---

# Meeting Title

2026-03-09 14:00–14:30

[00:05] Them: First chunk of the remote side, grouped by ~5s windows.

[00:09] Me: A speaker change always starts a new chunk.

[00:12] Them: Next chunk continues here.
```

Manual recordings omit calendar fields and infer a title from the transcript. Microphone Only (and Meeting Audio whose system capture failed) has no speaker labels: `[00:05] text`.
