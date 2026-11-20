import AudioCommon
import CoreML
import Foundation
import Qwen3ASR

/// Qwen3-ASR-0.6B, Core ML INT8 (aufklarer/Qwen3-ASR-CoreML) via speech-swift.
/// Uses only the MLX-free path (no mlx.metallib without Xcode's Metal toolchain).
enum QwenSpike {
    static let tokenizerRepo = "aufklarer/Qwen3-ASR-0.6B-MLX-4bit"

    static func fetch() async throws {
        let sw = Stopwatch()
        let repo = CoreMLASREncoder.defaultModelId
        let dir = try HuggingFaceDownloader.getCacheDirectory(for: repo)
        try await HuggingFaceDownloader.downloadWeights(
            modelId: repo, to: dir,
            additionalFiles: ["encoder.mlmodelc/**", "embedding.mlmodelc/**", "decoder_part1.mlmodelc/**",
                              "decoder_part2.mlmodelc/**", "config.json"])
        let tdir = try HuggingFaceDownloader.getCacheDirectory(for: tokenizerRepo)
        try await HuggingFaceDownloader.downloadWeights(
            modelId: tokenizerRepo, to: tdir,
            additionalFiles: ["vocab.json", "merges.txt", "tokenizer_config.json"])
        print("downloaded Qwen3-ASR Core ML + tokenizer in \(f1(sw.ms / 1000)) s → \(dir.path)")
    }

    static func units(_ s: String?, _ d: MLComputeUnits) -> MLComputeUnits {
        switch s { case "ane": .cpuAndNeuralEngine; case "gpu": .cpuAndGPU; case "cpu": .cpuOnly; case "all": .all; default: d }
    }

    /// Local load only (no Hub manifest round trip inside the timed region).
    static func load(_ args: Args) throws -> CoreMLASRModel {
        let dir = try HuggingFaceDownloader.getCacheDirectory(for: CoreMLASREncoder.defaultModelId)
        let enc = try CoreMLASREncoder.load(from: dir, computeUnits: units(args.options["encoder"], .all))
        let dec = try CoreMLTextDecoder.load(from: dir, computeUnits: units(args.options["decoder"], .cpuAndNeuralEngine))
        return CoreMLASRModel(encoder: enc, decoder: dec)
    }

    struct Run { let text: String; let lang: String; let ms: Double; let melMs: Double; let encMs: Double; let prefillMs: Double; let decMs: Double; let tokens: Int }

    /// Mirrors CoreMLASRModel.transcribeWithoutMLX, adding an optional context (system prompt)
    /// for vocabulary biasing and per-stage timings.
    static func transcribe(_ model: CoreMLASRModel, tok: Qwen3Tokenizer, audio: [Float],
                           language: String?, context: String?) throws -> Run {
        // Core ML outputs are autoreleased; a CLI never drains the pool on its own.
        try autoreleasepool { try transcribeInner(model, tok: tok, audio: audio, language: language, context: context) }
    }

