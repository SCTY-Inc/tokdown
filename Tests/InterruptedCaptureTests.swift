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

    @Test
    func unclosedTracksStillMix() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let systemWriter = try makeWriter(at: folder.appendingPathComponent("system-live.caf"))
        let microphoneWriter = try makeWriter(at: folder.appendingPathComponent("microphone-live.caf"))
        try writeTone(to: systemWriter, seconds: 5)
        try writeTone(to: microphoneWriter, seconds: 5)

        let mixed = try await AudioMixingService().mix(
            systemAudioURL: try snapshot(of: systemWriter, in: folder, named: "system.caf"),
            microphoneURL: try snapshot(of: microphoneWriter, in: folder, named: "microphone.caf"),
            outputURL: folder.appendingPathComponent("mixed.m4a")
        )

        let file = try AVAudioFile(forReading: mixed)
        #expect(Double(file.length) / file.fileFormat.sampleRate > 4)
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokDownInterruptedCapture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func makeWriter(at url: URL) throws -> AVAudioFile {
        try AVAudioFile(
            forWriting: url,
            settings: CaptureAudioFormat.settings(sampleRate: 48_000, channels: 2),
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
    }

    private func writeTone(to file: AVAudioFile, seconds: Int) throws {
        let frames: AVAudioFrameCount = 4_800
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
