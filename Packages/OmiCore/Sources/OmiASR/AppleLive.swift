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
    private var analyzer: SpeechAnalyzer?
    private var transcriber: SpeechTranscriber?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var resultsTask: Task<Void, Never>?
    private let sourceFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)

    public init(locale: Locale = Locale(identifier: "en-IN")) { self.locale = locale }

    /// True if the on-device model for this locale is installed (or installs it).
    public static func ensureModel(locale: Locale = Locale(identifier: "en-IN")) async -> Bool {
        let t = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
        let installed = await SpeechTranscriber.installedLocales.contains { $0.identifier(.bcp47) == locale.identifier(.bcp47) }
        if installed { return true }
        guard let req = try? await AssetInventory.assetInstallationRequest(supporting: [t]) else { return false }
        do { try await req.downloadAndInstall(); return true } catch { return false }
    }

    /// Starts a session. `hints` (names, wake words, app/project names) bias recognition.
    public func start(hints: [String] = []) async throws -> AsyncStream<Partial> {
        await stop()
        let t = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
        let a = SpeechAnalyzer(modules: [t])
        if !hints.isEmpty {
            let ctx = AnalysisContext()
            ctx.contextualStrings = [.general: Array(hints.prefix(100))]
            try? await a.setContext(ctx)
        }
        guard let fmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [t]), let src = sourceFormat else {
            throw OmiError(.asrModelLoadFailed, underlying: "no audio format")
        }
        try await a.prepareToAnalyze(in: fmt)
        let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream()
        try await a.start(inputSequence: stream)
        analyzer = a; transcriber = t; input = cont; targetFormat = fmt
        converter = AVAudioConverter(from: src, to: fmt)

        let (out, outCont) = AsyncStream<Partial>.makeStream()
        resultsTask = Task {
            do {
                for try await r in t.results {
                    outCont.yield(Partial(text: String(r.text.characters), isFinal: r.isFinal))
                }
            } catch {}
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
        analyzer = nil; transcriber = nil; resultsTask = nil
    }

    public func stop() async {
        input?.finish()
        input = nil
        await analyzer?.cancelAndFinishNow()
        resultsTask?.cancel()
        analyzer = nil; transcriber = nil; resultsTask = nil
    }
}
