import XCTest
import AVFoundation
@testable import TokDown

/// Retention against real session folders: what survives is decided by bytes on disk.
final class SessionRetentionTests: XCTestCase {
    private var sessions: URL!
    private var saveFolder: URL!
    private var service: StorageService!

    override func setUpWithError() throws {
        sessions = try makeTempFolder()
        saveFolder = try makeTempFolder()
        service = StorageService(sessionsDirectory: sessions)
    }

    /// Regression: an unreadable track counted as "no audio", so 0 == 0 kept tracks
    /// deleted the folder with it.
    func testUnreadableButNonEmptyTrackIsKept() throws {
        let (_, files) = try makeSession()
        try Data("not a valid caf".utf8).write(to: files.primaryAudio)
        XCTAssertFalse(files.hasAudio(at: files.primaryAudio))

        let outcome = service.retainAudio(of: files, files.audioFiles(for: .systemAudio), baseName: "Sync", in: saveFolder)

        XCTAssertEqual(outcome.kept.map(\.lastPathComponent), ["Sync-system.caf"])
        XCTAssertTrue(outcome.isComplete)
        XCTAssertEqual(try Data(contentsOf: outcome.kept[0]), Data("not a valid caf".utf8))
        XCTAssertFalse(exists(files.folder))
    }

    func testLegacyMixIsKept() throws {
        let (_, files) = try makeSession()
        try Data("old mix".utf8).write(to: files.legacyMix)

        let outcome = service.retainAudio(of: files, files.audioFiles(for: .systemAudio), baseName: "Sync", in: saveFolder)

        XCTAssertEqual(outcome.kept.map(\.lastPathComponent), ["Sync-mixed.m4a"])
        XCTAssertFalse(exists(files.folder))
    }

    func testEmptyFilesAreNotKept() throws {
        let (_, files) = try makeSession()
        try Data().write(to: files.primaryAudio)

        let outcome = service.retainAudio(of: files, files.audioFiles(for: .systemAudio), baseName: "Sync", in: saveFolder)

        XCTAssertEqual(outcome, RetentionOutcome(kept: [], stranded: [], cleanup: .deleted))
        XCTAssertFalse(exists(files.folder))
    }

    func testHeaderOnlyCaptureIsNotKept() throws {
        let (_, files) = try makeSession()
        let file = try AVAudioFile(
            forWriting: files.primaryAudio,
            settings: CaptureAudioFormat.settings(sampleRate: 48_000, channels: 1),
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        file.close()
        XCTAssertTrue(service.holdsData(files.primaryAudio) == false)

        let outcome = service.retainAudio(of: files, files.audioFiles(for: .microphone), baseName: "Sync", in: saveFolder)

        XCTAssertTrue(outcome.kept.isEmpty)
        XCTAssertFalse(exists(files.folder))
    }

    func testTrackThatCannotMoveLeavesTheSessionFolder() throws {
        let (_, files) = try makeSession()
        try Data("system".utf8).write(to: files.primaryAudio)
        try Data("mic".utf8).write(to: files.microphoneAudio)
        try lock(files.primaryAudio)

        let outcome = service.retainAudio(of: files, files.audioFiles(for: .systemAudio), baseName: "Sync", in: saveFolder)

        XCTAssertEqual(outcome.kept.map(\.lastPathComponent), ["Sync-microphone.caf"])
        XCTAssertEqual(outcome.stranded, [files.primaryAudio])
        XCTAssertNil(outcome.cleanup)
        XCTAssertTrue(exists(files.primaryAudio))
        XCTAssertEqual(service.interruptedSessions().count, 1)
    }

    func testTranscriptKeepsUntranscribedTracksThenDeletesSession() throws {
        let (session, files) = try makeSession()
        try Data("system".utf8).write(to: files.primaryAudio)
        try Data("mic".utf8).write(to: files.microphoneAudio)
        try Data("old mix".utf8).write(to: files.legacyMix)

        let outcome = service.closeAfterTranscript(
            session, files: files, transcribed: [files.microphoneAudio],
            transcriptName: "Sync.md", baseName: "Sync", in: saveFolder
        )

        // The failed system track is kept; the legacy mix is redundant once transcribed.
        XCTAssertEqual(outcome.kept.map(\.lastPathComponent), ["Sync-system.caf"])
        XCTAssertEqual(outcome.cleanup, .deleted)
        XCTAssertFalse(exists(files.folder))
    }

    /// Regression: a failed track that could not move was deleted with the session after a
    /// usable transcript. It must stay, and recovery must not write a second transcript.
    func testTrackThatCannotMoveAfterTranscriptStaysAndMarksSession() throws {
        let (session, files) = try makeSession()
        try Data("system".utf8).write(to: files.primaryAudio)
        try Data("mic".utf8).write(to: files.microphoneAudio)
        try lock(files.primaryAudio)

        let outcome = service.closeAfterTranscript(
            session, files: files, transcribed: [files.microphoneAudio],
            transcriptName: "Sync.md", baseName: "Sync", in: saveFolder
        )

        XCTAssertEqual(outcome.stranded, [files.primaryAudio])
        XCTAssertTrue(exists(files.primaryAudio))
        XCTAssertFalse(exists(files.microphoneAudio), "the transcribed track is done with")
        let recovered = try XCTUnwrap(service.interruptedSessions().first)
        XCTAssertEqual(recovered.session.savedTranscript, "Sync.md")

        // Next launch: the move works and the folder goes.
        try Self.unlock(files.primaryAudio)
        let retried = service.retainAudio(
            of: recovered.files, recovered.files.audioFiles(for: .systemAudio), baseName: "Sync", in: saveFolder
        )
        XCTAssertEqual(retried.kept.map(\.lastPathComponent), ["Sync-system.caf"])
        XCTAssertFalse(exists(files.folder))
    }

    // MARK: - Helpers

    private func makeSession() throws -> (RecordingSession, SessionFiles) {
        let session = RecordingSession(startTime: Date(), title: "Sync", audioSource: .systemAudio, meeting: nil)
        return (session, try service.createSession(session))
    }

    /// A real immutable flag: renaming the file then fails with EPERM, as a move can in the field.
    private func lock(_ url: URL) throws {
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: url.path)
        addTeardownBlock { try? Self.unlock(url) }
    }

    private static func unlock(_ url: URL) throws {
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: url.path)
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    private func makeTempFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }
}
