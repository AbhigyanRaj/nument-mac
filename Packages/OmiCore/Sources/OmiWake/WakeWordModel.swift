import CoreML
import Foundation
import OmiAudio
import Synchronization

public enum WakeWordError: Error, Sendable, Equatable {
    case missingResource(String)
    case badModel(String)
    case noUsableSamples
}

public enum WakePhrase: String, Sendable, Codable, CaseIterable {
    case omi, heyOmi
}

/// One detection. Sample indices are in the caller's stream coordinates (see `WakeWordModel.process`).
public struct WakeEvent: Sendable, Equatable {
    public let phrase: WakePhrase
    /// Classifier score (0…1) for `phrase` at the moment of detection.
    public let score: Float
    /// Estimated first sample of the wake phrase.
    public let startSampleIndex: Int64
    /// Last sample the detector had seen when it fired (≈ end of the phrase + up to 80 ms).
    /// Feed the transcriber from here to get the words said after the wake phrase.
    public let endSampleIndex: Int64
    /// True when it fired through the owner-calibrated lower threshold (voice-template match).
    public let viaCalibration: Bool
}

/// Owner calibration produced by `WakeWordModel.calibrate(with:)`. Codable so the app can persist it.
public struct WakeCalibration: Codable, Sendable, Equatable {
    /// Lower thresholds that apply only when the window matches an owner template.
    public var ownerThresholdOmi: Float
    public var ownerThresholdHey: Float
    /// L2-normalised penultimate-layer activations at the peak of each owner recording.
    public var templates: [[Float]]
    /// Minimum cosine similarity to the nearest template for the owner thresholds to apply.
    public var templateSimilarity: Float
    /// Owner peak scores seen during calibration (diagnostics / onboarding UI).
    public var ownerPeaks: [Float]

    public init(ownerThresholdOmi: Float, ownerThresholdHey: Float, templates: [[Float]], templateSimilarity: Float, ownerPeaks: [Float]) {
        self.ownerThresholdOmi = ownerThresholdOmi
        self.ownerThresholdHey = ownerThresholdHey
        self.templates = templates
        self.templateSimilarity = templateSimilarity
        self.ownerPeaks = ownerPeaks
    }
}

/// Streaming keyword spotter for "Omi" and "Hey Omi" (trained model; PhraseSpotter is the fallback).
///
/// Pipeline per 80 ms: log-mel (Accelerate) → speech embedding (Core ML, ~1.3 MB) → MLP head (two sigmoid
/// outputs: "omi" fires for any phrase ending in Omi, "hey" for hey/hi/okay Omi). Feed 16 kHz mono
/// floats in any chunk size; it is cheap to call every 80 ms (`AudioFormat.wakeFrameSize`).
///
/// Thread-safe (internal lock); typically owned by one wake task. Loads lazily on the first `process`.
public final class WakeWordModel: @unchecked Sendable {
    public struct Configuration: Sendable {
        /// Settings → "Hey Omi" / "Omi" sensitivities, 0 (strict) … 1 (catches more).
        public var heySensitivity: Float = 0.5
        public var omiSensitivity: Float = 0.5
        public var heyEnabled = true
        /// Plain "Omi" (without hey/hi/okay). When off, only "Hey Omi" fires.
        public var omiEnabled = true
        /// Minimum time between two events.
        public var refractory: Duration = .milliseconds(1_500)
        /// Score margin below the threshold that still goes to `secondStage` (0 = only above threshold).
        public var secondStageMargin: Float = 0.15
        public var computeUnits: MLComputeUnits = .cpuOnly
        public init() {}
    }

    /// Optional confirm hook (e.g. ASR or voice ID). Called synchronously on the processing thread for
    /// every candidate at or above `threshold − secondStageMargin`; return false to veto. Without a hook,
    /// only candidates at or above the threshold fire.
    public typealias SecondStage = @Sendable (_ candidate: WakeEvent, _ recentAudio: [Float]) -> Bool

    private struct State {
        var configuration: Configuration
        var calibration: WakeCalibration?
        var secondStage: SecondStage?
        var stream: WakeFeatureStream? = WakeFeatureStream()
        var embedding: SpeechEmbedding?
        var head: WakeHead?
        var embeddings: [Float] = []       // ring of the last `window` embeddings (oldest first)
        var embeddingCount = 0
        var recentScores: [[Float]] = []   // last `smoothing` raw score vectors
        var lastEventEnd: Int64 = .min
        var base: Int64 = 0                // caller index of stream sample 0
        var expectedNext: Int64?
        var fed: Int64 = 0                 // samples fed since reset
        var history: [Float] = []          // last ~2 s of audio for the second stage
        var lastScores: [Float] = [0, 0]
    }

