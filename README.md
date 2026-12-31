# TokDown

<img src="macOS/Resources/TokDownIcon.png" width="128" alt="TokDown app icon">

**Talk in. Markdown out.**

TokDown is a macOS menu bar app that records everyone in a meeting — the people heard through system audio plus the person using the Mac's microphone — and transcribes the conversation to markdown entirely on-device. A microphone-only mode is available for dictation and in-person conversations. It uses Apple's new [SpeechTranscriber](https://developer.apple.com/documentation/speech/speechtranscriber) API introduced in macOS Tahoe (macOS 26).

## Install

```bash
brew install scty-inc/tap/tokdown
```

Or download `TokDown.app.zip` from [Releases](../../releases), unzip, and move `TokDown.app` to `/Applications`. Requires macOS 26. Builds are notarized.

TokDown lives in the menu bar, not the Dock. Open **Settings** from the menu to change the save folder, choose Meeting Audio or Microphone Only, add vocabulary, and turn live captions on or off.

## Why TokDown

Most transcription tools trap your notes in another app or SaaS dashboard. TokDown writes plain markdown files to a folder — searchable, versionable, and ready to feed into agents, prompts, and automations.

- Record both sides of meetings and calls, with or without headphones
- Get timestamped markdown with YAML front matter (calendar metadata, attendees, links) and `Me:` / `Them:` speaker labels
- Live captions on screen while you record, in a small floating overlay — a quick preview; the saved transcript comes from a more accurate pass afterwards
- No audio kept after a good transcript — capture audio is deleted permanently; it is kept only when transcription fails, so nothing is silently lost
- Survives interruptions — if a restart, crash, or power loss cuts off a recording, TokDown transcribes what it captured the next time it launches
- No dependencies, no accounts, no API keys in the macOS app
- Plain Swift using Apple frameworks; transcription runs on-device, and macOS downloads the speech model on first use

## How it works

1. Click the menu bar icon
2. Pick an upcoming calendar meeting or start recording immediately
3. Leave **Meeting Audio** selected to record both system output and your microphone, or choose **Microphone Only** for dictation and in-person conversations
4. Stop when done
5. TokDown transcribes the two meeting tracks separately, labels them `Them` (system audio) and `Me` (microphone), merges them by time, and saves a `.md` file — typically in under a minute
6. If either meeting track fails, TokDown reports the incomplete capture instead of silently presenting it as a complete meeting. While recording, the menu warns if the microphone hears nothing, system audio stops arriving, the output device changes, or disk space runs low; TokDown will not start with under 2 GB free. If you switch microphones or plug in a headset mid-meeting, TokDown picks up the new default input and keeps recording (up to three times per recording), filling the moment of the switch with silence so timestamps stay aligned
7. The latest transcript can be opened directly from the menu bar
8. On a successful transcript all capture audio is deleted permanently; if transcription or audio preparation fails, recoverable audio is **kept** in the save folder
9. If a recording is interrupted, TokDown finishes it on next launch, keeping any calendar details. Record is unavailable until recovery completes

Transcripts are saved to `~/Documents/Transcripts/` by default:

```text
2026-03-09_17-38_Standup.md
2026-03-09_18-00_Quarterly_planning_kickoff.md
```

Meeting recordings use the calendar event title. Manual recordings infer a title from the transcript text. If two recordings share the same title within the same minute, TokDown appends `-2`, `-3`, and so on instead of overwriting the earlier file.

Raw audio is recorded to a TokDown-owned session folder in `~/Library/Application Support/TokDown/Sessions`, excluded from Time Machine. Tracks are uncompressed while recording so they stay readable if TokDown is cut off, which uses about 1 GB per hour of Meeting Audio until the session finishes. Meeting Audio captures system output and microphone into separate tracks and transcribes each one on its own, so the clean system audio is never muddied by room noise. After a successful transcript the whole session is permanently deleted. If transcription returns nothing usable, every audio file is moved into the save folder so the meeting is not silently lost, even one TokDown cannot read itself. If a file cannot be moved, it stays in the session folder and TokDown tries again on next launch. The selected transcript folder otherwise receives markdown files only.

After a successful save, the menu bar shows **Open Latest Transcript** so the newest markdown file is one click away without changing the app's folder-first workflow.

## Transcript format

```markdown
---
title: "Standup"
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
  - name: "Alex Smith"
    email: "alex@example.com"
notes: |
  Agenda and invite notes.
---

# Standup

2026-03-09 14:00–14:30

[00:05] Them: First chunk of the remote side, grouped by ~5s windows.

[00:09] Me: A speaker change always starts a new chunk.

[00:12] Them: Next chunk continues here.
```

Manual recordings use the same shape but omit calendar-specific fields. Microphone Only recordings have no speaker labels (`[00:05] text`).

`Them` is everything your Mac plays; `Me` is your microphone. Without headphones the microphone also hears the remote side, so TokDown drops a `Me` line when most of its words match a `Them` line within five seconds. Short replies are always kept. Echo that the speech model transcribes differently can still slip through, and a genuine `Me` line that repeats the other person nearly word for word can be dropped; headphones avoid both.

### Live captions

While recording, a floating overlay shows live captions: `Them` lines in white, your own `Me` lines in amber (no speaker tags in Microphone Only). It stays above other windows, follows you across Spaces and full-screen apps, never takes focus, and can be dragged anywhere; its position is remembered. Toggle it from the menu while recording (**Show/Hide Live Captions**) or in Settings ▸ **Live Captions**. Hidden captions do no transcription work.

Captions use Apple's low-latency speech mode, so they are rougher than the saved transcript, which is always produced afterwards from the recorded audio. Captions never change the transcript or the recording; if they fail, recording continues.

**Hide captions from screen sharing** (on by default) asks macOS to leave the overlay out of screen captures. Recent macOS versions do not honor this for every capture method, so some screen-sharing apps may still show it.

### Vocabulary

Settings ▸ **Vocabulary** takes comma-separated names and terms (e.g. `Claude, GiveCare`). TokDown passes them to the on-device speech model as hints, together with the selected meeting's title, organizer, and attendee names. Transcription uses Apple's accurate mode rather than the low-latency one, since it always runs on a finished recording.

## Permissions

On first relevant use, macOS may prompt for:

- **Audio Recording** — captures the people heard through system audio as one part of Meeting Audio (survives lid-closed / display-off, unlike screen capture)
- **Microphone** — captures the local speaker for Meeting Audio, or the complete recording in Microphone Only mode
- **Calendar** (optional, full access) — shows upcoming meetings in the menu; write-only access is not enough to read them

## Build from source

```bash
swift test
bash scripts/build-app.sh debug
open TokDown.app
```

With several signing identities, pick one: `SIGNING_IDENTITY="Apple Development: …" bash scripts/build-app.sh debug`. Release and notarization steps are in [AGENTS.md](AGENTS.md).

## Stack

Plain Swift 6, no dependencies. This repo also holds an iOS companion for the Limitless Pendant in [`iOS/`](iOS/).

| Framework | Purpose |
|---|---|
| Speech (SpeechTranscriber) | On-device transcription — new in macOS 26 |
| Core Audio (process tap) | System audio capture — `AudioHardwareCreateProcessTap` + aggregate device |
| AVFoundation | Audio recording and file I/O |
| EventKit | Calendar meeting integration |

## License

MIT
