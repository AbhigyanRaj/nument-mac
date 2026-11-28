import CTranscribe
import Dispatch
import Foundation
import OmiFoundation

/// Final speech-to-text with Qwen3-ASR-0.6B (GGUF Q8_0) on transcribe.cpp — the same model, file and
/// library Handy uses (implementation.md Step 8.3, docs/spike-asr-gguf.md).
///
/// - Lazy: nothing (not even the dylib) is loaded until `load()` or the first `transcribe`.
/// - `unload()` frees weights, KV cache and Metal buffers; the next call reloads.
/// - Conforms to `ModelLoading`, so `LeasedModelManager` can own its lifecycle (`ModelID.qwenASR`).
/// - Runs on its own serial queue (custom actor executor), so the blocking native call never sits on the
///   cooperative thread pool. Task cancellation or `cancel()` aborts a run between decode steps.
public actor QwenGGUF: FinalTranscriber, ModelLoading {
    public struct Configuration: Sendable, Equatable {
        public var modelURL: URL
        /// libtranscribe.dylib; nil searches `OMI_TRANSCRIBE_DYLIB`, the app's Frameworks folder and the
        /// executable's folder.
        public var libraryURL: URL?
        /// Metal when true (default), CPU only when false.
        public var useGPU: Bool
        /// CPU threads for CPU-side ops; 0 lets the library pick.
        public var threads: Int32
        /// Languages the owner speaks (Step 8.3, like Handy's `spoken_languages`). The model auto-detects; if
        /// its output is in another script, the clip is re-run with the first matching hint.
        public var allowedLanguages: [String]
        public var engineName: String
        /// How long Metal keeps the weights wired after the last run (ggml's default is 180 s). Wired memory
        /// can't be reclaimed, so on an 8 GB Mac keep it short: ~1.0–1.4 GB is wired while busy, ~0 once idle
        /// (the weights stay as clean, reclaimable page cache). Process-wide; applied before the first load
        /// unless `GGML_METAL_RESIDENCY_KEEP_ALIVE_S` is already set. See docs/spike-asr-gguf.md.
        public var metalKeepAliveSeconds: Int

        public init(
            modelURL: URL = QwenGGUF.defaultModelURL, libraryURL: URL? = nil, useGPU: Bool = true,
            threads: Int32 = 0, allowedLanguages: [String] = ["en", "hi"],
            engineName: String = QwenGGUF.defaultEngineName, metalKeepAliveSeconds: Int = 10
        ) {
            self.modelURL = modelURL
            self.libraryURL = libraryURL
            self.useGPU = useGPU
            self.threads = threads
            self.allowedLanguages = allowedLanguages
            self.engineName = engineName
            self.metalKeepAliveSeconds = metalKeepAliveSeconds
        }
    }

    public struct Stats: Sendable, Equatable {
        public var loads = 0
        public var runs = 0
        public var lastLoadMs = 0.0
        public var lastRunMs = 0.0
        /// Backend the model loaded on ("MTL0" = Metal, "CPU"), nil while unloaded.
        public var backend: String?
        /// Clips re-run with a language hint because the output was in a foreign script.
        public var languageReruns = 0
        public var prewarms = 0
    }

    public static let defaultEngineName = "qwen3-asr-0.6b-gguf-q8_0"
    public static let modelFileName = "Qwen3-ASR-0.6B-Q8_0.gguf"
    /// `~/Library/Application Support/Nument/models/qwen3-asr-gguf/Qwen3-ASR-0.6B-Q8_0.gguf`
    /// (from huggingface.co/handy-computer/Qwen3-ASR-0.6B-gguf, sha256 f081b2d5…acd8). A copy already downloaded by
    /// the pre-Nument Omi build is used in place (read-only) so a developer Mac doesn't download it twice.
    public static var defaultModelURL: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let current = home.appending(path: "Library/Application Support/Nument/models/qwen3-asr-gguf/\(modelFileName)")
        let legacy = home.appending(path: "Library/Application Support/Omi/models/qwen3-asr-gguf/\(modelFileName)")
        if !FileManager.default.fileExists(atPath: current.path), FileManager.default.fileExists(atPath: legacy.path) { return legacy }
        return current
    }
    public static let sampleRate = 16_000
    /// Shorter clips are returned as empty text without running the model.
    public static let minSamples = sampleRate / 10

    public let configuration: Configuration
    private let queue = DispatchSerialQueue(label: "com.nument.app.asr.qwen-gguf", qos: .userInitiated)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let abort: QwenAbortFlag
    private let makeEngine: @Sendable (QwenAbortFlag) -> any QwenEngine
    private var engine: (any QwenEngine)?
    public private(set) var stats = Stats()

    /// Real engine (transcribe.cpp).
    public init(configuration: Configuration = Configuration()) {
        self.init(configuration: configuration) { TranscribeCppEngine(configuration: configuration, abort: $0) }
    }

    /// Custom engine (tests).
    public init(configuration: Configuration = Configuration(), engine: @escaping @Sendable (QwenAbortFlag) -> any QwenEngine) {
        self.configuration = configuration
        self.abort = QwenAbortFlag()
        self.makeEngine = engine
    }

    public var isLoaded: Bool { engine != nil }

    /// Loads the model if needed (prewarm on activation, Step 8.3). Idempotent.
    public func load() throws {
        guard engine == nil else { return }
        let start = ContinuousClock.now
        let e = makeEngine(abort)
        do {
            stats.backend = try e.load()
        } catch {
            e.unload()
            throw OmiError.wrap(error, default: .asrModelLoadFailed)
        }
        engine = e
        stats.loads += 1
        stats.lastLoadMs = start.duration(to: .now).milliseconds
    }

    /// Call on activation (tap / wake word), while the owner is still speaking: loads if needed, then runs
    /// 0.5 s of silence so Metal re-wires the weights and pipelines. Without it, the first clip after
    /// ≥ 15 s idle pays ~0.3–0.5 s extra (docs/spike-asr-gguf.md). Errors are swallowed: `transcribe` retries.
    public func prewarm() {
        do {
            try load()
            guard let engine else { return }
            abort.set(false)
            _ = try autoreleasepool { try engine.run([Float](repeating: 0, count: Self.sampleRate / 2), QwenRunRequest(language: "en")) }
            stats.prewarms += 1
        } catch {
            Log.event(.perf, "asr_prewarm_failed", ["engine": .identifier(configuration.engineName)], level: .error)
        }
    }

    /// Frees the model. The next `transcribe` loads it again.
    public func unload() {
        engine?.unload()
        engine = nil
        stats.backend = nil
    }

    /// Aborts the run in progress (if any). Safe from any thread.
    public nonisolated func cancel() { abort.set(true) }

    public func transcribe(_ samples: [Float], hints: VocabularyHints = .none) async throws -> Transcript {
        try await transcribe(samples, hints: hints, language: nil)
    }

    /// `language` forces a language ("hi" for Hindi/Hinglish the model heard as English); nil auto-detects.
    public func transcribe(_ samples: [Float], hints: VocabularyHints, language: String?) async throws -> Transcript {
        let durationMs = samples.count * 1_000 / Self.sampleRate
        guard samples.count >= Self.minSamples else { return makeTranscript("", detected: "", durationMs: durationMs) }
        try Task.checkCancellation()
        try load()
        guard let engine else { throw OmiError(.asrModelLoadFailed) }
        let pcm = samples.contains(where: { !$0.isFinite }) ? samples.map { $0.isFinite ? $0 : 0 } : samples
        var request = QwenRunRequest(
            language: language, vocabulary: hints.cleanedTerms(), prompt: hints.context?.isEmpty == false ? hints.context : nil)
        let start = ContinuousClock.now
        let abort = self.abort
        let result: QwenRunResult = try await withTaskCancellationHandler {
            abort.set(false)
            var result = try run(engine, pcm, request)
            if language == nil, let hint = Self.languageHint(for: result, allowed: configuration.allowedLanguages) {
                request.language = hint
                result = try run(engine, pcm, request)
                stats.languageReruns += 1
            }
            return result
        } onCancel: {
            abort.set(true)
        }
        stats.runs += 1
        stats.lastRunMs = start.duration(to: .now).milliseconds
        return makeTranscript(result.text, detected: result.detectedLanguage, durationMs: durationMs)
    }

    // MARK: ModelLoading (LeasedModelManager glue)

    public func load(_ model: ModelID) async throws {
        guard model == .qwenASR else { return }
        try load()
    }

    public func unload(_ model: ModelID) async {
        guard model == .qwenASR else { return }
        unload()
    }

    // MARK: Helpers

    private func run(_ engine: any QwenEngine, _ pcm: [Float], _ request: QwenRunRequest) throws -> QwenRunResult {
        do {
            let result = try autoreleasepool { try engine.run(pcm, request) }
            if Task.isCancelled || abort.isSet { throw CancellationError() }
            return result
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as QwenEngineError where error.isAbort {
            throw CancellationError()
        } catch {
            throw OmiError.wrap(error, default: .transcriptionFailed)
        }
    }

    private func makeTranscript(_ raw: String, detected: String, durationMs: Int) -> Transcript {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return Transcript(
            text: text, romanized: Hinglish.romanize(text),
            language: SpokenLanguage.classify(text: text, detected: detected),
            durationMs: durationMs, engine: configuration.engineName)
    }

    /// A hint to re-run with when the model drifted to a language outside `allowed` *and* wrote it in a script
    /// that is neither Latin nor Devanagari (e.g. Hindi heard as Urdu/Persian). Latin-script drift (Roman
    /// Hinglish detected as Malay/Indonesian) keeps its text: it is already what the owner said.
    static func languageHint(for result: QwenRunResult, allowed: [String]) -> String? {
        guard !allowed.isEmpty else { return nil }
        let detected = result.detectedLanguage.lowercased()
        if !detected.isEmpty, allowed.contains(where: { detected.hasPrefix($0.lowercased()) }) { return nil }
        let foreignScript = result.text.unicodeScalars.contains { s in
            CharacterSet.letters.contains(s) && !s.isASCII && !(0x0900...0x097F).contains(s.value)
                && !(0x00C0...0x024F).contains(s.value)
        }
        guard foreignScript else { return nil }
        return allowed.first { $0.lowercased() == "hi" } ?? allowed[0]
    }
}

