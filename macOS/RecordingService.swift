import Foundation
import AVFoundation
import OSLog
import Synchronization

/// Captures the microphone with an `AVAudioEngine` input tap into the crash-safe capture
/// format, at the input device's own rate (mono when it has more than two channels). The tap
/// gives buffer access, which feeds level metering and live captions.
///
/// The engine stops itself on `AVAudioEngineConfigurationChange` (default input switched,
/// headset plugged or unplugged). `restartIfInterrupted()` rebuilds it on the current default
/// input and keeps writing to the same file; the writer converts the new device's format and
/// fills the outage with silence so timestamps stay aligned with the system track.
@MainActor
final class RecordingService {
    private static let log = Logger(subsystem: "com.scty.tokdown", category: "Microphone")
    /// Restarts allowed per recording. Past this the track stays stopped and the existing
    /// "microphone stopped" warning shows, rather than looping on a failing device.
    nonisolated static let maxRestarts = 3

    private var engine: AVAudioEngine?
    private var writer: CaptureWriter?
    private var configurationChange: EngineConfigurationWatcher?
    private var restarts = 0

    nonisolated static func microphoneAccessGranted(for status: AVAuthorizationStatus) -> Bool? {
        switch status {
        case .authorized: return true
        case .denied, .restricted: return false
        case .notDetermined: return nil
        @unknown default: return false
        }
    }

    /// True when a stopped engine should be rebuilt: it was interrupted and the recording
    /// has restarts left.
    nonisolated static func shouldRestart(interrupted: Bool, restartsSoFar: Int) -> Bool {
        interrupted && restartsSoFar < maxRestarts
    }

    /// Channels of the microphone file. One or two are kept as they are; more are summed to
    /// mono by the writer, since speech needs one channel and a converter's downmix of a
    /// discrete multichannel layout yields silence.
    nonisolated static func fileChannels(forInput channels: AVAudioChannelCount) -> AVAudioChannelCount {
        channels <= 2 ? channels : 1
    }

    func requestMicrophonePermission() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if let resolved = Self.microphoneAccessGranted(for: status) { return resolved }

