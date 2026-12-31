import AVFoundation
import Foundation

/// A captured buffer handed from an audio thread to a live transcriber.
/// `@unchecked Sendable`: `AVAudioPCMBuffer` is not Sendable. The writer deep-copies each
/// buffer before wrapping it and never touches the copy again, so ownership moves to the
/// single consumer of the stream.
struct CapturedAudio: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
}

/// Where a capture writer fans buffers out for live captions. Created with
/// `.bufferingNewest`, so `yield` never blocks the audio thread and old buffers drop under load.
typealias LiveAudioSink = AsyncStream<CapturedAudio>.Continuation

/// Point-in-time state of one capture file.
struct CaptureWriterSnapshot {
    let heardAudio: Bool
    let frames: Int64
    let droppedBuffers: Int
    let writeError: Error?
}

/// Writes captured audio to a crash-safe file, tracks level and frame count, and optionally
/// fans each buffer out to a live-caption sink. Used by both tracks: the system tap's Core
/// Audio IO proc (`ingest(_:)`, real-time thread, exact format only) and the microphone engine
/// tap (`write(_:)`, an AVAudioEngine thread, converts any other format).
/// `@unchecked Sendable`: callers are off the main actor; all mutable state is guarded by `lock`.
final class CaptureWriter: @unchecked Sendable {
    /// -50 dBFS. Above this the capture carries real signal, not the digital-silence/noise
    /// floor of a dead capture path or muted input.
    static let audibleAmplitude: Float = 0.003_162
    /// Longest silence written to bridge a capture interruption. Anything longer (sleep, a
    /// stuck device) is not a gap the timeline can meaningfully keep.
    static let maxGapSeconds: TimeInterval = 30

    private let file: AVAudioFile
    let format: AVAudioFormat
    private let lock = NSLock()
    private var heardAudio = false
    private var frames: Int64 = 0
    private var droppedBuffers = 0
    private var writeError: Error?
    private var sink: LiveAudioSink?
    private var converter: AVAudioConverter?
    /// Uptime when the last written buffer arrived, and whether the next one follows an
    /// interruption whose wall-clock gap must be filled with silence.
    private var lastBufferTime: TimeInterval?
    private var bridgeNextGap = false
    private var isFinished = false

    init(file: AVAudioFile) {
        self.file = file
        self.format = file.processingFormat
    }

    /// Starts or stops fanning buffers out for live captions. Safe from any thread.
    func setSink(_ newSink: LiveAudioSink?) {
        lock.lock()
        sink = newSink
        lock.unlock()
    }

    /// The capture source restarted: before the next buffer, write silence for the time
    /// nothing arrived, so this track's timestamps stay aligned with the other track.
    func bridgeGapBeforeNextBuffer() {
        lock.lock()
        bridgeNextGap = true
        lock.unlock()
    }