// MARK: - Engine seam

/// One native run's input.
public struct QwenRunRequest: Sendable, Equatable {
    /// BCP-47 short code ("en", "hi"), nil = auto-detect.
    public var language: String?
    public var vocabulary: [String]
    public var prompt: String?

    public init(language: String? = nil, vocabulary: [String] = [], prompt: String? = nil) {
        self.language = language
        self.vocabulary = vocabulary
        self.prompt = prompt
    }
}

public struct QwenRunResult: Sendable, Equatable {
    public var text: String
    /// Short code the model detected ("en", "hi"), "" when a hint was given or unknown.
    public var detectedLanguage: String
    public var truncated: Bool
    public var encodeMs: Double
    public var decodeMs: Double

    public init(text: String, detectedLanguage: String, truncated: Bool = false, encodeMs: Double = 0, decodeMs: Double = 0) {
        self.text = text
        self.detectedLanguage = detectedLanguage
        self.truncated = truncated
        self.encodeMs = encodeMs
        self.decodeMs = decodeMs
    }
}

/// The native engine behind `QwenGGUF`. Only ever called from the actor's serial queue.
public protocol QwenEngine: AnyObject {
    /// Loads weights; returns the backend name ("MTL0", "CPU").
    func load() throws -> String
    func run(_ samples: [Float], _ request: QwenRunRequest) throws -> QwenRunResult
    /// Frees everything `load` allocated. Safe to call when not loaded.
    func unload()
}

