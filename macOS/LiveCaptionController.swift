import AVFoundation
import Foundation
import OSLog

/// A capture track that can feed live captions.
struct LiveCaptionSource {
    let speaker: String
    /// Capture format hint so SpeechAnalyzer picks the closest compatible format.
    let naturalFormat: AVAudioFormat?
    /// Starts (sink) or stops (nil) the track's buffer fan-out.
    let attach: @MainActor (LiveAudioSink?) -> Void
}

/// Runs live captions for one recording: buffer streams, one live transcriber per track,
/// and the overlay panel. Preview only. Nothing here touches the capture files, recovery,
/// or the saved transcript, and every failure is logged and swallowed.
@MainActor
final class LiveCaptionController {
    /// Buffers held per track before the oldest drop. Each is one capture callback
    /// (~10-90 ms), so this is a few seconds of slack for a slow analyzer.
    nonisolated static let bufferLimit = 64

    private struct Session {
        let sources: [LiveCaptionSource]
        let locale: Locale
        let contextualStrings: [String]
        var hideFromScreenShare: Bool
    }

    private struct Feed {
        let source: LiveCaptionSource
        let continuation: LiveAudioSink
        let task: Task<Void, Never>
    }

    nonisolated private static let log = Logger(subsystem: "com.scty.tokdown", category: "LiveCaptions")

    let model = LiveCaptionModel()
    private var panel: CaptionOverlayPanel?
    private var session: Session?
    private var feeds: [Feed] = []
    /// Bumped on every stop, so a late result from a finished transcriber is ignored.
    private var generation = 0

    var isRunning: Bool { !feeds.isEmpty }

    /// Called once capture is running. Shows captions now only when `visible`; otherwise
    /// `setVisible(true)` can start them later in the same recording.
    func begin(
        sources: [LiveCaptionSource],
        locale: Locale,
        contextualStrings: [String],
        visible: Bool,
        hideFromScreenShare: Bool
    ) {
        end()
        session = Session(
            sources: sources,
            locale: locale,
            contextualStrings: contextualStrings,
            hideFromScreenShare: hideFromScreenShare
        )
        if visible { startFeeds() }
    }

    /// Shows or hides captions for the current recording. Hidden captions stop
    /// transcribing, so they cost nothing while off.
    func setVisible(_ visible: Bool) {
        guard session != nil else { return }
        if visible {
            startFeeds()
        } else {
            stopFeeds()
        }
    }

    /// Updates the current recording's panel live; later recordings read the setting.
    func setHiddenFromScreenShare(_ hidden: Bool) {
        session?.hideFromScreenShare = hidden
        panel?.applySharing(hiddenFromScreenShare: hidden)
    }

    /// Stops everything without waiting for the transcribers to wind down, so stopping a
    /// recording is never delayed by captions.
    func end() {
        stopFeeds()
        session = nil
    }

    private func startFeeds() {
        guard let session, feeds.isEmpty, !session.sources.isEmpty else { return }
        let generation = self.generation
        model.reset()
        model.showsSpeakers = session.sources.count > 1

        for source in session.sources {
            let (stream, continuation) = AsyncStream.makeStream(
                of: CapturedAudio.self,
                bufferingPolicy: .bufferingNewest(Self.bufferLimit)
            )
            let speaker = source.speaker
            let naturalFormat = source.naturalFormat
            let locale = session.locale
            let hints = session.contextualStrings
            // Detached: conversion and analysis must not run on the main actor. Results come
            // back by awaiting the main-actor `deliver`, ordinary structured concurrency.
            let task = Task.detached { [weak self] in
                do {
                    try await LiveTranscriber.run(
                        speaker: speaker,
                        input: stream,
                        naturalFormat: naturalFormat,
                        locale: locale,
                        contextualStrings: hints
                    ) { [weak self] update in
                        await self?.deliver(update, generation: generation)
                    }
                } catch is CancellationError {
                    // Expected on normal stop or when captions are hidden.
                } catch {
                    Self.log.error("Live captions for \(speaker, privacy: .public) stopped: \(error.localizedDescription, privacy: .public)")
                }
            }
            source.attach(continuation)
            feeds.append(Feed(source: source, continuation: continuation, task: task))
        }

        showPanel(hideFromScreenShare: session.hideFromScreenShare)
        Self.log.notice("Live captions started for \(session.sources.count) source(s)")
    }

    private func stopFeeds() {
        guard !feeds.isEmpty || panel?.isVisible == true else { return }
        generation += 1
        for feed in feeds {
            feed.source.attach(nil)
            feed.continuation.finish()
            feed.task.cancel()
        }
        feeds = []
        panel?.orderOut(nil)
        model.reset()
    }

    private func deliver(_ update: LiveCaptionUpdate, generation: Int) {
        guard generation == self.generation else { return }
        model.apply(update)
    }

    private func showPanel(hideFromScreenShare: Bool) {
        let panel = self.panel ?? CaptionOverlayPanel(model: model)
        self.panel = panel
        panel.applySharing(hiddenFromScreenShare: hideFromScreenShare)
        panel.orderFrontRegardless()
    }
}
