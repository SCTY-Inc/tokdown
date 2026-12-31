import XCTest
import AVFoundation
@testable import TokDown

/// Feeds `CaptureWriter` PCM buffers as the microphone engine tap would, with a real file.
final class CaptureWriterTests: XCTestCase {
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!

    private func makeWriter() throws -> (CaptureWriter, URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).caf")
        let file = try AVAudioFile(
            forWriting: url,
            settings: CaptureAudioFormat.settings(sampleRate: 48_000, channels: 1),
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return (CaptureWriter(file: file), url)
    }

    private func buffer(frames: AVAudioFrameCount, sample: Float, format: AVAudioFormat? = nil) throws -> AVAudioPCMBuffer {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format ?? self.format, frameCapacity: frames))
        buffer.frameLength = frames
        for channel in 0..<Int(buffer.format.channelCount) {
            let samples = try XCTUnwrap(buffer.floatChannelData?[channel])
            for frame in 0..<Int(frames) { samples[frame] = sample }
        }
        return buffer
    }

    func testBuffersAreWrittenAndCounted() throws {
        let (writer, url) = try makeWriter()
        writer.write(try buffer(frames: 4_800, sample: 0.2))
        writer.write(try buffer(frames: 4_800, sample: 0.2))
        let result = writer.finish()

        XCTAssertEqual(result.frames, 9_600)
        XCTAssertTrue(result.heardAudio)
        XCTAssertNil(result.writeError)
        XCTAssertEqual(try AVAudioFile(forReading: url).length, 9_600)
    }

    func testSamplesAtOrBelowMinusFiftyDecibelsAreNotHeard() throws {
        let (writer, _) = try makeWriter()
        writer.write(try buffer(frames: 4_800, sample: 0.003))
        XCTAssertFalse(writer.snapshot().heardAudio)
        writer.write(try buffer(frames: 4_800, sample: -0.004))
        XCTAssertTrue(writer.snapshot().heardAudio)
    }

    func testHeardOnceStaysHeard() throws {
        let (writer, _) = try makeWriter()
        writer.write(try buffer(frames: 480, sample: 0.5))
        writer.write(try buffer(frames: 480, sample: 0))
        XCTAssertTrue(writer.finish().heardAudio)
    }

    /// A device switch mid-recording: 44.1 kHz stereo into the 48 kHz mono file.
    func testBufferInAnotherFormatIsConvertedToFileFormat() throws {
        let (writer, url) = try makeWriter()
        let stereo = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        for _ in 0..<10 {
            writer.write(try buffer(frames: 4_410, sample: 0.25, format: stereo))
        }
        let result = writer.finish()

        // One second in; resampler latency may hold back a few hundred frames.
        XCTAssertEqual(Double(result.frames), 48_000, accuracy: 960)
        XCTAssertEqual(result.droppedBuffers, 0)
        XCTAssertTrue(result.heardAudio)
        XCTAssertEqual(try AVAudioFile(forReading: url).length, result.frames)
    }

    /// Regression: a converter's downmix of a discrete 4-channel layout yields silence.
    /// Signal on one channel of a multichannel interface must reach the mono file.
    func testFourChannelInputIsSummedToMono() throws {
        let (writer, url) = try makeWriter()
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 4))
        let fourChannel = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, interleaved: false, channelLayout: layout)
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: fourChannel, frameCapacity: 4_800))
        input.frameLength = 4_800
        for channel in 0..<4 {
            for frame in 0..<4_800 { input.floatChannelData![channel][frame] = channel == 2 ? 0.5 : 0 }
        }
        writer.write(input)
        XCTAssertEqual(writer.finish().frames, 4_800)

        let file = try AVAudioFile(forReading: url)
        let readBack = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4_800))
        try file.read(into: readBack)
        XCTAssertEqual(readBack.floatChannelData![0][2_400], 0.5, accuracy: 0.001)
    }

    func testInterleavedFourChannelInputIsSummedToMono() throws {
        let (writer, url) = try makeWriter()
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 4))
        let fourChannel = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, interleaved: true, channelLayout: layout)
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: fourChannel, frameCapacity: 4_800))
        input.frameLength = 4_800
        let samples = try XCTUnwrap(input.audioBufferList.pointee.mBuffers.mData).assumingMemoryBound(to: Float.self)
        for frame in 0..<4_800 {
            for channel in 0..<4 {
                samples[frame * 4 + channel] = channel == 1 ? 0.5 : 0
            }
        }
        writer.write(input)
        let result = writer.finish()
        XCTAssertEqual(result.frames, 4_800)
        XCTAssertEqual(result.droppedBuffers, 0)

        let file = try AVAudioFile(forReading: url)
        let readBack = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4_800))
        try file.read(into: readBack)
        XCTAssertEqual(readBack.floatChannelData![0][2_400], 0.5, accuracy: 0.001)
    }

    func testLateWriteAfterFinishIsIgnored() throws {
        let (writer, _) = try makeWriter()
        writer.write(try buffer(frames: 480, sample: 0.2))
        let finished = writer.finish()
        XCTAssertEqual(finished.frames, 480)
        XCTAssertNil(finished.writeError)

        writer.write(try buffer(frames: 480, sample: 0.2))
        let after = writer.snapshot()
        XCTAssertEqual(after.frames, 480)
        XCTAssertNil(after.writeError)
    }

    /// After a microphone restart, the outage is filled with silence so the track keeps
    /// wall-clock time: 2 s between the last buffer and the start of the next one.
    func testGapAfterRestartIsFilledWithSilence() throws {
        let (writer, url) = try makeWriter()
        writer.write(try buffer(frames: 4_800, sample: 0.5), arrivedAt: 10)
        writer.bridgeGapBeforeNextBuffer()
        writer.write(try buffer(frames: 4_800, sample: 0.5), arrivedAt: 12.1)
        // A later buffer is contiguous again: no more padding.
        writer.write(try buffer(frames: 4_800, sample: 0.5), arrivedAt: 15)
        let result = writer.finish()

        XCTAssertEqual(result.frames, 4_800 + 96_000 + 4_800 + 4_800)
        let file = try AVAudioFile(forReading: url)
        let readBack = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: readBack)
        XCTAssertEqual(readBack.floatChannelData![0][4_800 + 48_000], 0)
        XCTAssertEqual(readBack.floatChannelData![0][4_800 + 96_000 + 10], 0.5, accuracy: 0.001)
    }

    func testGapFramesAreClampedToZeroAndThirtySeconds() {
        XCTAssertEqual(CaptureWriter.gapFrames(lastBufferArrival: 10, nextBufferArrival: 10.05, nextBufferSeconds: 0.1, sampleRate: 48_000), 0)
        XCTAssertEqual(CaptureWriter.gapFrames(lastBufferArrival: 10, nextBufferArrival: 10.6, nextBufferSeconds: 0.1, sampleRate: 48_000), 24_000)
        XCTAssertEqual(CaptureWriter.gapFrames(lastBufferArrival: 10, nextBufferArrival: 4_000, nextBufferSeconds: 0.1, sampleRate: 48_000), 1_440_000)
    }

    func testRestartWithoutEarlierBufferWritesNoPadding() throws {
        let (writer, _) = try makeWriter()
        writer.bridgeGapBeforeNextBuffer()
        writer.write(try buffer(frames: 480, sample: 0.5), arrivedAt: 100)
        XCTAssertEqual(writer.finish().frames, 480)
    }

    func testSinkReceivesIndependentCopies() async throws {
        let (writer, _) = try makeWriter()
        let (stream, sink) = AsyncStream.makeStream(of: CapturedAudio.self, bufferingPolicy: .bufferingNewest(8))
        writer.setSink(sink)

        let source = try buffer(frames: 480, sample: 0.25)
        writer.write(source)
        source.floatChannelData![0][0] = -1  // the audio system reusing its buffer
        writer.setSink(nil)
        writer.write(try buffer(frames: 480, sample: 0.25))
        sink.finish()

        var received: [AVAudioPCMBuffer] = []
        for await captured in stream { received.append(captured.buffer) }
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received.first?.frameLength, 480)
        XCTAssertEqual(received.first?.floatChannelData?[0][0], 0.25)
    }

    func testFullSinkDropsOldestBuffers() async throws {
        let (writer, _) = try makeWriter()
        let (stream, sink) = AsyncStream.makeStream(of: CapturedAudio.self, bufferingPolicy: .bufferingNewest(2))
        writer.setSink(sink)
        for value in [0.1, 0.2, 0.3] as [Float] {
            writer.write(try buffer(frames: 16, sample: value))
        }
        sink.finish()

        var firstSamples: [Float] = []
        for await captured in stream { firstSamples.append(captured.buffer.floatChannelData![0][0]) }
        XCTAssertEqual(firstSamples, [0.2, 0.3])
        XCTAssertEqual(writer.finish().frames, 48)
    }
}
