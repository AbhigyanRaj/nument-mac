import AVFoundation
import Foundation
import Speech

/// Apple SpeechAnalyzer + SpeechTranscriber live partials, fed from a WAV paced in real time
/// (100 ms buffers), so timings approximate a live microphone.
enum AppleASRSpike {
    final class Log: @unchecked Sendable {
        let lock = NSLock()
        var events: [(ms: Double, final: Bool, text: String)] = []
        func add(_ ms: Double, _ f: Bool, _ t: String) { lock.lock(); events.append((ms, f, t)); lock.unlock() }
        var snapshot: [(ms: Double, final: Bool, text: String)] { lock.lock(); defer { lock.unlock() }; return events }
    }

    static func run(_ args: Args) async throws {
        let localeID = args.string("locale", "en-IN")
        let locale = Locale(identifier: localeID)
        let installed = await SpeechTranscriber.installedLocales
        print("installed SpeechTranscriber locales: \(installed.map(\.identifier).sorted().joined(separator: ", "))")
        guard installed.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) else {
            throw SpikeError("\(localeID) not installed")
        }
        let dir = URL(fileURLWithPath: args.string("dir", "fixtures"))
        var fixtures = loadFixtures(dir: dir).filter { !$0.name.hasPrefix("turn-") }
        if let only = args.options["only"] { fixtures = fixtures.filter { $0.name.contains(only) } }

        var rows: [[String]] = []
        var json: [[String: Any]] = []
        for fx in fixtures {
            let r = try await analyze(fx, locale: locale, fast: args.flags.contains("fast"), dictation: args.string("module", "speech") == "dictation")
            rows.append([fx.name, f1(r.prepMs), f1(r.firstPartialMs), "\(r.partials)", f1(r.updateHz), f1(r.finalAfterEndMs), f3(wer(ref: fx.reference, hyp: r.text))])
            json.append(["clip": fx.name, "prepareMs": r.prepMs, "firstPartialAfterOnsetMs": r.firstPartialMs, "partials": r.partials,
                         "updatesPerSec": r.updateHz, "finalAfterEndMs": r.finalAfterEndMs, "text": r.text, "ref": fx.reference])
            print("  \(fx.name): \(r.text)")
        }
        table(["clip", "prepare ms", "1st partial ms (after onset)", "partials", "updates/s", "final after end ms", "WER"], rows)
        Results.append("apple-asr", ["locale": localeID, "fastResults": args.flags.contains("fast"), "module": args.string("module", "speech"), "clips": json, "peakMB": RSS.peakMB])
    }

    struct R { let prepMs, firstPartialMs: Double; let partials: Int; let updateHz, finalAfterEndMs: Double; let text: String }

    static func analyze(_ fx: Fixture, locale: Locale, fast: Bool, dictation: Bool) async throws -> R {
        let reporting: Set<SpeechTranscriber.ReportingOption> = fast ? [.volatileResults, .fastResults] : [.volatileResults]
        let speech = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: reporting, attributeOptions: [])
        let dict = DictationTranscriber(locale: locale, preset: .progressiveShortDictation)
        let module: any SpeechModule = dictation ? dict : speech
        let analyzer = SpeechAnalyzer(modules: [module])
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else { throw SpikeError("no format") }
        let (_, prepMs) = try await timedAsync { try await analyzer.prepareToAnalyze(in: format) }

        // Load + convert the fixture to the analyzer's format.
        let samples = try loadWav16kMono(fx.url)
        let onset = speechOnsetSeconds(samples)
        let src = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let conv = AVAudioConverter(from: src, to: format)!
        let chunk = 1600 // 100 ms
        var buffers: [AVAudioPCMBuffer] = []
        var i = 0
        while i < samples.count {
            let n = min(chunk, samples.count - i)
            let b = AVAudioPCMBuffer(pcmFormat: src, frameCapacity: AVAudioFrameCount(n))!
            b.frameLength = AVAudioFrameCount(n)
            samples.withUnsafeBufferPointer { b.floatChannelData![0].update(from: $0.baseAddress! + i, count: n) }
            let o = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(Double(n) * format.sampleRate / 16_000) + 16)!
            var fed = false
            var err: NSError?
            conv.convert(to: o, error: &err) { _, st in
                if fed { st.pointee = .noDataNow; return nil }
                fed = true; st.pointee = .haveData; return b
            }
            buffers.append(o)
            i += n
        }

        let log = Log()
        let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream()
        let t0 = ContinuousClock.now
        let msSince: @Sendable () -> Double = {
            let d = ContinuousClock.now - t0
            return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
        }
        let reader = Task {
            var finalText = ""
            if dictation {
                for try await res in dict.results {
                    let t = String(res.text.characters)
                    log.add(msSince(), res.isFinal, t)
                    if res.isFinal { finalText += t }
                }
            } else {
                for try await res in speech.results {
                    let t = String(res.text.characters)
                    log.add(msSince(), res.isFinal, t)
                    if res.isFinal { finalText += t }
                }
            }
            return finalText
        }
        try await analyzer.start(inputSequence: stream)
        for (k, b) in buffers.enumerated() {
            let due = t0 + .milliseconds(k * 100)
            try? await Task.sleep(until: due, clock: .continuous)
            cont.yield(AnalyzerInput(buffer: b))
        }
        let audioEndMs = Double(samples.count) / 16.0
        try? await Task.sleep(until: t0 + .milliseconds(Int(audioEndMs)), clock: .continuous)
        cont.finish()
        let endMark = msSince()
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        let text = try await reader.value
        let ev = log.snapshot
        let partials = ev.filter { !$0.final }
        let firstPartial = (partials.first?.ms ?? .nan) - onset * 1000
        let lastFinal = ev.filter(\.final).last?.ms ?? .nan
        let span = max(0.001, ((partials.last?.ms ?? 0) - (partials.first?.ms ?? 0)) / 1000)
        return R(prepMs: prepMs, firstPartialMs: firstPartial, partials: partials.count,
                 updateHz: Double(partials.count) / span, finalAfterEndMs: lastFinal - endMark, text: text)
    }
}
