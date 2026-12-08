import Foundation

/// Which implementation runs a speech model.
///
/// Deliberately *not* what the user picks. These are the names of the SDKs we
/// depend on, and "FluidAudio" tells someone nothing about which of the things
/// the app does with speech it affects. The user picks a
/// ``ModelCatalog/Model``; the engine is derived from it.
public enum EngineKind: String, Codable, CaseIterable, Sendable, Identifiable {
    /// Whisper via CoreML, plus pyannote diarization (argmax-oss-swift).
    case whisperKit
    /// Parakeet TDT and Cohere Transcribe, plus pyannote diarization
    /// (FluidAudio).
    case fluidAudio
    /// Any OpenAI-compatible `/v1/audio/transcriptions` endpoint, using the
    /// user's own key. Speaker labels still come from the local diarizer.
    case cloud

    public var id: String { rawValue }

    /// True for engines that run entirely on this Mac.
    public var isOnDevice: Bool { self != .cloud }
}

/// Which weights an engine should load.
///
/// The engine is derivable from the case, so it isn't stored alongside — two
/// fields that can disagree about the same fact is one field too many.
public enum SpeechVariant: Sendable, Hashable {
    /// The exact folder name in `argmaxinc/whisperkit-coreml`.
    ///
    /// Exact, because `WhisperKit.download(variant:)` treats this as the glob
    /// `*<variant>/*` and throws when more than one folder matches. A short
    /// name like `"tiny"` is ambiguous; the folder name never is.
    case whisper(String)
    case parakeet(ParakeetVersion)
    case cohere(CohereVersion)
    /// No weights at all — an OpenAI-compatible endpoint.
    case cloud

    public var engine: EngineKind {
        switch self {
        case .whisper: .whisperKit
        case .parakeet, .cohere: .fluidAudio
        case .cloud: .cloud
        }
    }
}

/// Mirrors FluidAudio's `AsrModelVersion`, which is `Sendable` but neither
/// `Hashable` nor `Codable`, and which we would rather not have leaking through
/// our own API surface.
public enum ParakeetVersion: String, Sendable, Hashable {
    case v3
    case v2
    case tdtCtc110m
    /// moondream's post-training of v3: same architecture, languages, speed
    /// and decode path, different weights.
    case ultra
}

/// Mirrors FluidAudio's `CohereAsrConfig.Model`, for the same reason as
/// ``ParakeetVersion``. Only the checkpoint the app offers: 03-2026 needs
/// 7 GB of memory and the full 2.0 a 3.7 GB download, neither of which is a
/// reasonable thing to put in a menu bar app's model list.
public enum CohereVersion: String, Sendable, Hashable {
    case transcribe2Nano
}

/// Progress while a model downloads or audio is processed, for the UI.
public enum EngineProgress: Sendable, Equatable {
    case downloadingModel(name: String, fraction: Double?)
    case loadingModel(name: String)
    case transcribing(fraction: Double?)
    case diarizing(fraction: Double?)
}

public typealias ProgressHandler = @Sendable (EngineProgress) -> Void

/// Turns an audio file into timed text.
public protocol TranscriptionEngine: Sendable {
    var kind: EngineKind { get }

    /// Downloads and loads models if needed. Safe to call repeatedly.
    func prepare(progress: ProgressHandler?) async throws

    /// `url` must be a 16 kHz mono WAV — what `ResamplingRecorder` writes.
    ///
    /// `wordTimings` asks for per-word spans in each ``RawSegment``. It is a
    /// per-call flag rather than a property of the engine because meetings and
    /// dictation share one cached instance: meetings need the timings to place
    /// speaker labels, and dictation throws every timestamp away, so making
    /// Whisper compute them there would be latency spent on nothing. Engines
    /// that get the timings for free may ignore the flag and always supply them.
    func transcribe(
        url: URL,
        wordTimings: Bool,
        progress: ProgressHandler?
    ) async throws -> [RawSegment]
}

extension TranscriptionEngine {
    /// Transcribe without word timings — the dictation path, and every caller
    /// that only wants the text.
    public func transcribe(url: URL, progress: ProgressHandler?) async throws -> [RawSegment] {
        try await transcribe(url: url, wordTimings: false, progress: progress)
    }
}

/// Splits an audio file into per-speaker turns.
public protocol DiarizationEngine: Sendable {
    var kind: EngineKind { get }

    func prepare(progress: ProgressHandler?) async throws

    func diarize(url: URL, progress: ProgressHandler?) async throws -> [SpeakerTurn]
}

public enum TranscriptionError: LocalizedError {
    case audioFileMissing(URL)
    case audioFileEmpty(URL)
    case modelUnavailable(String)
    case engineFailed(engine: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .audioFileMissing(let url):
            "Audio file is missing: \(url.lastPathComponent)"
        case .audioFileEmpty(let url):
            "Audio file has no samples: \(url.lastPathComponent)"
        case .modelUnavailable(let name):
            "Model '\(name)' could not be loaded. Check your connection for the first download."
        case .engineFailed(let engine, let reason):
            "\(engine) failed: \(reason)"
        }
    }
}
