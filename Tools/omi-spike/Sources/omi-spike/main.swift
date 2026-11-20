import Foundation

// omi-spike — Phase 0 measurements (implementation.md Step 2). Speech subset:
//   omi-spike fetch     [asr|vad|tts|all]          download models (QWEN3_CACHE_DIR picks the cache root)
//   omi-spike qwen-asr  --dir <fixtures> [--runs 5] [--language English] [--context "…"] [--label cold|warm]
//                       [--decoder ane|gpu|cpu|all] [--encoder …] [--only clip1,clip2]
//                       [--variant mlx --model aufklarer/Qwen3-ASR-0.6B-MLX-4bit]   (needs Scripts/fetch-metallib.sh)
//   Models: python3 -I Scripts/fetch-models.py  (then export QWEN3_CACHE_DIR="$HOME/Library/Application Support/Omi/models")
//   omi-spike vad       --dir <fixtures>          Silero frame cost, Smart Turn window cost
//   omi-spike tts       [--engine kokoro|apple]
//   omi-spike apple-asr [--locale en-IN] --dir <fixtures> [--only <name>]
// Results print as tables and append JSON lines to build/spike/results.jsonl.

let argv = Array(CommandLine.arguments.dropFirst())
guard let cmd = argv.first else {
    print("usage: omi-spike fetch|qwen-asr|vad|tts|apple-asr [options]")
    exit(2)
}
let args = Args(Array(argv.dropFirst()))
setvbuf(stdout, nil, _IOLBF, 0)

do {
    switch cmd {
    case "fetch":
        let what = args.positional.first ?? "all"
        if what == "asr" || what == "all" { try await QwenSpike.fetch() }
        if what == "vad" || what == "all" { try await VADSpike.fetch() }
        if what == "tts" || what == "all" { try await TTSSpike.fetch() }
    case "qwen-asr":
        if args.string("variant", "coreml-int8").hasPrefix("mlx") { try await QwenMLXSpike.run(args) } else { try await QwenSpike.run(args) }
    case "vad": try await VADSpike.run(args)
    case "tts":
        if args.string("engine", "kokoro") == "apple" { try await TTSSpike.apple(args) } else { try await TTSSpike.kokoro(args) }
    case "apple-asr": try await AppleASRSpike.run(args)
    case "rss": print("footprint \(f1(RSS.footprintMB)) MB, peak \(f1(RSS.peakMB)) MB")
    default:
        print("unknown command \(cmd)")
        exit(2)
    }
} catch {
    print("error: \(error)")
    exit(1)
}
