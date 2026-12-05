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

    private let engine: any LiveEngine

    public init(locale: Locale = Locale(identifier: "en-IN"), useDictation: Bool = true) {
        if #available(macOS 26.0, *) { engine = ModernLiveEngine(locale: locale, useDictation: useDictation) }
        else { engine = LegacyLiveEngine(locale: locale) }
    }

    /// True if the on-device models for this locale are installed (or installs them). Before macOS 26 this asks
    /// for Speech Recognition access and checks the on-device recognizer.
    public static func ensureModel(locale: Locale = Locale(identifier: "en-IN")) async -> Bool {
        if #available(macOS 26.0, *) { return await ModernLiveEngine.ensureModel(locale: locale) }
        return await LegacyLiveEngine.ensureModel(locale: locale)
    }

    public func start(hints: [String] = []) async throws -> AsyncStream<Partial> { try await engine.start(hints: hints) }
    public func feed(_ samples: [Float]) async { await engine.feed(samples) }
    public func finish() async { await engine.finish() }
    public func stop() async { await engine.stop() }
}

protocol LiveEngine: Actor {
    func start(hints: [String]) async throws -> AsyncStream<AppleLiveTranscriber.Partial>
    func feed(_ samples: [Float])
    func finish() async
    func stop() async
}

/// macOS 14 and 15: SFSpeechRecognizer, on-device when the locale supports it.
actor LegacyLiveEngine: LiveEngine {
    private let locale: Locale
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var out: AsyncStream<AppleLiveTranscriber.Partial>.Continuation?
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)

    init(locale: Locale) { self.locale = locale }

    static func ensureModel(locale: Locale) async -> Bool {
        let status: SFSpeechRecognizerAuthorizationStatus = await withCheckedContinuation { c in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
        }
        guard status == .authorized, let r = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")) else { return false }
        return r.isAvailable
    }

    func start(hints: [String]) async throws -> AsyncStream<AppleLiveTranscriber.Partial> {
        await stop()
        guard let r = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")), r.isAvailable else {
            throw OmiError(.asrModelLoadFailed, underlying: "speech recognizer unavailable")
        }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.requiresOnDeviceRecognition = r.supportsOnDeviceRecognition
        req.addsPunctuation = true
        req.contextualStrings = Array(hints.prefix(100))
        let (stream, cont) = AsyncStream<AppleLiveTranscriber.Partial>.makeStream()
        task = r.recognitionTask(with: req) { result, error in
            if let result { cont.yield(.init(text: result.bestTranscription.formattedString, isFinal: result.isFinal)) }
            if error != nil || result?.isFinal == true { cont.finish() }
        }
        recognizer = r; request = req; out = cont
        return stream
    }

    func feed(_ samples: [Float]) {
        guard let request, let format, !samples.isEmpty,
              let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { p in if let b = p.baseAddress { buf.floatChannelData?[0].update(from: b, count: samples.count) } }
        request.append(buf)
    }

    func finish() async {
        request?.endAudio()
        // Final result arrives shortly after endAudio; give it a moment, then close.
        try? await Task.sleep(for: .milliseconds(600))
        out?.finish(); task = nil; request = nil; out = nil
    }

    func stop() async {
        task?.cancel(); request?.endAudio(); out?.finish()
        task = nil; request = nil; out = nil
    }
}

@available(macOS 26.0, *)
actor ModernLiveEngine: LiveEngine {
    private let locale: Locale
    /// DictationTranscriber is faster to first words and better on Roman Hinglish (spike, 20 Nov).
    private let useDictation: Bool
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var resultsTask: Task<Void, Never>?
    private let sourceFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)

    init(locale: Locale, useDictation: Bool) {
        self.locale = locale
        self.useDictation = useDictation
    }

    /// True if the on-device models for this locale are installed (or installs them): both the dictation model the
    /// live sessions use and the general transcriber. A fresh Mac often lacks en-IN, and without it Omi hears nothing.
    static func ensureModel(locale: Locale) async -> Bool {
        let t = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
        let d = DictationTranscriber(locale: locale, contentHints: [], transcriptionOptions: [.punctuation],
                                     reportingOptions: [.volatileResults], attributeOptions: [])
        let modules: [any SpeechModule] = [t, d]
        guard let req = try? await AssetInventory.assetInstallationRequest(supporting: modules) else { return true }   // nil = already installed
        do { try await req.downloadAndInstall(); return true } catch { return false }
    }

    /// Starts a session. `hints` (names, wake words, app/project names) bias recognition.
    func start(hints: [String] = []) async throws -> AsyncStream<AppleLiveTranscriber.Partial> {
        await stop()
        let module: any SpeechModule
        let results: AsyncThrowingStream<AppleLiveTranscriber.Partial, any Error>
        if useDictation {
            let d = DictationTranscriber(locale: locale, contentHints: [], transcriptionOptions: [.punctuation],
                                         reportingOptions: [.volatileResults, .frequentFinalization], attributeOptions: [])
            module = d
            results = AsyncThrowingStream { cont in
                let task = Task { do { for try await r in d.results { cont.yield(AppleLiveTranscriber.Partial(text: String(r.text.characters), isFinal: r.isFinal)) }; cont.finish() } catch { cont.finish(throwing: error) } }
                cont.onTermination = { _ in task.cancel() }
            }
        } else {
            let t = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
            module = t
            results = AsyncThrowingStream { cont in
                let task = Task { do { for try await r in t.results { cont.yield(AppleLiveTranscriber.Partial(text: String(r.text.characters), isFinal: r.isFinal)) }; cont.finish() } catch { cont.finish(throwing: error) } }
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

        let (out, outCont) = AsyncStream<AppleLiveTranscriber.Partial>.makeStream()
        resultsTask = Task {
            do { for try await p in results { outCont.yield(p) } } catch {}
            outCont.finish()
        }
        return out
    }

    /// Feeds 16 kHz mono Float32 samples (from OmiAudio).
    func feed(_ samples: [Float]) {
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
    func finish() async {
        input?.finish()
        input = nil
        try? await analyzer?.finalizeAndFinishThroughEndOfInput()
        await resultsTask?.value
        analyzer = nil; resultsTask = nil
    }

    func stop() async {
        input?.finish()
        input = nil
        await analyzer?.cancelAndFinishNow()
        resultsTask?.cancel()
        analyzer = nil; resultsTask = nil
    }
}
