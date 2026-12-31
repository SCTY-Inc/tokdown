import XCTest
@testable import TokDown

final class StorageServiceTests: XCTestCase {
    func testCreateSessionStaysOutsideTranscriptFolderAndOutOfBackups() throws {
        let transcriptFolder = try makeTempFolder()
        let sessions = try makeTempFolder()
        let service = StorageService(sessionsDirectory: sessions)

        let files = try service.createSession(session(startingAt: "2026-03-13T14:00:00Z"))

        XCTAssertTrue(files.folder.path.hasPrefix(sessions.path))
        XCTAssertFalse(files.folder.path.hasPrefix(transcriptFolder.path))
        XCTAssertEqual(files.primaryAudio.pathExtension, "caf")
        XCTAssertEqual(files.microphoneAudio.pathExtension, "caf")
        XCTAssertEqual(try sessions.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    func testDefaultSessionsDirectorySurvivesRestart() {
        XCTAssertFalse(
            StorageService.defaultSessionsDirectory.path.hasPrefix(FileManager.default.temporaryDirectory.path),
            "$TMPDIR does not outlive the restart that interrupted the recording"
        )
    }

    func testInterruptedSessionRestoresCalendarDetailsAndAudio() throws {
        let sessions = try makeTempFolder()
        let meeting = UpcomingMeeting(
            id: "abc",
            title: "Coffee",
            startDate: date("2026-11-04T13:30:00Z"),
            endDate: date("2026-11-04T14:30:00Z"),
            organizer: MeetingPerson(name: "Jane Doe", email: "jane@example.com")
        )
        let service = StorageService(sessionsDirectory: sessions)
        let files = try service.createSession(
            RecordingSession(
                startTime: date("2026-11-04T13:29:39Z"),
                title: "Coffee",
                audioSource: .systemAudio,
                meeting: meeting
            )
        )
        try Data("audio".utf8).write(to: files.primaryAudio)

        // A new instance stands in for the next launch: only the disk carries over.
        let recovered = try XCTUnwrap(StorageService(sessionsDirectory: sessions).interruptedSessions().first)

        XCTAssertEqual(recovered.session.title, "Coffee")
        XCTAssertEqual(recovered.session.audioSource, .systemAudio)
        XCTAssertEqual(recovered.session.meeting, meeting)
        XCTAssertEqual(try Data(contentsOf: recovered.files.primaryAudio), Data("audio".utf8))
    }

    func testInterruptedSessionsReturnOldestFirst() throws {
        let service = StorageService(sessionsDirectory: try makeTempFolder())
        _ = try service.createSession(session(startingAt: "2026-03-14T14:00:00Z"))
        _ = try service.createSession(session(startingAt: "2026-03-13T14:00:00Z"))

        let starts = service.interruptedSessions().map(\.session.startTime)

        XCTAssertEqual(starts, starts.sorted())
    }

    func testInterruptedSessionsLeaveUnreadableFoldersInPlace() throws {
        let sessions = try makeTempFolder()
        let unreadable = sessions.appendingPathComponent("unreadable", isDirectory: true)
        try FileManager.default.createDirectory(at: unreadable, withIntermediateDirectories: true)
        let audio = unreadable.appendingPathComponent("primary.caf")
        try Data("audio".utf8).write(to: audio)

        XCTAssertTrue(StorageService(sessionsDirectory: sessions).interruptedSessions().isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
    }

    func testRecoveryAttemptsPersistAcrossLaunches() throws {
        let sessions = try makeTempFolder()
        let service = StorageService(sessionsDirectory: sessions)
        var recording = session(startingAt: "2026-03-13T14:00:00Z")
        let files = try service.createSession(recording)

        recording.recoveryAttempts += 1
        try service.saveSession(recording, in: files)

        XCTAssertEqual(service.interruptedSessions().first?.session.recoveryAttempts, 1)
    }

    func testDeleteSessionRemovesEveryTrack() throws {
        let sessions = try makeTempFolder()
        let service = StorageService(sessionsDirectory: sessions)
        let files = try service.createSession(session(startingAt: "2026-03-13T14:00:00Z"))
        // mixed.m4a: left behind by sessions from builds that mixed tracks before transcribing.
        let legacyMix = files.folder.appendingPathComponent("mixed.m4a")
        for url in [files.primaryAudio, files.microphoneAudio, legacyMix] {
            try Data("audio".utf8).write(to: url)
        }

        XCTAssertEqual(service.deleteSession(files), .deleted)

        XCTAssertFalse(FileManager.default.fileExists(atPath: files.folder.path))
        XCTAssertTrue(service.interruptedSessions().isEmpty)
    }

    func testLastAudioWriteUsesNewestTrack() throws {
        let service = StorageService(sessionsDirectory: try makeTempFolder())
        let files = try service.createSession(session(startingAt: "2026-03-13T14:00:00Z"))
        let older = date("2026-03-13T14:30:00Z")
        let newer = date("2026-03-13T14:49:00Z")
        try Data("a".utf8).write(to: files.primaryAudio)
        try Data("a".utf8).write(to: files.microphoneAudio)
        try FileManager.default.setAttributes([.modificationDate: older], ofItemAtPath: files.primaryAudio.path)
        try FileManager.default.setAttributes([.modificationDate: newer], ofItemAtPath: files.microphoneAudio.path)

        XCTAssertEqual(service.lastAudioWrite(in: files), newer)
    }

    func testTranscriptURLAddsDeterministicSuffixWhenMinuteCollides() throws {
        let folder = try makeTempFolder()
        let service = StorageService()
        let startTime = date("2026-03-13T14:00:00Z")

        let first = try service.transcriptURL(folderBase: folder, title: "Weekly Sync", startTime: startTime)
        FileManager.default.createFile(atPath: first.path, contents: Data())

        let second = try service.transcriptURL(folderBase: folder, title: "Weekly Sync", startTime: startTime)

        let expectedBase = expectedBaseName(for: startTime, title: "Weekly Sync")

        XCTAssertEqual(first.lastPathComponent, "\(expectedBase).md")
        XCTAssertEqual(second.lastPathComponent, "\(expectedBase)-2.md")
    }

    func testDeleteFileUsesPermanentRemovalInsteadOfTrash() {
        let fileURL = URL(fileURLWithPath: "/tmp/sample.m4a")
        let fileManager = TrackingFileManager()
        let service = StorageService(fileManager: fileManager)

        XCTAssertEqual(service.deleteFile(fileURL), .deleted)
        XCTAssertEqual(fileManager.removedURLs, [fileURL])
        XCTAssertTrue(fileManager.trashedURLs.isEmpty)
    }

    func testDeleteFileReportsFailureForMissingFile() throws {
        let folder = try makeTempFolder()
        let service = StorageService()
        let missingURL = folder.appendingPathComponent("missing.m4a")

        guard case .failed(let message) = service.deleteFile(missingURL) else {
            return XCTFail("Expected delete failure for missing file")
        }
        XCTAssertFalse(message.isEmpty)
    }

    func testRetainAudioMovesFileIntoSaveFolder() throws {
        let tempFolder = try makeTempFolder()
        let saveFolder = try makeTempFolder()
        let service = StorageService()

        let audioURL = tempFolder.appendingPathComponent("temp.m4a")
        try Data("audio".utf8).write(to: audioURL)

        let kept = service.retainAudio(audioURL, baseName: "2026-05-30_14-50_Syra", in: saveFolder)

        XCTAssertEqual(kept?.lastPathComponent, "2026-05-30_14-50_Syra.m4a")
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept!.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path), "source audio should be moved, not copied")
    }

    func testRetainAudioDeduplicatesNameOnCollision() throws {
        let tempFolder = try makeTempFolder()
        let saveFolder = try makeTempFolder()
        let service = StorageService()

        try Data("existing".utf8).write(to: saveFolder.appendingPathComponent("clip.m4a"))
        let audioURL = tempFolder.appendingPathComponent("temp.m4a")
        try Data("audio".utf8).write(to: audioURL)

        let kept = service.retainAudio(audioURL, baseName: "clip", in: saveFolder)

        XCTAssertEqual(kept?.lastPathComponent, "clip-2.m4a")
    }

    func testRetainAudioReturnsNilForMissingSource() throws {
        let saveFolder = try makeTempFolder()
        let service = StorageService()
        let missing = saveFolder.appendingPathComponent("nope.m4a")

        XCTAssertNil(service.retainAudio(missing, baseName: "x", in: saveFolder))
    }

    private func session(startingAt value: String) -> RecordingSession {
        RecordingSession(startTime: date(value), title: "Weekly Sync", audioSource: .systemAudio, meeting: nil)
    }

    private func makeTempFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: folder)
        }
        return folder
    }

    private func date(_ value: String) -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)!
    }

    private func expectedBaseName(for date: Date, title: String) -> String {
        "\(expectedDatePrefix(for: date))_\(title)"
    }

    private func expectedDatePrefix(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm"
        return formatter.string(from: date)
    }
}

private final class TrackingFileManager: FileManager {
    private(set) var removedURLs: [URL] = []
    private(set) var trashedURLs: [URL] = []

    override func removeItem(at url: URL) throws {
        removedURLs.append(url)
    }

    override func trashItem(at url: URL, resultingItemURL outResultingURL: AutoreleasingUnsafeMutablePointer<NSURL?>?) throws {
        trashedURLs.append(url)
    }
}
