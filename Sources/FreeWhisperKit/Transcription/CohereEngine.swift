import FluidAudio
import Foundation

extension CohereVersion {
    var asrModel: CohereAsrConfig.Model {
        switch self {
        case .transcribe2Nano: .transcribe2Nano
        }
    }

    var repo: Repo {
        asrModel.repo
    }

    var displayName: String {
        switch self {
        case .transcribe2Nano: "cohere-transcribe-2.0-nano"
        }
    }

    /// The INT8 encoder is an iOS 18 / macOS 15 Core ML program. On 14 it
    /// downloads and then fails to load, so it is not offered there at all.
    static var isSupportedOnThisMac: Bool {
        if #available(macOS 15, *) { return true }
        return false
    }
}

/// Cohere Transcribe 2.0 Nano, from FluidAudio.
///
/// 450M parameters and 14 languages with detection. What it does not have is
/// timings: the decoder returns text and nothing else. Transcripts are placed
/// on a timeline — mic and system channels interleaved by start time, speaker
/// labels laid over the system channel — so audio is cut at pauses into short
/// pieces and each piece becomes one segment. Labels are then right to the
/// phrase, not to the word: coarser than Parakeet or Whisper, and the reason
/// this is not a default for meetings.
///
/// Always verbatim. 2.0 also has a "clean" mode that drops fillers, which
/// would suit dictation, but an engine cannot tell dictation from a meeting's
/// mic channel — both arrive without a word-timing request — and a meeting
/// transcribed verbatim on one side and cleaned on the other reads as if one
/// party never hesitated.
public actor CohereEngine: TranscriptionEngine {
    public nonisolated let kind = EngineKind.fluidAudio

    /// Short enough that one piece is mostly one speaker and sits in the right
    /// place among the other channel's segments; long enough that the model
    /// has a sentence of context. Most dictations are a single piece.
    static let chunkSeconds: Double = 12
    static let searchSeconds: Double = 4

    private let version: CohereVersion
    private let pipeline = CoherePipeline()
    private var models: CoherePipeline.LoadedModels?
    private var loading: Task<CoherePipeline.LoadedModels, any Error>?

    public init(version: CohereVersion = .transcribe2Nano) {
        self.version = version
    }

    /// Where FluidAudio keeps this checkpoint. Also what ``ModelCatalog``
    /// checks for presence and removes.
    static func modelDirectory(for version: CohereVersion) -> URL {
        MLModelConfigurationUtils.defaultModelsDirectory(for: version.repo)
    }

    /// Fetches the weights without loading them.
    static func download(
        _ version: CohereVersion,
        progress: (@Sendable (Double) -> Void)?
    ) async throws {
        try await ModelHub.download(
            version.repo,
            to: MLModelConfigurationUtils.defaultModelsDirectory(),
            progressHandler: { progress?($0.fractionCompleted) }
        )
    }

    /// Single-flight, for the reason spelled out on
    /// ``FluidAudioEngine/prepare(progress:)``.
    public func prepare(progress: ProgressHandler?) async throws {
        if models != nil { return }
        if let loading {
            models = try await loading.value
            return
        }

        let name = version.displayName
        guard CohereVersion.isSupportedOnThisMac else {
            throw TranscriptionError.engineFailed(
                engine: name,
                reason: "Needs macOS 15 or later."
            )
        }

        progress?(.downloadingModel(name: name, fraction: nil))
        let version = self.version
        let task = Task {
            let directory = Self.modelDirectory(for: version)
            let required = ModelNames.CohereTranscribe.requiredModels
            let present = required.allSatisfy {
                FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
            }
            if !present {
                try await Self.download(version, progress: nil)
            }
            return try await CoherePipeline.loadModels(
                encoderDir: directory,
                decoderDir: directory,
                vocabDir: directory,
                model: version.asrModel
            )
        }
        loading = task

        do {
            progress?(.loadingModel(name: name))
            models = try await task.value
            loading = nil
        } catch {
            loading = nil
            Log.transcription.error("\(name, privacy: .public) failed to load: \(error.localizedDescription, privacy: .public)")
            throw TranscriptionError.modelUnavailable(name)
        }
    }

    /// `wordTimings` is ignored: there are none to give. Every segment carries
    /// the span of the piece it came from instead.
    public func transcribe(
        url: URL,
        wordTimings: Bool,
        progress: ProgressHandler?
    ) async throws -> [RawSegment] {
        try await prepare(progress: progress)
        guard let models else { throw TranscriptionError.modelUnavailable(version.displayName) }

        let samples = try AudioLoader.loadSamples(from: url)
        guard !samples.isEmpty else { throw TranscriptionError.audioFileEmpty(url) }

        let ranges = PauseChunker.ranges(
            of: samples,
            maxSeconds: Self.chunkSeconds,
            searchSeconds: Self.searchSeconds
        )
        let rate = Double(CohereAsrConfig.sampleRate)

        var segments: [RawSegment] = []
        progress?(.transcribing(fraction: 0))
        for (index, range) in ranges.enumerated() {
            try Task.checkCancellation()
            let slice = samples[range]
            // A silent piece is not skipped for speed — it is skipped because
            // an encoder-decoder fed silence will happily write something.
            // Meeting channels are silent for long stretches by nature: the
            // mic while the others talk, the system audio while you do.
            if CoherePipeline.isEffectivelySilent(slice) { continue }

            do {
                // `language: nil` asks the model to detect it. Upstream reports
                // detection as good as a given label from 4 s of speech; a
                // shorter dictation may misjudge it, which is the price of not
                // asking the user to pick a language.
                let result = try await pipeline.transcribe(
                    audio: Array(slice),
                    models: models,
                    language: nil,
                    transcriptMode: .verbatim
                )
                let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.containsSpeech {
                    segments.append(RawSegment(
                        start: Double(range.lowerBound) / rate,
                        end: Double(range.upperBound) / rate,
                        text: text
                    ))
                }
            } catch {
                throw TranscriptionError.engineFailed(
                    engine: version.displayName,
                    reason: error.localizedDescription
                )
            }
            progress?(.transcribing(fraction: Double(index + 1) / Double(ranges.count)))
        }
        return segments
    }
}
