import XCTest
@testable import TokDown

final class SpeakerMergeTests: XCTestCase {
    private func me(_ timestamp: TimeInterval, _ text: String) -> TranscriptLine {
        TranscriptLine(timestamp: timestamp, text: text, speaker: TranscriptLine.me)
    }

    private func them(_ timestamp: TimeInterval, _ text: String) -> TranscriptLine {
        TranscriptLine(timestamp: timestamp, text: text, speaker: TranscriptLine.them)
    }

    // MARK: - Echo dedupe

    func testDropsMicrophoneEchoOfRemoteSpeech() {
        let remote = [them(10, "We should ship the release on Thursday.")]
        let local = [me(11, "we should ship the release Thursday")]

        XCTAssertEqual(SpeakerMerge.removingEchoes(from: local, matching: remote), [])
    }

    func testKeepsGenuineReplies() {
        let remote = [them(10, "We should ship the release on Thursday.")]
        let local = [me(12, "I think Friday works better for QA.")]

        XCTAssertEqual(SpeakerMerge.removingEchoes(from: local, matching: remote), local)
    }

    func testKeepsShortLinesEvenWhenTheyRepeatTheRemoteSide() {
        let remote = [them(10, "Thursday works")]
        let local = [me(10, "Thursday works")]

        XCTAssertEqual(SpeakerMerge.removingEchoes(from: local, matching: remote), local)
    }

    func testEchoNeedsSixtyPercentOfWords() {
        let remote = [them(10, "alpha beta gamma delta epsilon")]
        // 3 of 5 shared = 60%: echo. 2 of 5 = 40%: kept.
        XCTAssertEqual(SpeakerMerge.removingEchoes(from: [me(10, "alpha beta gamma one two")], matching: remote), [])
        let kept = [me(10, "alpha beta one two three")]
        XCTAssertEqual(SpeakerMerge.removingEchoes(from: kept, matching: remote), kept)
    }

    func testEchoWindowIsFiveSecondsEitherSide() {
        let remote = [them(20, "the budget review moves to next week")]
        let text = "the budget review moves to next week"

        XCTAssertEqual(SpeakerMerge.removingEchoes(from: [me(25, text)], matching: remote), [])
        XCTAssertEqual(SpeakerMerge.removingEchoes(from: [me(15, text)], matching: remote), [])
        XCTAssertEqual(SpeakerMerge.removingEchoes(from: [me(25.5, text)], matching: remote).count, 1)
        XCTAssertEqual(SpeakerMerge.removingEchoes(from: [me(14.5, text)], matching: remote).count, 1)
    }

    func testNormalizationIgnoresCaseAndPunctuation() {
        XCTAssertEqual(SpeakerMerge.normalizedWords("Hello, World! It's 5pm."), ["hello", "world", "it", "s", "5pm"])
    }

    // MARK: - Combining tracks

    private let systemURL = URL(fileURLWithPath: "/tmp/primary.caf")
    private let microphoneURL = URL(fileURLWithPath: "/tmp/microphone.caf")

    private struct Failure: LocalizedError {
        var errorDescription: String? { "model busy" }
    }

    func testCombineLabelsAndOrdersLinesByTime() {
        let combined = SpeakerMerge.combine([
            TrackTranscription(speaker: TranscriptLine.them, audioURL: systemURL, result: .success([
                TranscriptLine(timestamp: 0, text: "Hi there, can you hear me?"),
                TranscriptLine(timestamp: 8, text: "Great, let's start.")
            ])),
            TrackTranscription(speaker: TranscriptLine.me, audioURL: microphoneURL, result: .success([
                TranscriptLine(timestamp: 4, text: "Yes, loud and clear.")
            ]))
        ])

        XCTAssertEqual(combined.lines, [
            them(0, "Hi there, can you hear me?"),
            me(4, "Yes, loud and clear."),
            them(8, "Great, let's start.")
        ])
        XCTAssertNil(combined.warning)
        XCTAssertTrue(combined.failedAudioURLs.isEmpty)
    }

    func testCombineFallsBackToGoodTrackWhenOtherFails() {
        let combined = SpeakerMerge.combine([
            TrackTranscription(speaker: TranscriptLine.them, audioURL: systemURL, result: .failure(Failure())),
            TrackTranscription(speaker: TranscriptLine.me, audioURL: microphoneURL, result: .success([
                TranscriptLine(timestamp: 1, text: "Notes for later.")
            ]))
        ])

        XCTAssertEqual(combined.lines, [me(1, "Notes for later.")])
        XCTAssertEqual(combined.warning, "Could not transcribe system audio: model busy")
        XCTAssertEqual(combined.failedAudioURLs, [systemURL])
    }

    func testCombineWarnsWhenOneTrackIsEmpty() {
        let combined = SpeakerMerge.combine([
            TrackTranscription(speaker: TranscriptLine.them, audioURL: systemURL, result: .success([
                TranscriptLine(timestamp: 1, text: "Welcome everyone.")
            ])),
            TrackTranscription(speaker: TranscriptLine.me, audioURL: microphoneURL, result: .success([]))
        ])

        XCTAssertEqual(combined.lines.count, 1)
        XCTAssertEqual(combined.warning, "No speech found in microphone audio.")
        XCTAssertTrue(combined.failedAudioURLs.isEmpty)
    }

    func testCombineWithNoUsableTrackReportsTheError() {
        let combined = SpeakerMerge.combine([
            TrackTranscription(speaker: nil, audioURL: microphoneURL, result: .failure(Failure()))
        ])

        XCTAssertTrue(combined.lines.isEmpty)
        XCTAssertEqual(combined.firstError?.localizedDescription, "model busy")
        XCTAssertNil(combined.warning)
    }

    func testSingleUnlabeledTrackStaysUnlabeled() {
        let combined = SpeakerMerge.combine([
            TrackTranscription(speaker: nil, audioURL: microphoneURL, result: .success([
                TranscriptLine(timestamp: 0, text: "Dictation note.")
            ]))
        ])
        XCTAssertNil(combined.lines.first?.speaker)
    }
}
