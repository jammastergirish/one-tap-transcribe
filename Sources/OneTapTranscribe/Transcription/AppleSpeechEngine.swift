import Foundation
import Speech
import AVFoundation

/// Both Apple transcribers use the same batch audio and asset pipeline.
protocol AppleTranscriber: LocaleDependentSpeechModule {
    static var installedLocales: [Locale] { get async }
}

extension AppleTranscriber {
    static func preferredLocale(supported: [Locale], installed: [Locale]) async -> Locale? {
        for language in Locale.preferredLanguages {
            if let match = await supportedLocale(equivalentTo: Locale(identifier: language)) {
                return match
            }
        }
        // Prefer a downloaded model if no preferred language is available.
        let ids = Set(installed.map { $0.identifier(.bcp47) })
        let ordered = supported.sorted { $0.identifier < $1.identifier }
        return ordered.first { ids.contains($0.identifier(.bcp47)) } ?? ordered.first
    }
}

extension SpeechTranscriber: AppleTranscriber {}
extension DictationTranscriber: AppleTranscriber {}

final class AppleSpeechEngine<Module: AppleTranscriber>: TranscriptionEngine {
    var displayName: String { "Apple \(Module.self)" }

    private let locale: Locale?
    private let text: KeyPath<Module.Result, AttributedString>
    private let makeTranscriber: (Locale) -> Module

    init(localeIdentifier: String?, text: KeyPath<Module.Result, AttributedString>,
         makeTranscriber: @escaping (Locale) -> Module) {
        self.locale = localeIdentifier.map { Locale(identifier: $0) }
        self.text = text
        self.makeTranscriber = makeTranscriber
    }

    func prepare(progress: (@Sendable (Double) -> Void)?) async throws {
        _ = try await preparedModule()
    }

    func transcribe(_ clip: AudioClip) async throws -> String {
        let transcriber = try await preparedModule()

        let analyzer = SpeechAnalyzer(modules: [transcriber], options: nil)
        guard let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw TranscriptionError.noCompatibleAudioFormat
        }

        // Wrap our 16 kHz mono clip and convert to the analyzer's format.
        let srcFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: clip.sampleRate,
            channels: 1,
            interleaved: false
        )!
        let srcBuffer = Self.makeBuffer(clip.samples, format: srcFormat)
        let converted = try BufferConverter().convert(srcBuffer, to: analyzerFormat)

        // Collect final results as they stream out.
        let collector = Task { () -> String in
            var acc = AttributedString("")
            for try await result in transcriber.results where result.isFinal {
                acc += result[keyPath: self.text]
            }
            return String(acc.characters)
        }

        defer { collector.cancel() }
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        try await analyzer.start(inputSequence: stream)
        continuation.yield(AnalyzerInput(buffer: converted))
        continuation.finish()
        try await analyzer.finalizeAndFinishThroughEndOfInput()

        let text = try await collector.value
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Helpers

    private func preparedModule() async throws -> Module {
        let supported = await Module.supportedLocales
        let installed = await Module.installedLocales
        let selected: Locale
        if let locale {
            guard supported.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) else {
                throw TranscriptionError.localeUnsupported(locale.identifier)
            }
            selected = locale
        } else {
            guard let automatic = await Module.preferredLocale(supported: supported, installed: installed) else {
                throw TranscriptionError.localeUnsupported(Locale.current.identifier)
            }
            selected = automatic
        }
        let transcriber = makeTranscriber(selected)
        if !installed.contains(where: { $0.identifier(.bcp47) == selected.identifier(.bcp47) }) {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
        }
        return transcriber
    }

    private static func makeBuffer(_ samples: [Float], format: AVAudioFormat) -> AVAudioPCMBuffer {
        let capacity = AVAudioFrameCount(max(1, samples.count))
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity)!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        if let channel = buffer.floatChannelData {
            samples.withUnsafeBufferPointer { src in
                if let base = src.baseAddress {
                    channel[0].update(from: base, count: samples.count)
                }
            }
        }
        return buffer
    }
}