    private let state: Mutex<State>
    private let embeddingURL: URL?
    private let headSpec: WakeHeadSpec
    private let headWeights: Data
    public let modelVersion: Int
    /// Scores are averaged over this many 80 ms steps (model card).
    public var smoothing: Int { headSpec.smoothing }

    /// Loads the bundled model card (cheap); the Core ML model loads on first use or `load()`.
    public convenience init(configuration: Configuration = Configuration()) throws {
        guard let emb = Bundle.module.url(forResource: "WakeEmbedding", withExtension: "mlmodelc"),
              let spec = Bundle.module.url(forResource: "WakeHead", withExtension: "json"),
              let weights = Bundle.module.url(forResource: "WakeHead", withExtension: "bin")
        else { throw WakeWordError.missingResource("OmiWake model resources") }
        try self.init(embeddingModel: emb, headSpec: spec, headWeights: weights, configuration: configuration)
    }

    public init(embeddingModel: URL, headSpec: URL, headWeights: URL, configuration: Configuration = Configuration()) throws {
        let spec = try JSONDecoder().decode(WakeHeadSpec.self, from: Data(contentsOf: headSpec))
        self.headSpec = spec
        self.headWeights = try Data(contentsOf: headWeights)
        self.embeddingURL = embeddingModel
        self.modelVersion = spec.version
        _ = try WakeHead(spec: spec, weights: self.headWeights)   // validate now, fail early
        state = Mutex(State(configuration: configuration))
    }

    // MARK: Lifecycle

    public var isLoaded: Bool { state.withLock { $0.embedding != nil } }

    /// Loads the Core ML model now (otherwise on the first `process`). ~10–30 ms.
    public func load() throws {
        try state.withLock { try ensureLoaded(&$0) }
    }

    /// Frees the Core ML model and buffers; the next `process` reloads it.
    public func unload() {
        state.withLock {
            $0.embedding = nil
            $0.head = nil
            resetStream(&$0)
        }
    }

    /// Forgets buffered audio (call after a gap in the input). Keeps calibration and settings.
    public func reset() { state.withLock { resetStream(&$0) } }

    public var configuration: Configuration {
        get { state.withLock { $0.configuration } }
        set { state.withLock { $0.configuration = newValue } }
    }

    public var calibration: WakeCalibration? {
        get { state.withLock { $0.calibration } }
        set { state.withLock { $0.calibration = newValue } }
    }

    public func setSecondStage(_ hook: SecondStage?) { state.withLock { $0.secondStage = hook } }

    /// Latest raw scores (omi, hey), for a "Test it" meter.
    public var lastScores: (omi: Float, hey: Float) { state.withLock { ($0.lastScores[0], $0.lastScores[1]) } }

    /// Thresholds currently in force (from sensitivity), before owner calibration.
    public func thresholds() -> (omi: Float, hey: Float) {
        let c = configuration
        return (threshold(\.omi, c.omiSensitivity), threshold(\.hey, c.heySensitivity))
    }

    // MARK: Streaming

    /// Feeds samples that continue the stream. Event indices count samples fed since the last reset.
    public func process(_ samples16k: [Float]) -> WakeEvent? {
        state.withLock { s in
            feed(&s, samples16k, start: s.base + s.fed)
        }
    }

    /// Feeds a frame from `AudioProcessingActor`; event indices are ring-buffer indices, and a
    /// discontinuity (dropped audio) resets the stream.
    public func process(_ frame: AudioFrame) -> WakeEvent? {
        state.withLock { s in
            if frame.discontinuity || (s.expectedNext.map { $0 != frame.startIndex } ?? true) {
                resetStream(&s)
                s.base = frame.startIndex
            }
            return feed(&s, frame.samples, start: frame.startIndex)
        }
    }

    // MARK: Calibration

