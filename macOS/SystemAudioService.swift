import Foundation
import AVFoundation
import CoreAudio
import OSLog
import Synchronization

/// Captures system audio via a Core Audio process tap (macOS 14.4+).
///
/// Why a process tap and not ScreenCaptureKit: SCK has no display-independent audio
/// path — its audio rides a display-bound `SCStream`, so closing the lid (built-in
/// display off, no external monitor) starved the tap and produced silent captures
/// (the "(No transcript)" incident). A process tap anchors to the default *output
/// device*, which survives lid-close, sleep, and screen lock. Audio routing keeps
/// working in clamshell mode; only the display goes away.
@MainActor
final class SystemAudioService {
    private static let log = Logger(subsystem: "com.scty.tokdown", category: "SystemAudio")

    private var tapID: AudioObjectID = 0
    private var aggregateID: AudioObjectID = 0
    private var ioProcID: AudioDeviceIOProcID?
    private var writer: CaptureWriter?
    private var outputURL: URL?
    private var outputChange: OutputChangeListener?

    private(set) var isRecording = false

    func startCapture(to url: URL) async throws {
        if isRecording { try? await stopCapture() }
        let outputDevice = try defaultOutputDevice()
        let outputUID = try deviceUID(outputDevice)

        // 1. Create the tap: mono mixdown of all system audio (global), excluding nothing.
        //    TokDown plays no audio while recording, so a global tap needs no self-exclusion.
        //    Speech transcription is mono-only, so mono halves disk, I/O, and caption copies.
        let tapDescription = CATapDescription(monoGlobalTapButExcludeProcesses: [])
        tapDescription.name = "TokDown"
        tapDescription.uuid = UUID()
        tapDescription.muteBehavior = .unmuted
        tapDescription.isPrivate = true

        var newTapID: AudioObjectID = 0
        let tapStatus = AudioHardwareCreateProcessTap(tapDescription, &newTapID)
        guard tapStatus == noErr, newTapID != 0 else {
            throw SystemAudioError.tapCreationFailed(tapStatus)
        }

        // 2. Read the tap's stream format (float32 mixdown).
        let tapFormat: AVAudioFormat
        do {
            tapFormat = try Self.tapStreamFormat(newTapID)
        } catch {
            AudioHardwareDestroyProcessTap(newTapID)
            throw error
        }

        // 3. Wrap the tap in a private aggregate device anchored to the current output device.
        var newAggregateID: AudioObjectID = 0
        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "TokDown Tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: outputUID]
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: tapDescription.uuid.uuidString
                ]
            ]
        ]

        let aggregateStatus = AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &newAggregateID)
        guard aggregateStatus == noErr, newAggregateID != 0 else {
            AudioHardwareDestroyProcessTap(newTapID)
            throw SystemAudioError.aggregateCreationFailed(aggregateStatus)
        }

        // 4. Open the output file in the tap's processing format. The IO proc delivers at the
        //    aggregate's rate; if that differs from the tap's, the file must follow the
        //    aggregate or the audio plays back at the wrong speed.
        var sampleRate = tapFormat.sampleRate
        if let aggregateRate = Self.nominalSampleRate(newAggregateID), aggregateRate != sampleRate {
            Self.log.notice("Aggregate rate \(aggregateRate, format: .fixed(precision: 0))Hz differs from tap rate \(sampleRate, format: .fixed(precision: 0))Hz; writing at aggregate rate")
            sampleRate = aggregateRate
        }
        let file: AVAudioFile
        do {
            file = try AVAudioFile(
                forWriting: url,
                settings: CaptureAudioFormat.settings(
                    sampleRate: sampleRate,
                    channels: tapFormat.channelCount
                ),
                commonFormat: .pcmFormatFloat32,
                interleaved: tapFormat.isInterleaved
            )
        } catch {
            AudioHardwareDestroyAggregateDevice(newAggregateID)
            AudioHardwareDestroyProcessTap(newTapID)
            throw SystemAudioError.writeFailed(error)
        }

        let tapWriter = CaptureWriter(file: file)

        // 5. Install the IO proc. The block runs on a Core Audio real-time thread;
        //    CaptureWriter serializes file access, level metering, and live-caption fan-out.
        //    The block MUST be @Sendable: it is defined inside this @MainActor method,
        //    so without it Swift 6 infers MainActor isolation and emits an executor
        //    assertion at the block's entry. Core Audio calls the block on its own RT
        //    thread, the assertion fails, and the app traps (SIGTRAP) on first buffer.
        let ingest: @convention(block) @Sendable (
            UnsafePointer<AudioTimeStamp>,
            UnsafePointer<AudioBufferList>,
            UnsafePointer<AudioTimeStamp>,
            UnsafeMutablePointer<AudioBufferList>,
            UnsafePointer<AudioTimeStamp>
        ) -> Void = { [tapWriter] _, inInputData, _, _, _ in
            tapWriter.ingest(inInputData)
        }
        var newProcID: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcIDWithBlock(&newProcID, newAggregateID, nil, ingest)
        guard procStatus == noErr, let procID = newProcID else {
            AudioHardwareDestroyAggregateDevice(newAggregateID)
            AudioHardwareDestroyProcessTap(newTapID)
            Self.removePartialCaptureFile(at: url)
            throw SystemAudioError.aggregateCreationFailed(procStatus)
        }

        let startStatus = AudioDeviceStart(newAggregateID, procID)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(newAggregateID, procID)
            AudioHardwareDestroyAggregateDevice(newAggregateID)
            AudioHardwareDestroyProcessTap(newTapID)
            Self.removePartialCaptureFile(at: url)
            throw SystemAudioError.aggregateCreationFailed(startStatus)
        }

        tapID = newTapID
        aggregateID = newAggregateID
        ioProcID = procID
        writer = tapWriter
        outputURL = url
        outputChange = OutputChangeListener()
        isRecording = true
        Self.log.info("System audio capture started: \(sampleRate, format: .fixed(precision: 0))Hz, \(tapFormat.channelCount)ch, interleaved=\(tapFormat.isInterleaved)")
    }

    func stopCapture() async throws {
        guard isRecording else { return }

        if aggregateID != 0, let ioProcID {
            AudioDeviceStop(aggregateID, ioProcID)
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
        }
        if aggregateID != 0 {
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != 0 {
            AudioHardwareDestroyProcessTap(tapID)
        }

        let url = outputURL
        let snapshot = writer?.finish()
        outputChange?.remove()
        outputChange = nil

        ioProcID = nil
        aggregateID = 0
        tapID = 0
        writer = nil
        outputURL = nil
        isRecording = false

        let frames = snapshot?.frames ?? 0
        Self.log.info("System audio capture stopped: \(frames) frames written, audible=\(snapshot?.heardAudio ?? false)")
        if let dropped = snapshot?.droppedBuffers, dropped > 0 {
            Self.log.error("System audio dropped \(dropped) buffers that did not match the capture format")
        }

        if let writeError = snapshot?.writeError {
            throw SystemAudioError.writeFailed(writeError)
        }
        guard frames > 0 else {
            if let url { Self.removePartialCaptureFile(at: url) }
            throw SystemAudioError.noAudioCaptured
        }
    }

    /// Processing format of the active capture writer, or nil when idle.
    var captureFormat: AVAudioFormat? { writer?.format }

    /// Fans captured buffers out for live captions, or stops when nil. No effect when idle.
    func setLiveSink(_ sink: LiveAudioSink?) {
        writer?.setSink(sink)
    }

    /// Live capture state, polled each second by the coordinator for health warnings.
    /// Nil when not recording.
    func captureSnapshot() -> SystemCaptureSnapshot? {
        guard let snapshot = writer?.snapshot() else { return nil }
        return SystemCaptureSnapshot(
            frames: snapshot.frames,
            heardAudio: snapshot.heardAudio,
            writeError: snapshot.writeError?.localizedDescription,
            droppedBuffers: snapshot.droppedBuffers,
            outputDeviceChanged: outputChange?.changed ?? false
        )
    }

    // MARK: - Core Audio helpers

    private func defaultOutputDevice() throws -> AudioObjectID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID: AudioObjectID = 0
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
        )
        guard status == noErr, deviceID != 0 else {
            throw SystemAudioError.deviceUnavailable
        }
        return deviceID
    }

    private func deviceUID(_ device: AudioObjectID) throws -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        // kAudioDevicePropertyDeviceUID returns a +1-retained CFStringRef. Read it as an
        // Unmanaged value (pointer-sized, no object-reference aliasing) and take ownership.
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid)
        guard status == noErr, let uid else {
            throw SystemAudioError.deviceUnavailable
        }
        return uid.takeRetainedValue() as String
    }

    private static func nominalSampleRate(_ device: AudioObjectID) -> Double? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate)
        return status == noErr && rate > 0 ? rate : nil
    }

    private static func tapStreamFormat(_ tap: AudioObjectID) throws -> AVAudioFormat {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &asbd)
        guard status == noErr, let format = AVAudioFormat(streamDescription: &asbd) else {
            throw SystemAudioError.tapCreationFailed(status)
        }
        return format
    }

    nonisolated static func removePartialCaptureFile(at url: URL, fileManager: FileManager = .default) {
        guard fileManager.fileExists(atPath: url.path) else { return }
        try? fileManager.removeItem(at: url)
    }
}

