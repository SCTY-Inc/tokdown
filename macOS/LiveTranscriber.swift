import AVFoundation
import Foundation
import Speech

/// Streams one capture track through SpeechAnalyzer for live captions.
///
/// Uses the progressive preset on purpose: captions want volatile, fast results. The saved
/// transcript never comes from here; it comes from the accurate pass over the files.
enum LiveTranscriber {
    enum Failure: LocalizedError {
        case noCompatibleFormat
        case resultsEnded

        var errorDescription: String? {
            switch self {
            case .noCompatibleFormat: "No audio format compatible with the live speech model."
            case .resultsEnded: "The live speech model stopped returning results."
            }
        }
    }

    /// Runs until `input` finishes or the task is cancelled. Nonisolated: conversion and
    /// analysis run on the caller's (detached) task, never on the audio thread or main.
    static func run(
        speaker: String,
        input: AsyncStream<CapturedAudio>,
        naturalFormat: AVAudioFormat? = nil,
        locale: Locale,
        contextualStrings: [String],
        deliver: @escaping @Sendable (LiveCaptionUpdate) async -> Void
    ) async throws {
        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        guard let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber],
            considering: naturalFormat
        ) else {
            throw Failure.noCompatibleFormat
        }
        let options = SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .whileInUse)
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: options)
        if !contextualStrings.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = contextualStrings
            try await analyzer.setContext(context)
        }

        // Bounded like the capture stream: if the analyzer falls behind, old audio drops
        // instead of the backlog (and caption lag) growing without limit.
        let (analyzerInput, analyzerFeed) = AsyncStream.makeStream(
            of: AnalyzerInput.self,
            bufferingPolicy: .bufferingNewest(LiveCaptionController.bufferLimit)
        )
        try await analyzer.start(inputSequence: analyzerInput)

        // Two loops, one per child task: feeding converted audio in, delivering results out.
        // Whichever ends first ends both, so a failed results stream cannot leave the feed
        // running with frozen captions. On stop the analyzer is cancelled rather than
        // finalized: captions are a preview and must not hold up the final transcription.
        let firstEnded = await withThrowingTaskGroup(of: Loop.self) { group in
            group.addTask {
                for try await result in transcriber.results {
                    let text = String(result.text.characters)
                    await deliver(LiveCaptionUpdate(speaker: speaker, text: text, isFinal: result.isFinal))
                }
                return .results
            }
            group.addTask {
                // Ends when the controller finishes the stream or the task is cancelled.
                await feed(input, to: analyzerFeed, format: analyzerFormat)
                return .input
            }
            let first: Result<Loop, Error>
            do {
                first = .success(try await group.next() ?? .input)
            } catch {
                first = .failure(error)
            }
            analyzerFeed.finish()
            await analyzer.cancelAndFinishNow()
            group.cancelAll()
            return first
        }
        _ = analyzer  // keep-alive: must follow both loops

        if case .success(.results) = firstEnded { throw Failure.resultsEnded }
        _ = try firstEnded.get()
    }

    private enum Loop: Sendable { case input, results }

    private static func feed(
        _ input: AsyncStream<CapturedAudio>,
        to analyzerFeed: AsyncStream<AnalyzerInput>.Continuation,
        format analyzerFormat: AVAudioFormat
    ) async {
        var converter: AVAudioConverter?
        for await captured in input {
            let buffer = captured.buffer
            if converter?.inputFormat != buffer.format {
                converter = AVAudioConverter(from: buffer.format, to: analyzerFormat)
                converter?.downmix = true
            }
            guard let converter, let converted = converter.convertStreaming(buffer) else { continue }
            analyzerFeed.yield(AnalyzerInput(buffer: converted))
        }
    }
}
