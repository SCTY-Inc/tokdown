import Foundation
import EventKit

enum RecordingState {
    case idle
    case recording
    case transcribing
}

enum AudioSource: String, Codable, CaseIterable, Identifiable {
    case microphone
    case systemAudio

    var id: String { rawValue }
    var title: String {
        switch self {
        case .microphone: "Microphone Only"
        case .systemAudio: "Meeting Audio"
        }
    }

    var metadataValue: String {
        switch self {
        case .microphone: "microphone"
        case .systemAudio: "system_audio_and_microphone"
        }
    }
}

struct AppSettings: Codable, Sendable {
    var saveFolderPath: String
    var audioSource: AudioSource
    /// Names and terms passed to the speech model as recognition hints.
    var vocabulary: [String]
    /// Floating caption overlay while recording. Preview only; the saved transcript is unaffected.
    var showLiveCaptions: Bool
    /// Asks screen capture to leave the caption overlay out. Best effort on recent macOS.
    var hideCaptionsFromScreenShare: Bool

    init(
        saveFolderPath: String,
        audioSource: AudioSource = .systemAudio,
        vocabulary: [String] = [],
        showLiveCaptions: Bool = true,
        hideCaptionsFromScreenShare: Bool = true
    ) {
        self.saveFolderPath = saveFolderPath
        self.audioSource = audioSource
        self.vocabulary = vocabulary
        self.showLiveCaptions = showLiveCaptions
        self.hideCaptionsFromScreenShare = hideCaptionsFromScreenShare
    }

    private enum CodingKeys: String, CodingKey {
        case saveFolderPath, audioSource, vocabulary, showLiveCaptions, hideCaptionsFromScreenShare
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        saveFolderPath = try container.decode(String.self, forKey: .saveFolderPath)
        audioSource = try container.decodeIfPresent(AudioSource.self, forKey: .audioSource) ?? .systemAudio
        vocabulary = try container.decodeIfPresent([String].self, forKey: .vocabulary) ?? []
        showLiveCaptions = try container.decodeIfPresent(Bool.self, forKey: .showLiveCaptions) ?? true
        hideCaptionsFromScreenShare = try container.decodeIfPresent(Bool.self, forKey: .hideCaptionsFromScreenShare) ?? true
    }

    /// Splits the comma-separated settings field into trimmed, non-empty terms.
    static func parseVocabulary(_ text: String) -> [String] {
        text.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

struct MeetingPerson: Hashable, Codable {
    let name: String?
    let email: String?

    var isEmpty: Bool {
        let normalizedName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let normalizedEmail = email?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return normalizedName.isEmpty && normalizedEmail.isEmpty
    }

    init(name: String? = nil, email: String? = nil) {
        self.name = name?.nilIfBlank
        self.email = email?.nilIfBlank
    }

    init(participant: EKParticipant) {
        self.init(
            name: participant.name,
            email: Self.emailAddress(from: participant.url)
        )
    }

    private static func emailAddress(from url: URL?) -> String? {
        guard let url else { return nil }

        if url.scheme?.lowercased() == "mailto" {
            let prefix = "mailto:"
            let absoluteString = url.absoluteString
            guard absoluteString.lowercased().hasPrefix(prefix) else { return nil }
            return String(absoluteString.dropFirst(prefix.count)).removingPercentEncoding?.nilIfBlank
        }

        return nil
    }
}

struct UpcomingMeeting: Identifiable, Hashable, Codable {
    let id: String
    let title: String
    let startDate: Date
    let endDate: Date
    let calendarTitle: String?
    let location: String?
    let notes: String?
    let url: URL?
    let organizer: MeetingPerson?
    let attendees: [MeetingPerson]

    init(
        id: String,
        title: String,
        startDate: Date,
        endDate: Date,
        calendarTitle: String? = nil,
        location: String? = nil,
        notes: String? = nil,
        url: URL? = nil,
        organizer: MeetingPerson? = nil,
        attendees: [MeetingPerson] = []
    ) {
        self.id = id
        self.title = title.nilIfBlank ?? "Untitled Meeting"
        self.startDate = startDate
        self.endDate = endDate
        self.calendarTitle = calendarTitle?.nilIfBlank
        self.location = location?.nilIfBlank
        self.notes = notes?.nilIfBlank
        self.url = url
        self.organizer = organizer?.isEmpty == true ? nil : organizer
        self.attendees = attendees.filter { !$0.isEmpty }
    }

    init(event: EKEvent) {
        self.init(
            id: event.eventIdentifier ?? UUID().uuidString,
            title: event.title,
            startDate: event.startDate,
            endDate: event.endDate,
            calendarTitle: event.calendar.title,
            location: event.location,
            notes: event.notes,
            url: event.url,
            organizer: event.organizer.map(MeetingPerson.init(participant:)),
            attendees: (event.attendees ?? []).map(MeetingPerson.init(participant:))
        )
    }

    var timeWindowLabel: String {
        "\(startDate.formatted(Self.timeFormatStyle)) – \(endDate.formatted(Self.timeFormatStyle))"
    }

    private static let timeFormatStyle = Date.VerbatimFormatStyle(
        format: "\(hour: .defaultDigits(clock: .twelveHour, hourCycle: .oneBased)):\(minute: .twoDigits) \(dayPeriod: .standard(.abbreviated))",
        locale: Locale(identifier: "en_US_POSIX"),
        timeZone: .autoupdatingCurrent,
        calendar: Calendar(identifier: .gregorian)
    )
}

struct TranscriptLine: Sendable, Equatable {
    let timestamp: TimeInterval
    let text: String
    /// "Me" or "Them" in Meeting Audio; nil for a single-track recording.
    var speaker: String? = nil

    static let me = "Me"
    static let them = "Them"
}

private extension String {
    var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