    /// Adapts to the owner from 3–5 onboarding recordings of "Omi" / "Hey Omi" (16 kHz mono, ~1–3 s each).
    /// Stores voice templates and owner thresholds: windows that look like the owner's own wake phrase
    /// fire at a lower score, everything else keeps the global threshold (so false accepts barely move).
    /// Also applies the result to this model. Throws `noUsableSamples` if nothing scored at all.
    @discardableResult
    public func calibrate(with ownerSamples: [[Float]]) throws -> WakeCalibration {
        var peaks: [Float] = [], templates: [[Float]] = [], heyPeaks: [Float] = []
        for clip in ownerSamples where clip.count >= 4_000 {
            // 1.5 s lead-in and 0.6 s tail of near-silence so the phrase sits where it would live.
            var rng = SplitMix(seed: UInt64(clip.count))
            let pad = { (n: Int) in (0..<n).map { _ in Float(rng.gaussian()) * 1e-4 } }
            let steps = try trace(pad(24_000) + clip + pad(9_600))
            guard let best = steps.max(by: { $0.scores[0] < $1.scores[0] }), best.scores[0] > 0.02, !best.template.isEmpty else { continue }
            peaks.append(best.scores[0])
            heyPeaks.append(best.scores[1])
            templates.append(Self.normalized(best.template))
        }
        guard !templates.isEmpty else { throw WakeWordError.noUsableSamples }
        // Leave-one-out similarity between owner recordings sets how close a live window must be.
        var loo: [Float] = []
        for (i, t) in templates.enumerated() {
            let others = templates.enumerated().filter { $0.offset != i }.map(\.element)
            if let m = others.map({ Self.dot(t, $0) }).max() { loo.append(m) }
        }
        let similarity = loo.isEmpty ? 0.9 : max(0.75, min(0.95, (loo.min() ?? 0.9) - 0.05))
        let base = thresholds()
        let floorOmi = max(0.08, base.omi * 0.35), floorHey = max(0.08, base.hey * 0.35)
        let lowOmi = min(base.omi, max(floorOmi, (peaks.min() ?? base.omi) * 0.6))
        let lowHey = min(base.hey, max(floorHey, (heyPeaks.max() ?? 0) > base.hey * 0.5 ? (heyPeaks.min() ?? base.hey) * 0.6 : base.hey))
        let cal = WakeCalibration(ownerThresholdOmi: lowOmi, ownerThresholdHey: lowHey, templates: templates,
                                  templateSimilarity: similarity, ownerPeaks: peaks)
        calibration = cal
        return cal
    }

    /// Scores for every 80 ms step of `audio` on a fresh stream (does not touch the live stream).
    /// Used by calibration, tests and a "Test it" meter.
    public func trace(_ audio: [Float]) throws -> [(scores: [Float], template: [Float], endSample: Int64)] {
        var probe = State(configuration: configuration)
        try ensureLoaded(&probe)
        var out: [(scores: [Float], template: [Float], endSample: Int64)] = []
        var stream = WakeFeatureStream()
        var i = 0
        while i < audio.count {
            let chunk = Array(audio[i..<min(i + 1_280, audio.count)])
            i += chunk.count
            try stream.push(chunk) { mel, end in
                if let (scores, template) = try step(&probe, mel) { out.append((scores, template, end)) }
            }
        }
        return out
    }

    // MARK: Internals

    private func ensureLoaded(_ s: inout State) throws {
        if s.embedding == nil {
            guard let url = embeddingURL else { throw WakeWordError.missingResource("WakeEmbedding") }
            s.embedding = try SpeechEmbedding(url: url, computeUnits: s.configuration.computeUnits)
        }
        if s.head == nil { s.head = try WakeHead(spec: headSpec, weights: headWeights) }
    }

    private func resetStream(_ s: inout State) {
        s.stream?.reset()
        s.embeddings.removeAll(keepingCapacity: true)
        s.embeddingCount = 0
        s.recentScores.removeAll()
        s.history.removeAll(keepingCapacity: true)
        s.expectedNext = nil
        s.base = 0
        s.fed = 0
        s.lastEventEnd = .min
    }

    private func feed(_ s: inout State, _ samples: [Float], start: Int64) -> WakeEvent? {
        guard !samples.isEmpty else { return nil }
        if (try? ensureLoaded(&s)) == nil { return nil }
        s.expectedNext = start + Int64(samples.count)
        s.fed += Int64(samples.count)
        s.history.append(contentsOf: samples)
        if s.history.count > 40_000 { s.history.removeFirst(s.history.count - 32_000) }
        var event: WakeEvent?
        let base = s.base
        var stream = s.stream.take() ?? WakeFeatureStream()   // moved out (no copy) so the closure may mutate `s`
        stream.push(samples) { mel, endSample in
            guard event == nil, let (scores, template) = (try? step(&s, mel)) ?? nil else { return }
            event = decide(&s, scores: scores, template: template, end: base + endSample)
        }
        s.stream = stream
        return event
    }