        return await AVCaptureDevice.requestAccess(for: .audio)
    }

    func startRecording(to url: URL) throws {
        stopRecording()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        let engine = AVAudioEngine()
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard Self.isUsable(format) else { throw RecordingError.couldNotStart }

        let channels = Self.fileChannels(forInput: format.channelCount)
        let file = try AVAudioFile(
            forWriting: url,
            settings: CaptureAudioFormat.settings(sampleRate: format.sampleRate, channels: channels),
            commonFormat: .pcmFormatFloat32,
            interleaved: channels == format.channelCount && format.isInterleaved
        )
        let writer = CaptureWriter(file: file)
        do {
            try run(engine, writingTo: writer)
        } catch {
            _ = writer.finish()
            SystemAudioService.removePartialCaptureFile(at: url)
            throw error
        }
        self.writer = writer
        restarts = 0
        Self.log.info("Microphone capture started: \(format.sampleRate, format: .fixed(precision: 0))Hz, \(format.channelCount)ch")
    }

    /// Installs the tap and starts `engine` on its current default input.
    private func run(_ engine: AVAudioEngine, writingTo writer: CaptureWriter) throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard Self.isUsable(format) else { throw RecordingError.couldNotStart }

        // The tap block runs on an AVAudioEngine thread, never main. It MUST be @Sendable:
        // defined inside this @MainActor method it would otherwise inherit MainActor
        // isolation and trap on its first buffer (the same SIGTRAP as the IO proc). It
        // captures only the Sendable writer, which may convert on this thread: it is not
        // Core Audio's real-time IO thread.
        let tap: @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void = { [writer] buffer, _ in
            writer.write(buffer)
        }
        input.installTap(onBus: 0, bufferSize: 4_096, format: format, block: tap)
        let watcher = EngineConfigurationWatcher(engine: engine)

        do {
            engine.prepare()
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            watcher.remove()
            Self.log.error("Microphone engine failed to start: \(error.localizedDescription, privacy: .public)")
            throw RecordingError.couldNotStart
        }
        self.engine = engine
        configurationChange = watcher
    }

    /// Called on the coordinator's timer. Rebuilds a stopped engine on the current default
    /// input, writing on into the same file. Returns the new input's name when it restarted.
    func restartIfInterrupted() -> String? {
        guard let writer,
              Self.shouldRestart(interrupted: !isRunning, restartsSoFar: restarts) else { return nil }
        restarts += 1
        tearDownEngine()
        writer.bridgeGapBeforeNextBuffer()
        do {
            try run(AVAudioEngine(), writingTo: writer)
        } catch {
            Self.log.error("Microphone restart \(self.restarts) failed")
            return nil
        }
        let name = AVCaptureDevice.default(for: .audio)?.localizedName ?? "the default input"
        Self.log.notice("Microphone restarted (\(self.restarts)/\(Self.maxRestarts))")
        return name
    }

    /// Processing format of the active capture writer, or nil when idle.
    var captureFormat: AVAudioFormat? { writer?.format }

    /// Fans captured buffers out for live captions, or stops when nil. No effect when idle.
    /// The sink lives on the writer, so it survives an engine restart.
    func setLiveSink(_ sink: LiveAudioSink?) {
        writer?.setSink(sink)
    }

    /// Live microphone state for health warnings. Nil when no recording was started.
    func captureSnapshot() -> MicrophoneCaptureSnapshot? {
        guard let snapshot = writer?.snapshot() else { return nil }
        return MicrophoneCaptureSnapshot(
            frames: snapshot.frames,
            heardAudio: snapshot.heardAudio,
            writeError: snapshot.writeError?.localizedDescription,
            isRunning: isRunning
        )
    }

    /// Stops capture and closes the file. The result says whether the track ran to the end,
    /// so the coordinator can warn that it is incomplete.
    @discardableResult
    func stopRecording() -> MicrophoneCaptureSnapshot? {
        guard let writer else { return nil }
        let wasRunning = isRunning
        tearDownEngine()
        let snapshot = writer.finish()
        Self.log.info("Microphone capture stopped: \(snapshot.frames) frames, audible=\(snapshot.heardAudio), restarts=\(self.restarts)")
        self.writer = nil
        return MicrophoneCaptureSnapshot(
            frames: snapshot.frames,
            heardAudio: snapshot.heardAudio,
            writeError: snapshot.writeError?.localizedDescription,
            isRunning: wasRunning
        )
    }

    private var isRunning: Bool {
        (engine?.isRunning ?? false) && !(configurationChange?.changed ?? false)
    }

    private func tearDownEngine() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        configurationChange?.remove()
        engine = nil
        configurationChange = nil
    }

    private static func isUsable(_ format: AVAudioFormat) -> Bool {
        format.sampleRate > 0 && format.channelCount > 0 && format.commonFormat == .pcmFormatFloat32
    }
}

struct MicrophoneCaptureSnapshot: Equatable, Sendable {
    let frames: Int64
    /// True once any sample rose above -50 dBFS.
    let heardAudio: Bool
    let writeError: String?
    /// False while the engine is stopped: its input configuration changed and it has not
    /// been restarted yet, a restart failed, or the restart limit was reached.
    let isRunning: Bool
}

/// Flags `AVAudioEngineConfigurationChange`: the engine stops itself when its input or
/// output hardware changes. The observer block is `@Sendable` and runs on the posting
/// thread; it only sets an atomic flag, which the coordinator polls on its timer.
private final class EngineConfigurationWatcher {
    private final class Flag: Sendable {
        let value = Atomic<Bool>(false)
    }

    private static let log = Logger(subsystem: "com.scty.tokdown", category: "Microphone")
    private let flag = Flag()
    private var observer: NSObjectProtocol?

    init(engine: AVAudioEngine) {
        let flag = self.flag
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { @Sendable _ in
            flag.value.store(true, ordering: .relaxed)
            Self.log.notice("Microphone engine configuration changed; capture stopped until restart")
        }
    }

    deinit {
        remove()
    }

    var changed: Bool { flag.value.load(ordering: .relaxed) }

    func remove() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }
}

enum RecordingError: LocalizedError {
    case couldNotStart

    var errorDescription: String? {
        "Could not start recorder."
    }
}
