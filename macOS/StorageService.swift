import Foundation
import AppKit

enum FileCleanupResult: Equatable, Sendable {
    case deleted
    case failed(String)
}

final class StorageService {
    let fileManager: FileManager
    private let sessionsDirectory: URL

    /// Application Support, not `$TMPDIR`: in-progress audio has to outlive a restart.
    static let defaultSessionsDirectory = URL.applicationSupportDirectory
        .appendingPathComponent("TokDown", isDirectory: true)
        .appendingPathComponent("Sessions", isDirectory: true)

    init(fileManager: FileManager = .default, sessionsDirectory: URL = StorageService.defaultSessionsDirectory) {
        self.fileManager = fileManager
        self.sessionsDirectory = sessionsDirectory
    }

    func createSession(_ session: RecordingSession) throws -> SessionFiles {
        let files = SessionFiles(
            folder: sessionsDirectory.appendingPathComponent(
                "\(Self.datePrefix(for: session.startTime))_\(UUID().uuidString)",
                isDirectory: true
            )
        )
        try fileManager.createDirectory(at: files.folder, withIntermediateDirectories: true)
        excludeSessionsFromBackup()
        try saveSession(session, in: files)
        return files
    }

    func saveSession(_ session: RecordingSession, in files: SessionFiles) throws {
        try JSONEncoder().encode(session).write(to: files.manifest, options: .atomic)
    }

    /// Sessions that never reached a transcript, oldest first. Folders without a readable
    /// manifest are left in place: this code path never deletes audio it cannot identify.
    func interruptedSessions() -> [(session: RecordingSession, files: SessionFiles)] {
        let folders = (try? fileManager.contentsOfDirectory(at: sessionsDirectory, includingPropertiesForKeys: nil)) ?? []
        return folders
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { folder in
                let files = SessionFiles(folder: folder)
                guard let data = try? Data(contentsOf: files.manifest),
                      let session = try? JSONDecoder().decode(RecordingSession.self, from: data)
                else { return nil }
                return (session, files)
            }
    }

    /// Last write to any capture track: the closest record of when an interrupted session ended.
    func lastAudioWrite(in files: SessionFiles) -> Date? {
        [files.primaryAudio, files.microphoneAudio]
            .compactMap { try? fileManager.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
            .max()
    }

    /// Free space for the sessions volume, as the system counts it for important data.
    /// Nil when it cannot be read; callers then do not block recording.
    func availableCapacity() -> Int64? {
        try? fileManager.createDirectory(at: sessionsDirectory, withIntermediateDirectories: true)
        let values = try? sessionsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    @discardableResult
    func deleteSession(_ files: SessionFiles) -> FileCleanupResult {
        deleteFile(files.folder)
    }

    func transcriptURL(folderBase: URL, title: String, startTime: Date) throws -> URL {
        try fileManager.createDirectory(at: folderBase, withIntermediateDirectories: true)

        let baseName = nextAvailableBaseName(folderBase: folderBase, title: title, startTime: startTime, ext: "md")
        return folderBase.appendingPathComponent("\(baseName).md")
    }

    func writeTranscript(_ text: String, to url: URL) throws {
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Moves session audio into the save folder so it survives a failed/empty
    /// transcript and can be re-transcribed or listened back. The audio is ground truth;
    /// the transcript is the disposable, re-derivable artifact. Returns the kept URL, or
    /// nil if the move failed.
    func retainAudio(_ audioURL: URL, baseName: String, in folder: URL) -> URL? {
        guard fileManager.fileExists(atPath: audioURL.path) else { return nil }
        do {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            return nil
        }

        let ext = audioURL.pathExtension.isEmpty ? "m4a" : audioURL.pathExtension
        var destination = folder.appendingPathComponent("\(baseName).\(ext)")
        var suffix = 2
        while fileManager.fileExists(atPath: destination.path) {
            destination = folder.appendingPathComponent("\(baseName)-\(suffix).\(ext)")
            suffix += 1
        }

        do {
            try fileManager.moveItem(at: audioURL, to: destination)
            return destination
        } catch {
            return nil
        }
    }

    @discardableResult
    func deleteFile(_ url: URL) -> FileCleanupResult {
        do {
            try fileManager.removeItem(at: url)
            return .deleted
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    func open(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    /// Raw audio is deleted after a good transcript, so it must not persist in a backup.
    private func excludeSessionsFromBackup() {
        var folder = sessionsDirectory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
    }

    private func nextAvailableBaseName(folderBase: URL, title: String, startTime: Date, ext: String) -> String {
        let root = Self.baseName(title: title, startTime: startTime)
        if !fileManager.fileExists(atPath: folderBase.appendingPathComponent("\(root).\(ext)").path) {
            return root
        }

        var suffix = 2
        while true {
            let candidate = "\(root)-\(suffix)"
            if !fileManager.fileExists(atPath: folderBase.appendingPathComponent("\(candidate).\(ext)").path) {
                return candidate
            }
            suffix += 1
        }
    }

    /// Date-first file name shared by transcripts and retained audio.
    static func baseName(title: String, startTime: Date) -> String {
        "\(datePrefix(for: startTime))_\(sanitize(title))"
    }

    private static func datePrefix(for date: Date) -> String {
        date.formatted(datePrefixStyle)
    }

    /// `yyyy-MM-dd_HH-mm` in the current time zone, Gregorian with POSIX digits. Sendable,
    /// so one shared value is safe from any isolation.
    private static let datePrefixStyle =
        Date.VerbatimFormatStyle(
            format: "\(year: .padded(4))-\(month: .twoDigits)-\(day: .twoDigits)_\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))-\(minute: .twoDigits)",
            locale: Locale(identifier: "en_US_POSIX"),
            timeZone: .autoupdatingCurrent,
            calendar: Calendar(identifier: .gregorian)
        )

    private static func sanitize(_ text: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:<>*?\"|,\n")
        let sanitized = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: invalid)
            .joined(separator: "_")
            .prefix(60)
            .description

        return sanitized.isEmpty ? "Recording" : sanitized
    }
}
