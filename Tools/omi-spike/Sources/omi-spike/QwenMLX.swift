import AudioCommon
import Foundation
import Qwen3ASR

/// Qwen3-ASR-0.6B MLX 4-bit (GPU) via speech-swift.
/// Needs `mlx.metallib` next to the binary. CLT has no Metal compiler, so it is taken from the
/// PyPI `mlx-metal` wheel whose version matches mlx-swift's MLX core (0.31.1): see Scripts/fetch-metallib.sh.
enum QwenMLXSpike {
    static func run(_ args: Args) async throws {
        let dir = URL(fileURLWithPath: args.string("dir", "fixtures"))
        let runs = args.int("runs", 3)
        let label = args.string("label", "")
        let modelId = args.string("model", "aufklarer/Qwen3-ASR-0.6B-MLX-4bit")
        let only = args.options["only"]?.split(separator: ",").map(String.init)
        let fixtures = loadFixtures(dir: dir).filter { fx in
            !fx.name.hasPrefix("turn-") && (only == nil || only!.contains { fx.name.contains($0) })
        }
        let rss0 = RSS.footprintMB, sys0 = RSS.systemUsedMB
        let (loaded, loadMs) = try await timedAsync { try await Qwen3ASRModel.fromPretrained(modelId: modelId, offlineMode: true) }
        var model: Qwen3ASRModel? = loaded
        let rssLoaded = RSS.footprintMB, sysLoaded = RSS.systemUsedMB
        let warmAudio = try loadWav16kMono(fixtures[0].url)
        let (_, warmMs) = try timed { _ = try model!.transcribeThrowing(audio: warmAudio, sampleRate: 16_000) }
        print("[\(modelId)] load \(f1(loadMs)) ms (\(label)), first transcribe (warm-up) \(f1(warmMs)) ms, footprint \(f1(rss0))→\(f1(rssLoaded)) MB, system used Δ \(f1(sysLoaded - sys0)) MB")

        var rows: [[String]] = []
        var json: [[String: Any]] = []
        for fx in fixtures {
            let audio = try loadWav16kMono(fx.url)
            let dur = Double(audio.count) / 16_000
            var text = ""
            var times: [Double] = []
            for _ in 0..<runs {
                let (t, ms) = try autoreleasepool { try timed { try model!.transcribeThrowing(audio: audio, sampleRate: 16_000) } }
                text = t; times.append(ms)
            }
            let s = Stats(times)
            let w = wer(ref: fx.reference, hyp: text)
            rows.append([fx.name, f1(dur), f1(times[0]), f1(s.p50), f1(s.p95), f3(s.p50 / 1000 / dur), f3(w)])
            json.append(["clip": fx.name, "durS": dur, "p50Ms": s.p50, "p95Ms": s.p95, "wer": w, "text": text])
            print("  \(fx.name): \(text)")
        }
        table(["clip", "dur s", "1st ms", "p50 ms", "p95 ms", "RTF", "WER"], rows)

        var ctxRows: [[String]] = []
        let ctx = args.string("context", "Names: Sukku, nument, Veraawell, Rahul, Figma, WhatsApp, Spotify.")
        for fx in fixtures where fx.name.contains("hinglish-medium") {
            let audio = try loadWav16kMono(fx.url)
            let (t, ms) = try timed { try model!.transcribeThrowing(audio: audio, sampleRate: 16_000, options: Qwen3DecodingOptions(context: ctx)) }
            ctxRows.append([fx.name, f1(ms), t])
        }
        if !ctxRows.isEmpty { print("\nwith context:"); table(["clip", "ms", "text"], ctxRows) }

        let peak = RSS.peakMB
        model?.unload()
        model = nil
        try? await Task.sleep(for: .seconds(2))
        let rssUnloaded = RSS.footprintMB
        print("footprint loaded \(f1(rssLoaded)) MB, lifetime peak \(f1(peak)) MB, after unload \(f1(rssUnloaded)) MB; system used Δ after unload \(f1(RSS.systemUsedMB - sys0)) MB")
        Results.append("qwen-asr", ["variant": modelId, "label": label, "loadMs": loadMs, "firstTranscribeMs": warmMs,
                                    "rssLoadedMB": rssLoaded, "rssPeakMB": peak, "rssAfterUnloadMB": rssUnloaded, "clips": json])
    }
}