    /// System tap path. The PCM buffer aliases the callback's `AudioBufferList` and is
    /// written synchronously inside the callback, so its backing memory stays valid. Never
    /// converts: this runs on Core Audio's real-time IO thread.
    func ingest(_ bufferList: UnsafePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferList))
        guard Self.matches(buffers, format: format),
              let pcm = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: bufferList) else {
            countDropped()
            return
        }
        write(pcm)
    }

    /// Writes one buffer. A buffer in another format (the microphone after a device switch,
    /// or a >2-channel input) goes through an `AVAudioConverter` created lazily per input
    /// format. That allocates and resamples on the caller's thread, which is acceptable on
    /// the AVAudioEngine tap thread but never reached from `ingest(_:)`, whose buffers always
    /// match. A buffer that cannot be converted is dropped and counted.
    func write(_ buffer: AVAudioPCMBuffer, arrivedAt now: TimeInterval = CaptureWriter.uptime()) {
        lock.lock()
        guard !isFinished else {
            lock.unlock()
            return
        }
        let output: AVAudioPCMBuffer?
        if Self.sameLayout(buffer.format, format) {
            output = buffer
        } else {
            output = convertLocked(buffer)
        }
        guard let output else {
            droppedBuffers += 1
            lock.unlock()
            return
        }
        if bridgeNextGap, let lastBufferTime {
            let bufferSeconds = Double(buffer.frameLength) / buffer.format.sampleRate
            writeSilenceLocked(frames: Self.gapFrames(
                lastBufferArrival: lastBufferTime,
                nextBufferArrival: now,
                nextBufferSeconds: bufferSeconds,
                sampleRate: format.sampleRate
            ))
        }
        bridgeNextGap = false
        lastBufferTime = now
        writeLocked(output)
        if !heardAudio, Self.peak(of: output) > Self.audibleAmplitude { heardAudio = true }
        let sink = self.sink
        lock.unlock()

        // Live-caption fan-out: one copy and a non-blocking yield. On the system tap this runs
        // on Core Audio's real-time thread, where allocating is not free; one buffer-sized
        // allocation per callback is the accepted cost of captions. The stream's
        // bufferingNewest policy drops old buffers rather than ever blocking this thread.
        if let sink, let copy = output.deepCopy() {
            sink.yield(CapturedAudio(buffer: copy))
        }
    }

    /// Seconds since boot, not counting sleep. A plain C call, safe on a real-time thread.
    static func uptime() -> TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000
    }

    /// Frames of silence that put the first buffer after an interruption where it belongs in
    /// time: from the last buffer's arrival to the start of the audio the next one carries.
    /// Clamped to `0...maxGapSeconds`.
    static func gapFrames(
        lastBufferArrival: TimeInterval,
        nextBufferArrival: TimeInterval,
        nextBufferSeconds: TimeInterval,
        sampleRate: Double
    ) -> AVAudioFramePosition {
        let gap = (nextBufferArrival - nextBufferSeconds) - lastBufferArrival
        let clamped = min(max(gap, 0), maxGapSeconds)
        return AVAudioFramePosition((clamped * sampleRate).rounded())
    }

    private func writeLocked(_ buffer: AVAudioPCMBuffer) {
        guard writeError == nil else { return }
        do {
            try file.write(from: buffer)
            frames += Int64(buffer.frameLength)
        } catch {
            writeError = error
        }
    }

    private func writeSilenceLocked(frames total: AVAudioFramePosition) {
        guard total > 0 else { return }
        let chunk = AVAudioFrameCount(min(total, AVAudioFramePosition(format.sampleRate)))
        guard let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { return }
        // Fresh PCM buffers are zero-filled.
        var remaining = total
        while remaining > 0, writeError == nil {
            silence.frameLength = AVAudioFrameCount(min(remaining, AVAudioFramePosition(chunk)))
            writeLocked(silence)
            remaining -= AVAudioFramePosition(silence.frameLength)
        }
    }

    /// Converts to the file's processing format, reusing one converter per input format
    /// (sample-rate conversion keeps state between buffers). More than two channels are
    /// summed to mono first: a converter's downmix of a discrete multichannel layout
    /// yields silence.
    private func convertLocked(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let source = buffer.format.channelCount > 2 ? buffer.summedToMono() : buffer else { return nil }
        if Self.sameLayout(source.format, format) { return source }
        if converter.map({ !Self.sameLayout($0.inputFormat, source.format) }) ?? true {
            converter = AVAudioConverter(from: source.format, to: format)
            converter?.downmix = true
        }
        guard let converter else { return nil }
        return converter.convertStreaming(source)
    }

    /// True when the buffer list has the layout of `format` (Float32): one buffer carrying
    /// every channel when interleaved, one mono buffer per channel otherwise, with data
    /// sized to whole, equal frame counts. Anything else would be written as garbage.
    static func matches(_ buffers: UnsafeMutableAudioBufferListPointer, format: AVAudioFormat) -> Bool {
        let channels = Int(format.channelCount)
        let expectedBuffers = format.isInterleaved ? 1 : channels
        let channelsPerBuffer = format.isInterleaved ? channels : 1
        let bytesPerFrame = channelsPerBuffer * MemoryLayout<Float>.size
        guard buffers.count == expectedBuffers, let firstSize = buffers.first?.mDataByteSize else { return false }
        return buffers.allSatisfy { buffer in
            buffer.mData != nil
                && Int(buffer.mNumberChannels) == channelsPerBuffer
                && buffer.mDataByteSize == firstSize
                && Int(buffer.mDataByteSize) % bytesPerFrame == 0
        }
    }

    static func sameLayout(_ a: AVAudioFormat, _ b: AVAudioFormat) -> Bool {
        a.commonFormat == b.commonFormat
            && a.sampleRate == b.sampleRate
            && a.channelCount == b.channelCount
            && a.isInterleaved == b.isInterleaved
    }

    /// Largest absolute Float32 sample in the buffer, all channels.
    static func peak(of buffer: AVAudioPCMBuffer) -> Float {
        guard buffer.format.commonFormat == .pcmFormatFloat32 else { return 0 }
        let samplesPerBuffer = Int(buffer.frameLength)
            * (buffer.format.isInterleaved ? Int(buffer.format.channelCount) : 1)
        var peak: Float = 0
        for audioBuffer in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
            guard let data = audioBuffer.mData else { continue }
            let samples = data.assumingMemoryBound(to: Float.self)
            let count = min(samplesPerBuffer, Int(audioBuffer.mDataByteSize) / MemoryLayout<Float>.size)
            var i = 0
            while i < count {
                let amplitude = abs(samples[i])
                if amplitude > peak { peak = amplitude }
                i += 1
            }
        }
        return peak
    }

    func snapshot() -> CaptureWriterSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return CaptureWriterSnapshot(
            heardAudio: heardAudio,
            frames: frames,
            droppedBuffers: droppedBuffers,
            writeError: writeError
        )
    }

    /// Closes the file so it is complete before the caller reads it. Late writes from an
    /// in-flight audio callback are ignored once finished.
    func finish() -> CaptureWriterSnapshot {
        lock.lock()
        isFinished = true
        sink = nil
        file.close()
        let result = CaptureWriterSnapshot(
            heardAudio: heardAudio,
            frames: frames,
            droppedBuffers: droppedBuffers,
            writeError: writeError
        )
        lock.unlock()
        return result
    }

    private func countDropped() {
        lock.lock()
        droppedBuffers += 1
        lock.unlock()
    }
}

