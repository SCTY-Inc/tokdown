import XCTest
@testable import TokDown

final class TranscriptFormatterTests: XCTestCase {
    func testCalendarSelectionAddsFrontMatter() {
        let formatter = TranscriptFormatter(timeZone: TimeZone(secondsFromGMT: 0)!)
        let start = date("2026-03-13T14:00:00Z")
        let end = date("2026-03-13T14:30:00Z")
        let meeting = UpcomingMeeting(
            id: "event-123",
            title: "Weekly Product Sync",
            startDate: start,
            endDate: end,
            calendarTitle: "Work",
            location: "Zoom",
            notes: "Agenda line 1\nAgenda line 2",
            url: URL(string: "https://zoom.us/j/123"),
            organizer: MeetingPerson(name: "Jane Doe", email: "jane@example.com"),
            attendees: [
                MeetingPerson(name: "Jane Doe", email: "jane@example.com"),
                MeetingPerson(name: "Alex Smith", email: "alex@example.com")
            ]
        )

        let document = formatter.makeDocument(
            fallbackTitle: meeting.title,
            startTime: start,
            endTime: end,
            audioSource: .systemAudio,
            meeting: meeting,
            fullText: "Intro roadmap blockers next steps",
            lines: [
                TranscriptLine(timestamp: 0, text: "Intro roadmap"),
                TranscriptLine(timestamp: 6, text: "Blockers next steps")
            ]
        )

        XCTAssertEqual(document.title, "Weekly Product Sync")
        XCTAssertEqual(document.markdown, """
---
title: \"Weekly Product Sync\"
source: \"calendar_selection\"
calendar_provider: \"apple_calendar\"
audio_source: \"system_audio_and_microphone\"
recording_started_at: \"2026-03-13T14:00:00Z\"
recording_ended_at: \"2026-03-13T14:30:00Z\"
calendar: \"Work\"
event_id: \"event-123\"
event_start: \"2026-03-13T14:00:00Z\"
event_end: \"2026-03-13T14:30:00Z\"
location: \"Zoom\"
url: \"https://zoom.us/j/123\"
organizer:
  name: \"Jane Doe\"
  email: \"jane@example.com\"
attendees:
  - name: \"Jane Doe\"
    email: \"jane@example.com\"
  - name: \"Alex Smith\"
    email: \"alex@example.com\"
notes: |
  Agenda line 1
  Agenda line 2
---

# Weekly Product Sync

2026-03-13 14:00–14:30

[00:00] Intro roadmap

[00:06] Blockers next steps
""")
    }

    func testManualRecordingUsesTranscriptTextForTitle() {
        let formatter = TranscriptFormatter(timeZone: TimeZone(secondsFromGMT: 0)!)
        let start = date("2026-03-13T16:00:00Z")
        let end = date("2026-03-13T16:12:00Z")

        let document = formatter.makeDocument(
            fallbackTitle: "Recording",
            startTime: start,
            endTime: end,
            audioSource: .systemAudio,
            meeting: nil,
            fullText: "Quarterly planning kickoff and budget review with hiring updates.",
            lines: []
        )

        XCTAssertEqual(document.title, "Quarterly planning kickoff and budget review with hiring updates")
        XCTAssertEqual(document.markdown, """
---
title: \"Quarterly planning kickoff and budget review with hiring updates\"
source: \"manual_recording\"
audio_source: \"system_audio_and_microphone\"
recording_started_at: \"2026-03-13T16:00:00Z\"
recording_ended_at: \"2026-03-13T16:12:00Z\"
---

# Quarterly planning kickoff and budget review with hiring updates

2026-03-13 16:00–16:12

Quarterly planning kickoff and budget review with hiring updates.
""")
    }

    func testSpeakerLabelsRenderAndSpeakerChangeStartsNewChunk() {
        let formatter = TranscriptFormatter(timeZone: TimeZone(secondsFromGMT: 0)!)
        let start = date("2026-03-13T14:00:00Z")
        let document = formatter.makeDocument(
            fallbackTitle: "Sync",
            startTime: start,
            endTime: start.addingTimeInterval(60),
            audioSource: .systemAudio,
            meeting: nil,
            fullText: "Hello. Hi. How are you? Good thanks.",
            lines: [
                TranscriptLine(timestamp: 0, text: "Hello.", speaker: "Them"),
                TranscriptLine(timestamp: 1, text: "Hi.", speaker: "Me"),
                TranscriptLine(timestamp: 2, text: "How are you?", speaker: "Them"),
                TranscriptLine(timestamp: 3, text: "Still me.", speaker: "Them"),
                TranscriptLine(timestamp: 9, text: "New window.", speaker: "Them")
            ]
        )

        XCTAssertTrue(document.markdown.hasSuffix("""
[00:00] Them: Hello.

[00:01] Me: Hi.

[00:02] Them: How are you? Still me.

[00:09] Them: New window.
"""))
    }

    func testUnlabeledLinesStillGroupIntoFiveSecondChunks() {
        let formatter = TranscriptFormatter(timeZone: TimeZone(secondsFromGMT: 0)!)
        let start = date("2026-03-13T14:00:00Z")
        let document = formatter.makeDocument(
            fallbackTitle: "Note",
            startTime: start,
            endTime: start.addingTimeInterval(60),
            audioSource: .microphone,
            meeting: nil,
            fullText: "a b c",
            lines: [
                TranscriptLine(timestamp: 0, text: "a"),
                TranscriptLine(timestamp: 5, text: "b"),
                TranscriptLine(timestamp: 6, text: "c")
            ]
        )

        XCTAssertTrue(document.markdown.hasSuffix("[00:00] a b\n\n[00:06] c"))
    }

    func testQuotedYAMLEscapesNewlinesAndTabs() {
        let formatter = TranscriptFormatter(timeZone: TimeZone(secondsFromGMT: 0)!)
        let start = date("2026-03-13T14:00:00Z")
        let meeting = UpcomingMeeting(
            id: "event-1",
            title: "Sync \"Q2\"",
            startDate: start,
            endDate: start.addingTimeInterval(1800),
            location: "123 Main St\nSan Francisco,\tCA"
        )
        let document = formatter.makeDocument(
            fallbackTitle: meeting.title,
            startTime: start,
            endTime: start.addingTimeInterval(1800),
            audioSource: .systemAudio,
            meeting: meeting,
            fullText: "Hello",
            lines: [TranscriptLine(timestamp: 0, text: "Hello")]
        )

        XCTAssertTrue(document.markdown.contains("title: \"Sync \\\"Q2\\\"\""))
        XCTAssertTrue(document.markdown.contains("location: \"123 Main St\\nSan Francisco,\\tCA\""))
    }

    private func date(_ value: String) -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)!
    }
}
