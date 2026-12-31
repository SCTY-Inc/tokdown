import XCTest
import AVFoundation
@testable import TokDown

final class CaptionWindowTests: XCTestCase {
    private func update(_ speaker: String, _ text: String, final: Bool = false) -> LiveCaptionUpdate {
        LiveCaptionUpdate(speaker: speaker, text: text, isFinal: final)
    }

    private func texts(_ window: CaptionWindow) -> [String] {
        window.lines.map { "\($0.speaker):\($0.text)\($0.isFinal ? "" : "…")" }
    }

    func testVolatileResultReplacesPreviousVolatileForSpeaker() {
        var window = CaptionWindow()
        window.apply(update("Them", "hello"))
        window.apply(update("Them", "hello there"))
        XCTAssertEqual(texts(window), ["Them:hello there…"])
    }

    func testFinalResultReplacesVolatileAndKeepsItsPlace() {
        var window = CaptionWindow()
        window.apply(update("Them", "hello"))
        let id = window.lines[0].id
        window.apply(update("Them", "Hello there.", final: true))
        XCTAssertEqual(texts(window), ["Them:Hello there."])
        XCTAssertEqual(window.lines[0].id, id)

        window.apply(update("Them", "next"))
        XCTAssertEqual(texts(window), ["Them:Hello there.", "Them:next…"])
    }

    func testFinalizedLinesAreCappedOldestFirst() {
        var window = CaptionWindow()
        for index in 1...5 {
            window.apply(update("Them", "line \(index)", final: true))
        }
        window.apply(update("Them", "in progress"))
        XCTAssertEqual(texts(window), ["Them:line 3", "Them:line 4", "Them:line 5", "Them:in progress…"])
    }

    func testTwoSpeakersAreOrderedByFirstAppearance() {
        var window = CaptionWindow()
        window.apply(update("Them", "so the plan"))
        window.apply(update("Me", "right"))
        window.apply(update("Me", "Right.", final: true))
        window.apply(update("Them", "So the plan is set.", final: true))
        window.apply(update("Me", "great"))
        XCTAssertEqual(texts(window), ["Them:So the plan is set.", "Me:Right.", "Me:great…"])
    }

    func testEmptyResultClearsVolatileLine() {
        var window = CaptionWindow()
        window.apply(update("Me", "um"))
        window.apply(update("Me", "  "))
        XCTAssertTrue(window.lines.isEmpty)
        window.apply(update("Me", "", final: true))
        XCTAssertTrue(window.lines.isEmpty)
    }
}

final class LiveTranscriberConversionTests: XCTestCase {
    /// Converts a hardware-style 48 kHz stereo buffer to a 16 kHz mono analyzer format.
    func testConvertsRateAndDownmixes() throws {
        let input = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let output = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true))
        let converter = try XCTUnwrap(AVAudioConverter(from: input, to: output))
        converter.downmix = true

        var total: AVAudioFrameCount = 0
        for _ in 0..<10 {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: input, frameCapacity: 4_800))
            buffer.frameLength = 4_800
            for channel in 0..<2 {
                for frame in 0..<4_800 { buffer.floatChannelData![channel][frame] = sin(Float(frame) * 0.05) * 0.5 }
            }
            let converted = converter.convertStreaming(buffer)
            XCTAssertEqual(converted?.format.sampleRate, 16_000)
            XCTAssertEqual(converted?.format.channelCount, 1)
            total += converted?.frameLength ?? 0
        }
        // One second in; resampler latency may hold back a few frames.
        XCTAssertGreaterThan(total, 15_500)
        XCTAssertLessThanOrEqual(total, 16_000)
    }
}