/// Shared abort flag: set from any thread, polled by the native decode loop between steps.
public final class QwenAbortFlag: @unchecked Sendable {
    /// One byte from `omi_transcribe_flag_new`, accessed with atomic loads/stores in C.
    let raw: UnsafeMutableRawPointer

    public init() { raw = omi_transcribe_flag_new() }
    deinit { omi_transcribe_flag_free(raw) }

    public func set(_ value: Bool) { omi_transcribe_flag_set(raw, value) }
    public var isSet: Bool { omi_transcribe_abort_flag(raw) }
}

public enum QwenEngineError: Error, Sendable, Equatable, CustomStringConvertible {
    case libraryMissing(searched: [String])
    case libraryUnusable(String)
    case modelMissing(String)
    case native(call: String, status: Int, message: String)

    var isAbort: Bool {
        if case .native(_, let status, _) = self { return status == Int(TRANSCRIBE_ERR_ABORTED.rawValue) }
        return false
    }

    public var description: String {
        switch self {
        case .libraryMissing(let searched): "libtranscribe.dylib not found (run Scripts/build-qwen-asr.sh); searched \(searched)"
        case .libraryUnusable(let why): "libtranscribe.dylib unusable: \(why)"
        case .modelMissing(let path): "model file missing: \(path)"
        case .native(let call, let status, let message): "\(call) failed: \(status) \(message)"
        }
    }
}

// MARK: - transcribe.cpp engine

/// transcribe.cpp via the dlopen shim in `CTranscribe`. Not thread-safe; owned by `QwenGGUF`.
final class TranscribeCppEngine: QwenEngine {
    private let configuration: QwenGGUF.Configuration
    private let abort: QwenAbortFlag
    private var api: UnsafePointer<omi_transcribe_api>?
    private var model: OpaquePointer?
    private var session: OpaquePointer?

    init(configuration: QwenGGUF.Configuration, abort: QwenAbortFlag) {
        self.configuration = configuration
        self.abort = abort
    }

    deinit { unload() }

    /// Where the dylib is looked for, in order.
    static func libraryCandidates(explicit: URL?) -> [URL] {
        var urls: [URL] = []
        if let explicit { urls.append(explicit) }
        if let env = ProcessInfo.processInfo.environment["OMI_TRANSCRIBE_DYLIB"], !env.isEmpty {
            urls.append(URL(filePath: env))
        }
        if let frameworks = Bundle.main.privateFrameworksURL {
            urls.append(frameworks.appending(path: "libtranscribe.dylib"))
        }
        if let exe = Bundle.main.executableURL {
            urls.append(exe.deletingLastPathComponent().appending(path: "libtranscribe.dylib"))
        }
        return urls
    }

