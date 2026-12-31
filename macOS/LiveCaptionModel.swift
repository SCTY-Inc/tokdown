import Foundation

/// One result from a live transcriber.
struct LiveCaptionUpdate: Equatable, Sendable {
    let speaker: String
    let text: String
    let isFinal: Bool
}

struct CaptionLine: Equatable, Identifiable, Sendable {
    /// Assigned when the utterance first appears and kept through finalization, so a line
    /// keeps its place while its text is revised. Also the display order.
    let id: Int
    let speaker: String
    let text: String
    let isFinal: Bool
}

/// The rolling caption window: the last few finalized lines plus each speaker's current
/// volatile line, in order of first appearance. Pure value type, no UI.
struct CaptionWindow: Equatable {
    static let maxFinalLines = 3

    private(set) var finals: [CaptionLine] = []
    private(set) var volatiles: [String: CaptionLine] = [:]
    private var nextID = 0

    var lines: [CaptionLine] {
        (finals + volatiles.values).sorted { $0.id < $1.id }
    }

    /// A volatile result replaces that speaker's previous volatile line; a final result
    /// replaces it and joins the finalized lines, oldest dropping past the cap.
    mutating func apply(_ update: LiveCaptionUpdate) {
        let text = update.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let previous = volatiles.removeValue(forKey: update.speaker)
        guard !text.isEmpty else { return }

        let id = previous?.id ?? takeID()
        let line = CaptionLine(id: id, speaker: update.speaker, text: text, isFinal: update.isFinal)
        if update.isFinal {
            finals.append(line)
            finals.sort { $0.id < $1.id }
            if finals.count > Self.maxFinalLines {
                finals.removeFirst(finals.count - Self.maxFinalLines)
            }
        } else {
            volatiles[update.speaker] = line
        }
    }

    private mutating func takeID() -> Int {
        defer { nextID += 1 }
        return nextID
    }
}

/// Caption state the overlay renders. Updated by live transcribers awaiting `apply(_:)`.
@MainActor
@Observable
final class LiveCaptionModel {
    private(set) var lines: [CaptionLine] = []
    /// False with a single source (Microphone Only): speaker tags add nothing.
    var showsSpeakers = true

    @ObservationIgnored private var window = CaptionWindow()

    func apply(_ update: LiveCaptionUpdate) {
        window.apply(update)
        let updated = window.lines
        if updated != lines { lines = updated }
    }

    func reset() {
        window = CaptionWindow()
        lines = []
    }
}
