import CoreML
import Foundation
import OmiFoundation

/// Turns 16 kHz mono speech into an L2-normalised speaker embedding.
public protocol SpeakerEmbedder: Sendable {
    /// Stable id of the model + front end; a voice print made with another id must be re-enrolled.
    var modelID: String { get }
    var dimension: Int { get }
    /// Embeds already-trimmed speech. Throws `VoiceIDError.audioTooShort` below `minimumSamples`.
    func embed(_ samples: [Float]) async throws -> [Float]
    /// Frees the model (it reloads lazily on the next `embed`).
    func unload() async
}

/// CAM++ (3D-Speaker `speech_campplus_sv_zh_en_16k-common_advanced`, Apache-2.0) on Core ML.
///
/// - Front end: `KaldiFbank` (Accelerate) → per-utterance mean subtraction → Core ML `feats [1, T, 80]`.
/// - Lazy: the ~28 MB model loads on first use and unloads after `idleUnload` without calls. The bundled
///   `.mlpackage` is compiled once (~1 s) into `~/Library/Application Support/Omi/models/voiceid/` and reused.
/// - CPU only: for this 7 M-parameter network the CPU is as fast as the GPU on M1 and keeps memory low.
public actor CoreMLSpeakerEmbedder: SpeakerEmbedder {
    public nonisolated let modelID = "campplus-zh-en-common-advanced-v1"
    public nonisolated let dimension = 192
    /// 0.42 s → 40 fbank frames, the smallest input the model accepts.
    public static let minimumSamples = KaldiFbank.frameLength + 39 * KaldiFbank.frameShift
    /// Longer audio is cut to its first 30 s.
    public static let maximumSamples = 30 * 16_000

    private let packageURL: URL
    private let cacheDirectory: URL
    private let computeUnits: MLComputeUnits
    private let idleUnload: Duration
    private let fbank = KaldiFbank()
    private var model: MLModel?
    private var unloadTask: Task<Void, Never>?
    private var compiling: Task<URL, any Error>?

    /// - Parameters:
    ///   - packageURL: the `.mlpackage`; defaults to the copy bundled with this module.
    ///   - cacheDirectory: where the compiled model is kept (default `<App Support>/Omi/models/voiceid`).
    ///   - idleUnload: unload after this long without a call (default 5 min, as in `models.json`).
    public init(packageURL: URL? = nil, cacheDirectory: URL? = nil, computeUnits: MLComputeUnits = .cpuOnly,
                idleUnload: Duration = .seconds(300)) {
        self.packageURL = packageURL ?? Self.bundledPackageURL
        self.cacheDirectory = cacheDirectory ?? AppPaths.standard.models.appendingPathComponent("voiceid", isDirectory: true)
        self.computeUnits = computeUnits
        self.idleUnload = idleUnload
    }

    /// The model package from this module's resource bundle (`OmiCore_OmiVoiceID.bundle`). Looked up by hand
    /// rather than via `Bundle.module`, whose accessor `fatalError`s when the bundle isn't next to the app binary:
    /// `Scripts/bundle.sh` copies resource bundles into `Omi.app/Contents/Resources`, `swift test` keeps them next
    /// to the test bundle.
    public static var bundledPackageURL: URL {
        let name = "OmiCore_OmiVoiceID.bundle/CAMPPlus.mlpackage"
        let here = Bundle(for: BundleMarker.self)
        let roots = [Bundle.main.resourceURL, Bundle.main.bundleURL, here.resourceURL, here.bundleURL,
                     here.bundleURL.deletingLastPathComponent()].compactMap { $0 }
        let fm = FileManager.default
        for root in roots {
            let url = root.appendingPathComponent(name)
            if fm.fileExists(atPath: url.path) { return url }
        }
        return roots[0].appendingPathComponent(name)   // missing → `embed` throws modelFailed (Voice ID fails open)
    }

    /// The compiled model for this `modelID` (exists after the first load).
    public var compiledModelURL: URL { cacheDirectory.appendingPathComponent("\(modelID).mlmodelc", isDirectory: true) }

    public var isLoaded: Bool { model != nil }

    /// Loads the model now (e.g. when the enrollment screen opens) so the first check isn't slower.
    public func prewarm() async throws { _ = try await loadedModel() }

    public func unload() {
        unloadTask?.cancel()
        unloadTask = nil
        model = nil
    }

    public func embed(_ samples: [Float]) async throws -> [Float] {
        guard samples.count >= Self.minimumSamples else { throw VoiceIDError.audioTooShort }
        let clip = samples.count > Self.maximumSamples ? Array(samples.prefix(Self.maximumSamples)) : samples
        let (frames, features) = fbank.compute(clip)
        let model = try await loadedModel()
        defer { scheduleUnload() }
        return try autoreleasepool {
            let input = try MLMultiArray(shape: [1, NSNumber(value: frames), 80], dataType: .float32)
            features.withUnsafeBufferPointer { src in
                input.withUnsafeMutableBytes { dst, strides in
                    // Contiguous [1, T, 80] (strides T·80, 80, 1) — copy row by row to honour the reported strides.
                    let base = dst.baseAddress!.assumingMemoryBound(to: Float.self)
                    let rowStride = strides[1]
                    for t in 0..<frames {
                        (base + t * rowStride).update(from: src.baseAddress! + t * 80, count: 80)
                    }
                }
            }
            let provider = try MLDictionaryFeatureProvider(dictionary: ["feats": MLFeatureValue(multiArray: input)])
            let output = try model.prediction(from: provider)
            guard let emb = output.featureValue(for: "embedding")?.multiArrayValue else {
                throw VoiceIDError.modelFailed("no embedding output")
            }
            var vector = [Float](repeating: 0, count: dimension)
            emb.withUnsafeBytes { raw in
                let p = raw.baseAddress!.assumingMemoryBound(to: Float.self)
                for i in 0..<dimension { vector[i] = p[i] }
            }
            return VectorMath.normalized(vector)
        }
    }

    private func loadedModel() async throws -> MLModel {
        if let model { return model }
        let start = ContinuousClock.now
        do {
            // Concurrent first calls share one compile (the actor is re-entrant across this await).
            let compile = compiling ?? Task { [packageURL, cacheDirectory, compiledModelURL] in
                try await Self.compiledModel(package: packageURL, cache: cacheDirectory, target: compiledModelURL)
            }
            compiling = compile
            let compiled = try await compile.value
            compiling = nil
            if let model { return model }
            let config = MLModelConfiguration()
            config.computeUnits = computeUnits
            let loaded = try MLModel(contentsOf: compiled, configuration: config)
            Log.event(.wake, "voiceid_model_loaded", ["ms": .int(Self.milliseconds(since: start))])
            model = loaded
            return loaded
        } catch let error as VoiceIDError {
            compiling = nil
            throw error
        } catch {
            compiling = nil
            throw VoiceIDError.modelFailed(String(describing: error))
        }
    }

    /// Compiles the bundled package once; later loads reuse the cached `.mlmodelc`. The compiled model is staged
    /// next to its final name and renamed, so a crash never leaves a half-copied model behind.
    private static func compiledModel(package: URL, cache: URL, target: URL) async throws -> URL {
        let fm = FileManager.default
        if fm.fileExists(atPath: target.appendingPathComponent("coremldata.bin").path) { return target }
        guard fm.fileExists(atPath: package.path) else { throw VoiceIDError.modelFailed("model package missing") }
        let temp = try await MLModel.compileModel(at: package)
        defer { try? fm.removeItem(at: temp) }
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        let staging = cache.appendingPathComponent("staging-\(UUID().uuidString).mlmodelc", isDirectory: true)
        try fm.copyItem(at: temp, to: staging)
        try? fm.removeItem(at: target)
        try fm.moveItem(at: staging, to: target)
        return target
    }

    static func milliseconds(since start: ContinuousClock.Instant) -> Int64 {
        let c = (ContinuousClock.now - start).components
        return c.seconds * 1_000 + c.attoseconds / 1_000_000_000_000_000
    }

    private func scheduleUnload() {
        unloadTask?.cancel()
        let delay = idleUnload
        unloadTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.unloadIfIdle()
        }
    }

    private func unloadIfIdle() {
        model = nil
        unloadTask = nil
        Log.event(.wake, "voiceid_model_unloaded")
    }
}

private final class BundleMarker {}
