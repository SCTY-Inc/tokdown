import XCTest
import AVFoundation
@testable import TokDown

final class SystemAudioServiceTests: XCTestCase {
    func testNoAudioCapturedErrorDescriptionIsClear() {
        XCTAssertEqual(
            SystemAudioError.noAudioCaptured.localizedDescription,
            "No system audio was captured."
        )
    }

    func testRemovePartialCaptureFileDeletesExistingFile() throws {
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let audioURL = tempDirectory.appendingPathComponent("partial.m4a")
        try Data("partial".utf8).write(to: audioURL)

        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))

        SystemAudioService.removePartialCaptureFile(at: audioURL)

        XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path))
    }

    func testRemovePartialCaptureFileIgnoresMissingFile() {
        let audioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("missing.m4a")

        XCTAssertNoThrow(SystemAudioService.removePartialCaptureFile(at: audioURL))
    }
}

/// Feeds `CaptureWriter` real buffer lists and a real CAF file, as the IO proc would.
final class CaptureWriterBufferListTests: XCTestCase {
    private func makeWriter(interleaved: Bool) throws -> (CaptureWriter, URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).caf")
        let file = try AVAudioFile(
            forWriting: url,
            settings: CaptureAudioFormat.settings(sampleRate: 48_000, channels: 2),
            commonFormat: .pcmFormatFloat32,
            interleaved: interleaved
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return (CaptureWriter(file: file), url)
    }

    /// Builds a buffer list of `count` buffers, each `channels` wide and `frames` long.
    private func withBufferList(
        count: Int, channels: UInt32, frames: Int, sample: Float = 0.25,
        _ body: (UnsafePointer<AudioBufferList>) -> Void
    ) {
        let list = AudioBufferList.allocate(maximumBuffers: count)
        defer {
            for buffer in list { buffer.mData?.deallocate() }
            free(list.unsafeMutablePointer)
        }
        for index in 0..<count {
            let samples = frames * Int(channels)
            let data = UnsafeMutablePointer<Float>.allocate(capacity: samples)
            data.initialize(repeating: sample, count: samples)
            list[index] = AudioBuffer(
                mNumberChannels: channels,
                mDataByteSize: UInt32(samples * MemoryLayout<Float>.size),
                mData: UnsafeMutableRawPointer(data)
            )
        }
        body(list.unsafePointer)
    }

    func testMatchingInterleavedBuffersAreWritten() throws {
        let (writer, url) = try makeWriter(interleaved: true)
        withBufferList(count: 1, channels: 2, frames: 480) { writer.ingest($0) }
        let result = writer.finish()

        XCTAssertEqual(result.frames, 480)
        XCTAssertEqual(result.droppedBuffers, 0)
        XCTAssertTrue(result.heardAudio)
        XCTAssertEqual(try AVAudioFile(forReading: url).length, 480)
    }

    func testMismatchedBuffersAreDroppedNotWritten() throws {
        let (writer, url) = try makeWriter(interleaved: true)
        // Non-interleaved layout delivered to an interleaved writer.
        withBufferList(count: 2, channels: 1, frames: 480) { writer.ingest($0) }
        // Byte size that is not a whole number of stereo frames.
        withBufferList(count: 1, channels: 2, frames: 480) { list in
            let mutable = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
            mutable[0].mDataByteSize -= 4
            writer.ingest(list)
        }
        let result = writer.finish()

        XCTAssertEqual(result.frames, 0)
        XCTAssertEqual(result.droppedBuffers, 2)
        XCTAssertEqual(try AVAudioFile(forReading: url).length, 0)
    }

    func testMatchingNonInterleavedBuffersAreWritten() throws {
        let (writer, _) = try makeWriter(interleaved: false)
        withBufferList(count: 2, channels: 1, frames: 256) { writer.ingest($0) }
        XCTAssertEqual(writer.finish().frames, 256)
    }
}