extension AVAudioConverter {
    /// Converts one buffer of a continuous stream. Feeds the input once and reports no more
    /// data for now, so resampler state carries over to the next call on this converter.
    func convertStreaming(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let ratio = outputFormat.sampleRate / inputFormat.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            return nil
        }
        var supplied = false
        var error: NSError?
        let status = convert(to: output, error: &error) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, error == nil, output.frameLength > 0 else { return nil }
        return output
    }
}

extension AVAudioPCMBuffer {
    /// Float32 mono sum of every channel, clamped to full scale. Summing, not averaging,
    /// keeps a single live input of a multichannel interface at its own level.
    func summedToMono() -> AVAudioPCMBuffer? {
        guard format.commonFormat == .pcmFormatFloat32,
              let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1, interleaved: false),
              let output = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: max(frameLength, 1)),
              let destination = output.floatChannelData?[0] else { return nil }
        let channelCount = Int(format.channelCount)
        output.frameLength = frameLength
        if format.isInterleaved {
            guard let data = audioBufferList.pointee.mBuffers.mData else { return nil }
            let samples = data.assumingMemoryBound(to: Float.self)
            for frame in 0..<Int(frameLength) {
                var sum: Float = 0
                let base = frame * channelCount
                for channel in 0..<channelCount { sum += samples[base + channel] }
                destination[frame] = min(max(sum, -1), 1)
            }
        } else {
            guard let channels = floatChannelData else { return nil }
            for frame in 0..<Int(frameLength) {
                var sum: Float = 0
                for channel in 0..<channelCount { sum += channels[channel][frame] }
                destination[frame] = min(max(sum, -1), 1)
            }
        }
        return output
    }

    /// An independent copy of the valid frames. Needed because capture buffers alias memory
    /// the audio system reuses as soon as the callback returns.
    func deepCopy() -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: max(frameLength, 1)) else {
            return nil
        }
        copy.frameLength = frameLength
        let source = UnsafeMutableAudioBufferListPointer(mutableAudioBufferList)
        let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        guard source.count == destination.count else { return nil }
        for index in 0..<source.count {
            guard let from = source[index].mData, let to = destination[index].mData else { continue }
            let bytes = min(Int(source[index].mDataByteSize), Int(destination[index].mDataByteSize))
            to.copyMemory(from: from, byteCount: bytes)
            destination[index].mDataByteSize = UInt32(bytes)
        }
        return copy
    }
}