    static func transcribeInner(_ model: CoreMLASRModel, tok: Qwen3Tokenizer, audio: [Float],
                                language: String?, context: String?) throws -> Run {
        let T = Qwen3ASRTokens.self
        let total = Stopwatch()
        let (mel, melMs) = timed { model.featureExtractor.processRaw(audio, sampleRate: 16_000) }
        let (encoded, encMs) = try timed { try model.encoder.encode(melData: mel.data, melBins: mel.melBins, timeFrames: mel.timeFrames) }
        let pre = Stopwatch()
        model.decoder.resetCache()
        var prefix: [Int32] = [T.imStartTokenId, T.systemTokenId, T.newlineTokenId].map { Int32($0) }
        if let context, !context.isEmpty { prefix += tok.encode(context).map { Int32($0) } }
        prefix += [T.imEndTokenId, T.newlineTokenId, T.imStartTokenId, T.userTokenId, T.newlineTokenId, T.audioStartTokenId].map { Int32($0) }
        var suffix: [Int32] = [T.audioEndTokenId, T.imEndTokenId, T.newlineTokenId, T.imStartTokenId, T.assistantTokenId, T.newlineTokenId].map { Int32($0) }
        if let language { suffix += tok.encode("language \(language)").map { Int32($0) }; suffix.append(Int32(T.asrTextTokenId)) }

        var logits = try model.decoder.decoderPrefillTokens(prefix)
        let flat = try model.decoder.audioEmbeddingsToFloatArray(encoded.embeddings, count: encoded.outputLength)
        var consumed = 0
        while consumed < encoded.outputLength {
            let n = min(model.decoder.prefillBatchSize, encoded.outputLength - consumed)
            logits = try model.decoder.decoderPrefill(flatEmbeddings: flat, offset: consumed, realCount: n)
            consumed += n
        }
        logits = try model.decoder.decoderPrefillTokens(suffix)
        let prefillMs = pre.ms

        let dec = Stopwatch()
        var out: [Int32] = []
        var next = model.decoder.argmax(logits: logits)
        if next == Int32(T.imEndTokenId) { next = model.decoder.argmax(logits: logits, skipping: Int32(T.imEndTokenId)) }
        out.append(next)
        for _ in 1..<448 {
            if next == Int32(T.imEndTokenId) { break }
            next = try autoreleasepool {
                logits = try model.decoder.decoderStep(embedding: try model.decoder.embed(tokenId: next))
                return model.decoder.argmax(logits: logits)
            }
            out.append(next)
        }
        let decMs = dec.ms
        var raw = tok.decode(tokens: out.filter { $0 != Int32(T.imEndTokenId) }.map(Int.init))
        var lang = language ?? "?"
        if let r = raw.range(of: "<asr_text>") {
            let head = raw[..<r.lowerBound].trimmingCharacters(in: .whitespaces)
            if head.hasPrefix("language ") { lang = String(head.dropFirst("language ".count)) }
            raw = String(raw[r.upperBound...])
        }
        return Run(text: raw.trimmingCharacters(in: .whitespacesAndNewlines), lang: lang, ms: total.ms,
                   melMs: melMs, encMs: encMs, prefillMs: prefillMs, decMs: decMs, tokens: out.count)
    }

