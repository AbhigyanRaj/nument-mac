@preconcurrency import AVFAudio
import Foundation
import OmiFoundation
import Speech

/// Live on-device transcription with Apple's SpeechAnalyzer (implementation.md Step 8.2).
/// Used for the grey preview words and for v1 wake-phrase spotting. Final text comes from Qwen3-ASR.
public actor AppleLiveTranscriber {
    public struct Partial: Sendable, Equatable {
        public var text: String
        public var isFinal: Bool
    }

    private let locale: Locale
    /// DictationTranscriber is faster to first words and better on Roman Hinglish (spike, 20 Nov).
    private let useDictation: Bool
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var resultsTask: Task<Void, Never>?
    private let sourceFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)

    public init(locale: Locale = Locale(identifier: "en-IN"), useDictation: Bool = true) {
        self.locale = locale
        self.useDictation = useDictation
    }

    /// True if the on-device models for this locale are installed (or installs them): both the dictation model the
    /// live sessions use and the general transcriber. A fresh Mac often lacks en-IN, and without it Omi hears nothing.
    public static func ensureModel(locale: Locale = Locale(identifier: "en-IN")) async -> Bool {
        let t = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
        let d = DictationTranscriber(locale: locale, contentHints: [], transcriptionOptions: [.punctuation],
                                     reportingOptions: [.volatileResults], attributeOptions: [])
        let modules: [any SpeechModule] = [t, d]
        guard let req = try? await AssetInventory.assetInstallationRequest(supporting: modules) else { return true }   // nil = already installed
        do { try await req.downloadAndInstall(); return true } catch { return false }
    }

    /// Starts a session. `hints` (names, wake words, app/project names) bias recognition.
    public func start(hints: [String] = []) async throws -> AsyncStream<Partial> {
        await stop()
        let module: any SpeechModule
        let results: AsyncThrowingStream<Partial, any Error>
        if useDictation {
            let d = DictationTranscriber(locale: locale, contentHints: [], transcriptionOptions: [.punctuation],
                                         reportingOptions: [.volatileResults, .frequentFinalization], attributeOptions: [])
            module = d
            results = AsyncThrowingStream { cont in
                let task = Task { do { for try await r in d.results { cont.yield(Partial(text: String(r.text.characters), isFinal: r.isFinal)) }; cont.finish() } catch { cont.finish(throwing: error) } }
                cont.onTermination = { _ in task.cancel() }
            }
        } else {
            let t = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
            module = t
            results = AsyncThrowingStream { cont in
                let task = Task { do { for try await r in t.results { cont.yield(Partial(text: String(r.text.characters), isFinal: r.isFinal)) }; cont.finish() } catch { cont.finish(throwing: error) } }
                cont.onTermination = { _ in task.cancel() }
            }
        }
        let a = SpeechAnalyzer(modules: [module])
        if !hints.isEmpty {
            let ctx = AnalysisContext()
            ctx.contextualStrings = [.general: Array(hints.prefix(100))]
            try? await a.setContext(ctx)
        }
        guard let fmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]), let src = sourceFormat else {
            throw OmiError(.asrModelLoadFailed, underlying: "no audio format")
        }
        try await a.prepareToAnalyze(in: fmt)
        let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream()
        try await a.start(inputSequence: stream)
        analyzer = a; input = cont; targetFormat = fmt
        converter = AVAudioConverter(from: src, to: fmt)

        let (out, outCont) = AsyncStream<Partial>.makeStream()
        resultsTask = Task {
            do { for try await p in results { outCont.yield(p) } } catch {}
            outCont.finish()
        }
        return out
    }

    /// Feeds 16 kHz mono Float32 samples (from OmiAudio).
    public func feed(_ samples: [Float]) {
        guard let input, let converter, let src = sourceFormat, let dst = targetFormat, !samples.isEmpty,
              let inBuf = AVAudioPCMBuffer(pcmFormat: src, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
        inBuf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { p in
            if let base = p.baseAddress { inBuf.floatChannelData?[0].update(from: base, count: samples.count) }
        }
        if src == dst { input.yield(AnalyzerInput(buffer: inBuf)); return }
        let ratio = dst.sampleRate / src.sampleRate
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: dst, frameCapacity: AVAudioFrameCount(Double(samples.count) * ratio) + 32) else { return }
        var consumed = false
        var err: NSError?
        converter.convert(to: outBuf, error: &err) { _, status in
            if consumed { status.pointee = .noDataNow; return nil }
            consumed = true
            status.pointee = .haveData
            return inBuf
        }
        if err == nil, outBuf.frameLength > 0 { input.yield(AnalyzerInput(buffer: outBuf)) }
    }

    /// Ends the session and flushes final results.
    public func finish() async {
        input?.finish()
        input = nil
        try? await analyzer?.finalizeAndFinishThroughEndOfInput()
        await resultsTask?.value
        analyzer = nil; resultsTask = nil
    }

    public func stop() async {
        input?.finish()
        input = nil
        await analyzer?.cancelAndFinishNow()
        resultsTask?.cancel()
        analyzer = nil; resultsTask = nil
    }
}
