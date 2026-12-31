import AVFoundation
import Foundation
import Testing
@testable import TokDown

/// A process that dies mid-recording never closes its audio file. Copying a file while its
/// writer is still open reproduces that on-disk state with the real capture settings.
struct InterruptedCaptureTests {
    @Test
    func unclosedCaptureStaysReadable() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let writer = try makeWriter(at: folder.appendingPathComponent("live.caf"))
        try writeTone(to: writer, seconds: 5)
        let interrupted = try snapshot(of: writer, in: folder, named: "interrupted.caf")

        let file = try AVAudioFile(forReading: interrupted)
        let seconds = Double(file.length) / file.fileFormat.sampleRate
        #expect(seconds > 4)
        #expect(SessionFiles(folder: folder).hasAudio(at: interrupted))
    }

    /// Meeting Audio transcribes each track on its own, so each unclosed track must report
    /// its real duration: an overlong one (as ADTS did) skews every timestamp after it.
    @Test
    func unclosedTracksKeepTheirDuration() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let systemWriter = try makeWriter(at: folder.appendingPathComponent("system-live.caf"))
        let microphoneWriter = try makeWriter(
            at: folder.appendingPathComponent("microphone-live.caf"),
            sampleRate: 44_100,
            channels: 1
        )
        try writeTone(to: systemWriter, seconds: 5)
        try writeTone(to: microphoneWriter, seconds: 5)

        for track in [
            try snapshot(of: systemWriter, in: folder, named: "primary.caf"),
            try snapshot(of: microphoneWriter, in: folder, named: "microphone.caf")
        ] {
            let file = try AVAudioFile(forReading: track)
            let seconds = Double(file.length) / file.fileFormat.sampleRate
            #expect(seconds > 4)
            #expect(seconds <= 5.01)
        }
    }

    /// The microphone track goes through `CaptureWriter` from the engine tap. Buffers it has
    /// written must survive a process that never calls `finish()`.
    @Test
    func unclosedMicrophoneWriterStaysReadable() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let file = try makeWriter(at: folder.appendingPathComponent("microphone-live.caf"), sampleRate: 48_000, channels: 1)
        let writer = CaptureWriter(file: file)
        let format = file.processingFormat
        for _ in 0..<30 {
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
            buffer.frameLength = 4_800
            let samples = try #require(buffer.floatChannelData?[0])
            for frame in 0..<4_800 { samples[frame] = sin(Float(frame) * 0.05) * 0.4 }
            writer.write(buffer)
        }

        let state = writer.snapshot()
        #expect(state.frames == 144_000)
        #expect(state.heardAudio)
        #expect(state.writeError == nil)

        let interrupted = try snapshot(of: file, in: folder, named: "microphone.caf")
        let reread = try AVAudioFile(forReading: interrupted)
        let seconds = Double(reread.length) / reread.fileFormat.sampleRate
        #expect(seconds > 2.5)
        #expect(seconds <= 3.01)
        withExtendedLifetime(writer) {}
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokDownInterruptedCapture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func makeWriter(
        at url: URL,
        sampleRate: Double = 48_000,
        channels: AVAudioChannelCount = 2
    ) throws -> AVAudioFile {
        try AVAudioFile(
            forWriting: url,
            settings: CaptureAudioFormat.settings(sampleRate: sampleRate, channels: channels),
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
    }

    private func writeTone(to file: AVAudioFile, seconds: Int) throws {
        let frames = AVAudioFrameCount(file.processingFormat.sampleRate / 10)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
        buffer.frameLength = frames
        var phase: Float = 0
        for _ in 0..<(seconds * 10) {
            for channel in 0..<Int(file.processingFormat.channelCount) {
                let samples = try #require(buffer.floatChannelData?[channel])
                var channelPhase = phase
                for frame in 0..<Int(frames) {
                    samples[frame] = sin(channelPhase) * 0.5
                    channelPhase += 0.05
                }
            }
            phase += 0.05 * Float(frames)
            try file.write(from: buffer)
        }
    }

    /// `withExtendedLifetime` keeps the writer open across the copy, so nothing finalizes it.
    private func snapshot(of writer: AVAudioFile, in folder: URL, named name: String) throws -> URL {
        let copy = folder.appendingPathComponent(name)
        try withExtendedLifetime(writer) {
            try FileManager.default.copyItem(at: writer.url, to: copy)
        }
        return copy
    }
}
