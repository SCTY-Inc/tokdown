import XCTest
@testable import TokDown

final class TranscriptionServiceTests: XCTestCase {
    func testTranscriptionTimeoutScalesWithDuration() {
        // A 30-minute recording must get well beyond the old fixed 5-min cap.
        XCTAssertEqual(
            TranscriptionService.transcriptionTimeoutSeconds(forDurationSeconds: 30 * 60),
            Int(30 * 60 * 2) + 60
        )
    }

    func testTranscriptionTimeoutEnforcesFiveMinuteFloor() {
        XCTAssertEqual(
            TranscriptionService.transcriptionTimeoutSeconds(forDurationSeconds: 10),
            300
        )
    }

    func testTranscriptionTimeoutUsesLongDefaultForUnknownDuration() {
        XCTAssertEqual(
            TranscriptionService.transcriptionTimeoutSeconds(forDurationSeconds: 0),
            TranscriptionService.unknownDurationTimeoutSeconds
        )
        XCTAssertEqual(
            TranscriptionService.transcriptionTimeoutSeconds(forAudioAt: URL(fileURLWithPath: "/tmp/does-not-exist.m4a")),
            TranscriptionService.unknownDurationTimeoutSeconds
        )
    }

    func testContextualStringsUseMeetingNamesThenVocabularyWithoutDuplicates() {
        let meeting = UpcomingMeeting(
            id: "1",
            title: "GiveCare sync",
            startDate: Date(),
            endDate: Date(),
            organizer: MeetingPerson(name: "Jane Doe", email: "jane@example.com"),
            attendees: [
                MeetingPerson(name: "jane doe", email: "jane@example.com"),
                MeetingPerson(email: "noname@example.com"),
                MeetingPerson(name: "Alex Smith")
            ]
        )

        XCTAssertEqual(
            TranscriptionService.contextualStrings(meeting: meeting, vocabulary: ["  Claude ", "", "alex smith"]),
            ["GiveCare sync", "Jane Doe", "Alex Smith", "Claude"]
        )
    }

    func testContextualStringsAreCapped() {
        let vocabulary = (0..<250).map { "term\($0)" }
        let strings = TranscriptionService.contextualStrings(meeting: nil, vocabulary: vocabulary)
        XCTAssertEqual(strings.count, TranscriptionService.maxContextualStrings)
        XCTAssertEqual(strings.first, "term0")
    }
}
