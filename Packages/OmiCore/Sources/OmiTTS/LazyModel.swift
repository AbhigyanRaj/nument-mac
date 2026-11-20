@preconcurrency import AVFoundation
import Foundation
import Synchronization

/// Loads a model on first use and unloads it after `idleTimeout` without synthesis (8 GB Mac: only the voice in
/// use stays in memory). Concurrent callers share one load.
final class LazyModel<Model: Sendable>: Sendable {
    private struct State {
        var task: Task<Model, any Error>?
        var inFlight = 0
        var generation = 0
        var lastUse = ContinuousClock.now
    }
    private let state = Mutex(State())
    let idleTimeout: Duration
    private let load: @Sendable () async throws -> Model
    private let release: @Sendable (Model) async -> Void

    init(idleTimeout: Duration, load: @escaping @Sendable () async throws -> Model,
         release: @escaping @Sendable (Model) async -> Void) {
        self.idleTimeout = idleTimeout
        self.load = load
        self.release = release
    }

    var isLoaded: Bool { state.withLock { $0.task != nil } }

    /// The model, loading it if needed. Balance with `done()`.
    func acquire() async throws -> Model {
        let task = state.withLock { st -> Task<Model, any Error> in
            st.inFlight += 1
            st.lastUse = .now
            if let t = st.task { return t }
            let load = self.load
            let t = Task { try await load() }
            st.task = t
            return t
        }
        do {
            return try await task.value
        } catch {
            state.withLock { st in
                st.inFlight -= 1
                if st.task == task { st.task = nil }
            }
            throw error
        }
    }

    /// Ends one use; schedules the idle unload.
    func done() {
        let generation = state.withLock { st -> Int in
            st.inFlight = max(st.inFlight - 1, 0)
            st.lastUse = .now
            st.generation += 1
            return st.generation
        }
        let timeout = idleTimeout
        Task.detached(priority: .utility) { [weak self] in
            try? await Task.sleep(for: timeout)
            await self?.unloadIfIdle(generation: generation)
        }
    }

    private func unloadIfIdle(generation: Int) async {
        let task = state.withLock { st -> Task<Model, any Error>? in
            guard st.generation == generation, st.inFlight == 0 else { return nil }
            defer { st.task = nil }
            return st.task
        }
        if let task, let model = try? await task.value { await finish(model) }
    }

    /// Unloads now (voice switched away, pack deleted). Running syntheses keep their reference.
    func unload() async {
        let task = state.withLock { st -> Task<Model, any Error>? in
            st.generation += 1
            defer { st.task = nil }
            return st.task
        }
        if let task, let model = try? await task.value { await finish(model) }
    }

    /// Releases the model. Measured on the M1: the first unload returns the process to its baseline; after a
    /// reload, Core ML/Metal keep ~0.5 GB of caches in-process (flat across further cycles, not a leak).
    private func finish(_ model: Model) async {
        await release(model)
    }
}

/// Converts model output (Float32 mono at the model's rate) to the speech node's format.
final class PCMResampler: @unchecked Sendable {
    let inFormat: AVAudioFormat
    let outFormat: AVAudioFormat
    private let converter: AVAudioConverter?

    init(from inputRate: Double, to outputRate: Double) {
        inFormat = AudioFormatFactory.monoFloat(sampleRate: inputRate)
        outFormat = AudioFormatFactory.monoFloat(sampleRate: outputRate)
        converter = inputRate == outputRate ? nil : AVAudioConverter(from: inFormat, to: outFormat)
    }

    func convert(_ samples: [Float]) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty,
              let input = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(samples.count))
        else { return nil }
        input.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in input.floatChannelData?[0].update(from: src.baseAddress!, count: samples.count) }
        guard let converter else { return input }
        let ratio = outFormat.sampleRate / inFormat.sampleRate
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: AVAudioFrameCount(Double(samples.count) * ratio) + 64)
        else { return nil }
        nonisolated(unsafe) var fed = false
        var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return input
        }
        return err == nil && out.frameLength > 0 ? out : nil
    }
}

/// Sentence splitting for engines that render a whole input at once (Kokoro, Supertonic): each sentence is
/// synthesized and played as soon as it's ready, so first audio waits for one sentence, not the reply.
enum SentenceSplitter {
    /// Splits after . ! ? … ; : when followed by a space, keeping very short pieces glued to the next one.
    static func split(_ text: String, minChars: Int = 12) -> [String] {
        var out: [String] = []
        var current = ""
        let chars = Array(text)
        for (i, c) in chars.enumerated() {
            current.append(c)
            let enders: Set<Character> = [".", "!", "?", "…", ";", ":", "।", "॥"]
            let next = i + 1 < chars.count ? chars[i + 1] : " "
            if enders.contains(c), next == " " || next == "\n" {
                let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                // Keep "Dr." from ending a sentence, and glue very short pieces ("Okay.") to the next one.
                if trimmed.count >= minChars, !Self.isAbbreviation(trimmed) {
                    out.append(trimmed)
                    current = ""
                }
            }
        }
        let rest = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rest.isEmpty {
            if rest.count < minChars / 2, let last = out.popLast() { out.append(last + " " + rest) } else { out.append(rest) }
        }
        return out
    }

    private static func isAbbreviation(_ s: String) -> Bool {
        let last = s.split(separator: " ").last.map(String.init)?.lowercased() ?? ""
        return ["mr.", "mrs.", "ms.", "dr.", "st.", "vs.", "e.g.", "i.e."].contains(last)
    }
}