    /// Embeds one mel window, updates the embedding ring, runs the head. Nil until 16 embeddings exist.
    private func step(_ s: inout State, _ mel: UnsafePointer<Float>) throws -> ([Float], [Float])? {
        guard let embedding = s.embedding, s.head != nil else { return nil }
        let d = headSpec.embeddingDim, w = headSpec.window
        if s.embeddings.count != w * d { s.embeddings = [Float](repeating: 0, count: w * d) }
        try s.embeddings.withUnsafeMutableBufferPointer { e in
            let base = e.baseAddress!
            base.update(from: base + d, count: (w - 1) * d)
            try embedding.embed(mel, into: base + (w - 1) * d)
        }
        s.embeddingCount += 1
        guard s.embeddingCount >= w else { return nil }
        var template: [Float] = []
        let raw = s.embeddings.withUnsafeBufferPointer { e in s.head!.run(e.baseAddress!, template: &template) }
        s.recentScores.append(raw)
        if s.recentScores.count > max(1, headSpec.smoothing) { s.recentScores.removeFirst() }
        var scores = [Float](repeating: 0, count: raw.count)
        for r in s.recentScores { for k in 0..<raw.count { scores[k] += r[k] / Float(s.recentScores.count) } }
        s.lastScores = scores
        return (scores, template)
    }

    private func decide(_ s: inout State, scores: [Float], template: [Float], end: Int64) -> WakeEvent? {
        let c = s.configuration
        let refractorySamples = Int64(c.refractory.components.seconds * 16_000) + Int64(c.refractory.components.attoseconds / 62_500_000_000_000)
        guard s.lastEventEnd == .min || end - s.lastEventEnd >= refractorySamples else { return nil }
        var tOmi = threshold(\.omi, c.omiSensitivity), tHey = threshold(\.hey, c.heySensitivity)
        var viaCalibration = false
        if let cal = s.calibration, !cal.templates.isEmpty, scores[0] >= min(cal.ownerThresholdOmi, cal.ownerThresholdHey),
           scores[0] < tOmi || scores[1] < tHey {
            let t = Self.normalized(template)
            let sim = cal.templates.map { Self.dot(t, $0) }.max() ?? 0
            if sim >= cal.templateSimilarity {
                if scores[0] < tOmi, scores[0] >= cal.ownerThresholdOmi { tOmi = cal.ownerThresholdOmi; viaCalibration = true }
                if scores[1] < tHey, scores[1] >= cal.ownerThresholdHey { tHey = cal.ownerThresholdHey; viaCalibration = true }
            }
        }
        let margin = s.secondStage == nil ? 0 : c.secondStageMargin
        let phrase: WakePhrase, score: Float, threshold: Float
        if c.heyEnabled, scores[1] >= tHey - margin {
            (phrase, score, threshold) = (.heyOmi, scores[1], tHey)
        } else if c.omiEnabled, scores[0] >= tOmi - margin {
            (phrase, score, threshold) = (.omi, scores[0], tOmi)
        } else {
            return nil
        }
        let duration: Int64 = phrase == .heyOmi ? 13_600 : 8_800   // typical phrase length (0.85 s / 0.55 s)
        let event = WakeEvent(phrase: phrase, score: score, startSampleIndex: max(s.base, end - duration - 1_600),
                              endSampleIndex: end, viaCalibration: viaCalibration)
        if let hook = s.secondStage {
            if !hook(event, Array(s.history.suffix(32_000))) { return nil }
        } else if score < threshold {
            return nil
        }
        s.lastEventEnd = end
        return event
    }

    private func threshold(_ key: KeyPath<WakeHeadSpec.Operating, Float>, _ sensitivity: Float) -> Float {
        let rows = headSpec.operating.sorted { $0.sensitivity < $1.sensitivity }
        guard let first = rows.first, let last = rows.last else { return 0.5 }
        let x = min(max(sensitivity, 0), 1)
        if x <= first.sensitivity { return first[keyPath: key] }
        if x >= last.sensitivity { return last[keyPath: key] }
        for (a, b) in zip(rows, rows.dropFirst()) where x <= b.sensitivity {
            let t = (x - a.sensitivity) / max(b.sensitivity - a.sensitivity, 1e-6)
            return a[keyPath: key] + t * (b[keyPath: key] - a[keyPath: key])
        }
        return last[keyPath: key]
    }

    static func normalized(_ v: [Float]) -> [Float] {
        let n = v.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return n > 0 ? v.map { $0 / n } : v
    }

    static func dot(_ a: [Float], _ b: [Float]) -> Float {
        var s: Float = 0
        for i in 0..<min(a.count, b.count) { s += a[i] * b[i] }
        return s
    }
}

/// Deterministic noise for calibration padding.
struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func gaussian() -> Double {
        let u1 = max(Double(next() >> 11) / Double(1 << 53), 1e-12), u2 = Double(next() >> 11) / Double(1 << 53)
        return (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
    }
}