    func load() throws -> String {
        let candidates = Self.libraryCandidates(explicit: configuration.libraryURL)
        guard let lib = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            throw QwenEngineError.libraryMissing(searched: candidates.map(\.path))
        }
        guard FileManager.default.fileExists(atPath: configuration.modelURL.path) else {
            throw QwenEngineError.modelMissing(configuration.modelURL.path)
        }
        // Read by ggml-metal when its device initializes (first load in the process); never overrides the env.
        setenv("GGML_METAL_RESIDENCY_KEEP_ALIVE_S", String(max(1, configuration.metalKeepAliveSeconds)), 0)
        var err = [CChar](repeating: 0, count: 512)
        guard let api = omi_transcribe_open(lib.path, &err, err.count) else {
            throw QwenEngineError.libraryUnusable(String(decoding: err.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
        }
        self.api = api
        omi_transcribe_quiet_logs(api)
        let fns = api.pointee

        var loadParams = transcribe_model_load_params()
        fns.model_load_params_init(&loadParams)
        loadParams.backend = configuration.useGPU ? TRANSCRIBE_BACKEND_AUTO : TRANSCRIBE_BACKEND_CPU
        var m: OpaquePointer?
        try check("transcribe_model_load_file", fns.model_load_file(configuration.modelURL.path, &loadParams, &m))
        model = m

        var sessionParams = transcribe_session_params()
        fns.session_params_init(&sessionParams)
        sessionParams.n_threads = configuration.threads
        var s: OpaquePointer?
        try check("transcribe_session_init", fns.session_init(m, &sessionParams, &s))
        session = s
        fns.set_abort_callback(s, omi_transcribe_abort_flag, abort.raw)
        return fns.model_backend(m).map { String(cString: $0) } ?? "unknown"
    }

    func run(_ samples: [Float], _ request: QwenRunRequest) throws -> QwenRunResult {
        guard let api, let session else { throw QwenEngineError.native(call: "transcribe_run", status: -1, message: "not loaded") }
        let fns = api.pointee
        var params = transcribe_run_params()
        fns.run_params_init(&params)
        params.task = TRANSCRIBE_TASK_TRANSCRIBE

        // C strings must outlive transcribe_run (the library copies them before returning).
        let language = request.language.map { strdup($0) }
        let prompt = request.prompt.map { strdup($0) }
        let terms: [UnsafeMutablePointer<CChar>?] = request.vocabulary.map { strdup($0) }
        defer {
            free(language ?? nil)
            free(prompt ?? nil)
            terms.forEach { free($0) }
        }
        params.language = UnsafePointer(language ?? nil)
        params.prompt = UnsafePointer(prompt ?? nil)

        let status: transcribe_status = samples.withUnsafeBufferPointer { pcm in
            if terms.isEmpty { return fns.run(session, pcm.baseAddress, Int32(pcm.count), &params) }
            return terms.withUnsafeBufferPointer { termsBuf in
                termsBuf.withMemoryRebound(to: UnsafePointer<CChar>?.self) { termsPtr in
                    params.vocabulary = termsPtr.baseAddress
                    params.n_vocabulary = Int32(termsPtr.count)
                    return fns.run(session, pcm.baseAddress, Int32(pcm.count), &params)
                }
            }
        }
        let truncated = status == TRANSCRIBE_ERR_OUTPUT_TRUNCATED || fns.was_truncated(session)
        if status != TRANSCRIBE_OK && status != TRANSCRIBE_ERR_OUTPUT_TRUNCATED {
            try check("transcribe_run", status)
        }
        var timings = transcribe_timings()
        fns.timings_init(&timings)
        _ = fns.get_timings(session, &timings)
        return QwenRunResult(
            text: fns.full_text(session).map { String(cString: $0) } ?? "",
            detectedLanguage: fns.detected_language(session).map { String(cString: $0) } ?? "",
            truncated: truncated, encodeMs: Double(timings.encode_ms), decodeMs: Double(timings.decode_ms))
    }

    func unload() {
        guard let api else { return }
        if let session { api.pointee.session_free(session) }
        if let model { api.pointee.model_free(model) }
        session = nil
        model = nil
    }

    private func check(_ call: String, _ status: transcribe_status) throws {
        guard status != TRANSCRIBE_OK else { return }
        let message = api?.pointee.status_string(Int32(status.rawValue)).map { String(cString: $0) } ?? ""
        throw QwenEngineError.native(call: call, status: Int(status.rawValue), message: message)
    }
}

private extension Duration {
    var milliseconds: Double {
        let c = components
        return Double(c.seconds) * 1_000 + Double(c.attoseconds) / 1e15
    }
}