    static func run(_ args: Args) async throws {
        let dir = URL(fileURLWithPath: args.string("dir", "fixtures"))
        let runs = args.int("runs", 5)
        let label = args.string("label", "")
        let only = args.options["only"]?.split(separator: ",").map(String.init)
        let fixtures = loadFixtures(dir: dir).filter { fx in
            !fx.name.hasPrefix("turn-") && (only == nil || only!.contains { fx.name.contains($0) })
        }
        guard !fixtures.isEmpty else { throw SpikeError("no fixtures in \(dir.path)") }
        let language: String? = args.options["language"]

        let rss0 = RSS.footprintMB, sys0 = RSS.systemUsedMB
        let (loaded, loadMs) = try timed { try load(args) }
        var model: CoreMLASRModel? = loaded
        let rssLoaded = RSS.footprintMB, sysLoaded = RSS.systemUsedMB
        let (_, warmMs) = try timed { try model!.warmUp() }
        let tok = Qwen3Tokenizer()
        try tok.load(from: try HuggingFaceDownloader.getCacheDirectory(for: tokenizerRepo).appendingPathComponent("vocab.json"))
        print("load \(f1(loadMs)) ms (\(label)), warmUp \(f1(warmMs)) ms, footprint \(f1(rss0))→\(f1(rssLoaded)) MB, system used Δ \(f1(sysLoaded - sys0)) MB")

        var rows: [[String]] = []
        var perClip: [[String: Any]] = []
        for fx in fixtures {
            let audio = try loadWav16kMono(fx.url)
            let dur = Double(audio.count) / 16_000
            let first = try transcribe(model!, tok: tok, audio: audio, language: language, context: nil)
            var times: [Double] = []
            var last = first
            for _ in 0..<runs { last = try transcribe(model!, tok: tok, audio: audio, language: language, context: nil); times.append(last.ms) }
            let s = Stats(times)
            let w = wer(ref: fx.reference, hyp: first.text)
            rows.append([fx.name, f1(dur), f1(first.ms), f1(s.p50), f1(s.p95), f3(s.p50 / 1000 / dur),
                         f1(last.encMs), f1(last.prefillMs), f1(last.decMs), "\(last.tokens)", first.lang, f3(w)])
            perClip.append(["clip": fx.name, "durS": dur, "firstMs": first.ms, "p50Ms": s.p50, "p95Ms": s.p95,
                            "encMs": last.encMs, "prefillMs": last.prefillMs, "decodeMs": last.decMs, "tokens": last.tokens,
                            "lang": first.lang, "wer": w, "text": first.text, "ref": fx.reference])
            print("  \(fx.name): [\(first.lang)] \(first.text)")
        }
        table(["clip", "dur s", "1st ms", "p50 ms", "p95 ms", "RTF", "enc", "prefill", "decode", "tok", "lang", "WER"], rows)

        // Context biasing probe (🔬 2.3): names in the system prompt.
        let ctx = args.string("context", "Names: Sukku, nument, Veraawell, Rahul, Figma, WhatsApp, Spotify.")
        var ctxRows: [[String]] = []
        for fx in fixtures where fx.name.contains("hinglish-medium") || fx.name.contains("en-medium") {
            let audio = try loadWav16kMono(fx.url)
            let r = try transcribe(model!, tok: tok, audio: audio, language: language, context: ctx)
            ctxRows.append([fx.name, f1(r.ms), r.text])
            perClip.append(["clip": fx.name, "context": ctx, "ms": r.ms, "text": r.text])
        }
        print("\nwith context \"\(ctx)\":")
        table(["clip", "ms", "text"], ctxRows)

        let peak = RSS.peakMB
        let sysPeak = RSS.systemUsedMB
        model = nil
        try? await Task.sleep(for: .seconds(2))
        let rssUnloaded = RSS.footprintMB, sysUnloaded = RSS.systemUsedMB
        // In-process reload (Core ML caches compiled ANE plans on disk; this is the "hot" case).
        let (m2, reloadMs) = try timed { try load(args) }
        let (_, firstAfterReload) = try timed { _ = try transcribe(m2, tok: tok, audio: try loadWav16kMono(fixtures[0].url), language: language, context: nil) }
        print("""

        footprint: before \(f1(rss0)) MB, loaded \(f1(rssLoaded)) MB, lifetime peak \(f1(peak)) MB, after unload \(f1(rssUnloaded)) MB
        system used (wired+active+compressed): Δ at load \(f1(sysLoaded - sys0)) MB, Δ at end of runs \(f1(sysPeak - sys0)) MB, Δ after unload \(f1(sysUnloaded - sys0)) MB
        in-process reload \(f1(reloadMs)) ms, first transcribe after reload (no warmUp) \(f1(firstAfterReload)) ms
        """)
        Results.append("qwen-asr", ["variant": "coreml-int8", "label": label, "encoderUnits": args.string("encoder", "all"), "decoderUnits": args.string("decoder", "ane"), "loadMs": loadMs, "warmUpMs": warmMs,
                                    "reloadMs": reloadMs, "firstAfterReloadMs": firstAfterReload,
                                    "rssBeforeMB": rss0, "rssLoadedMB": rssLoaded, "rssPeakMB": peak, "rssAfterUnloadMB": rssUnloaded,
                                    "sysDeltaLoadMB": sysLoaded - sys0, "sysDeltaUnloadMB": sysUnloaded - sys0,
                                    "language": language ?? "auto", "clips": perClip])
    }
}