struct SystemCaptureSnapshot: Equatable, Sendable {
    let frames: Int64
    let heardAudio: Bool
    let writeError: String?
    let droppedBuffers: Int
    let outputDeviceChanged: Bool
}

/// Flags a change of the default output device. The aggregate stays bound to the device
/// it was built on, so audio played on a new device is not captured.
/// The listener block is `@Sendable` and runs on a private queue: it only sets an atomic
/// flag, which the coordinator polls on its timer. No main-actor hop from the callback.
private final class OutputChangeListener: Sendable {
    private final class Flag: Sendable {
        let value = Atomic<Bool>(false)
    }

    private static let log = Logger(subsystem: "com.scty.tokdown", category: "SystemAudio")
    private let flag: Flag
    private let queue = DispatchQueue(label: "com.scty.tokdown.output-change")
    /// Kept as the exact block object registered: removal matches by block identity.
    private let block: @convention(block) @Sendable (UInt32, UnsafePointer<AudioObjectPropertyAddress>) -> Void
    private let isRegistered: Bool
    private let removed = Atomic<Bool>(false)

    private static var address: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    init() {
        let flag = Flag()
        self.flag = flag
        self.block = { _, _ in flag.value.store(true, ordering: .relaxed) }
        var address = Self.address
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, queue, block
        )
        isRegistered = status == noErr
        if !isRegistered {
            Self.log.error("Could not watch the default output device (\(status))")
        }
    }

    deinit {
        remove()
    }

    var changed: Bool { flag.value.load(ordering: .relaxed) }

    func remove() {
        guard isRegistered, !removed.exchange(true, ordering: .relaxed) else { return }
        var address = Self.address
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, queue, block
        )
    }
}

enum SystemAudioError: LocalizedError {
    case deviceUnavailable
    case tapCreationFailed(OSStatus)
    case aggregateCreationFailed(OSStatus)
    case noAudioCaptured
    case writeFailed(Error?)

    var errorDescription: String? {
        switch self {
        case .deviceUnavailable:
            return "No audio output device available to capture."
        case .tapCreationFailed(let status):
            return "Could not create system audio tap (\(status)). Grant audio recording permission in System Settings ▸ Privacy & Security."
        case .aggregateCreationFailed(let status):
            return "Could not start system audio capture (\(status))."
        case .noAudioCaptured:
            return "No system audio was captured."
        case .writeFailed(let underlying):
            if let msg = underlying?.localizedDescription {
                return "Audio write failed: \(msg)"
            }
            return "Audio write failed."
        }
    }
}
