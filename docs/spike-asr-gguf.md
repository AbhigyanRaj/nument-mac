# Spike: Qwen3-ASR GGUF via transcribe.cpp (Handy's engine), 20 Nov 2026

Goal: run the same model, file and library as Handy (v0.10.0) inside Omi, and compare with the MLX 4-bit numbers in
`docs/spike-results.md`. **Result: it works with Command Line Tools only, is the new default final-ASR engine,
and fixes the two MLX problems (RAM, Hinglish quality). It is ~25–35% slower than MLX 4-bit.**

## How Handy runs it
- Handy `src-tauri/Cargo.toml` → crate `transcribe-cpp` (0.4.0 in Handy v0.10.0, 0.4.2 on main), feature `metal` on
  Apple Silicon. The crate binds **transcribe.cpp** (github.com/handy-computer/transcribe.cpp, **MIT**), a C/C++
  speech-to-text library on a vendored **ggml** (MIT; also vendors miniz and Silero VAD, both MIT).
- Model: `handy-computer/Qwen3-ASR-0.6B-gguf`, file `Qwen3-ASR-0.6B-Q8_0.gguf` (850,423,456 bytes, sha256
  `f081b2d5…acd8`, matches Handy's catalog). Weights licence Apache-2.0.
- Handy's run options for Qwen3 (default "Language detection: when needed"): model-native auto-detect (no language
  hint), default session params, `vocabulary` = the owner's custom words. Omi does the same; allowed languages
  `[en, hi]` only trigger a re-run with a `hi` hint if the output comes back in a third script (never happened on
  the fixtures).
- Model on this Mac: Handy's own `~/Library/Application Support/com.pais.handy/models` is empty; the file is in
  Handy's Hugging Face cache, `~/.cache/huggingface/hub/models--handy-computer--Qwen3-ASR-0.6B-gguf/snapshots/
  e4e16599b900eb0cb36e524514756bb92eb092b7/`. Omi uses an APFS clone of it (no extra disk) at
  `~/Library/Application Support/Omi/models/qwen3-asr-gguf/Qwen3-ASR-0.6B-Q8_0.gguf`.

## Build (no Xcode)
`Scripts/build-qwen-asr.sh`: clones transcribe.cpp **v0.4.2** (`275cd50d`), configures with CMake/Ninja (run via
`uvx` from PyPI when not installed — nothing is installed system-wide), `GGML_METAL=ON
GGML_METAL_EMBED_LIBRARY=ON` (shader *source* is embedded and compiled by Metal at runtime, so no `metal` tool is
needed), builds the static archives with `-j 2`, and force-loads them into one `build/qwen-asr/lib/libtranscribe.dylib`
(8.2 MB, arm64). Clean build: **99 s**, peak RSS of the build ~290 MB.

Swift side:
- `Sources/CTranscribe`: the vendored `transcribe.h` (v0.4.2) + a tiny C shim that **dlopens** the dylib and fills
  a typed function table (types come from the header via `__typeof__`, and struct sizes are checked against
  `transcribe_abi_struct_size`). OmiCore therefore builds and `make test` runs without the dylib, and the app pays
  0 MB until speech-to-text is first needed.
- `Sources/OmiASR/QwenGGUF.swift`: `actor QwenGGUF: FinalTranscriber, ModelLoading` on its own serial queue.
- `Scripts/bundle.sh` copies the dylib into `Omi.app/Contents/Frameworks` and signs it.
- ⚠️ **App entitlement needed:** with the hardened runtime and the self-signed "Omi Local Signing" identity (no Team
  ID), dlopen fails with "mapping process and mapped file (non-platform) have different Team IDs". Verified fix:
  add `com.apple.security.cs.disable-library-validation` = true to `App/Omi.entitlements`. Not done here (outside
  this change's scope). The ad-hoc signed debug path is unaffected.

## Measurements (M1 Air 8 GB, macOS 26.5, synthetic `say` fixtures, usual apps open, 55–60% memory free)
Release dylib, Swift debug test harness (`OMI_SLOW=1 … --filter QwenGGUF`), Metal backend ("MTL0"), p50 of 5 warm
runs, model already loaded. MLX column = `docs/spike-results.md`.

| clip | audio | GGUF Q8_0 Metal p50 | RTF | MLX 4-bit p50 | GGUF CPU-only | text (GGUF) |
|---|---|---|---|---|---|---|
| en-short-rishi | 2.5 s | **309 ms** | 0.12 | 236–257 ms | 569 ms | Open Slack and set volume to 30. |
| en-medium-rishi | 7.4 s | **594–667 ms** | 0.08–0.09 | 481–486 ms | 1,278 ms | What's on my calendar tomorrow morning? Also remind me to call the bank before lunch and check if Rahul replied. (WER 0) |
| en-long-tara | 22.1 s | **1,783–1,870 ms** | 0.08 | 1,489 ms | 4,049 ms | (WER 0) |
| hinglish-short-lekha | 2.2 s | 445–485 ms | 0.21 | 346–374 ms | 788 ms | कल सुबह 9 बजे का Reminder लगा दो (WER 0) |
| hinglish-short-rishi | 2.7 s | 496 ms | 0.19 | 341–363 ms | 1,224 ms | कल सुबह 9 बजे का Reminder लगातू |
| hinglish-medium-rishi | 6.3 s | 1,225–1,249 ms | 0.20 | 938–965 ms | 2,242 ms | माँ को WhatsApp पे बोलो में दस मिनट में आ रहा हूँ और सुखकुक को बोलो कि meeting शाम को है |
| hinglish-medium-lekha | 5.8 s | 1,310–1,344 ms | 0.23 | 898 ms | 2,089 ms | माँ को भाषण पे बोलो मैं दस मिनट में आ रहा हूँ और सकू को बोलो की मीटिंग शाम को है (WER 0.24) |
| hindi-long-lekha | 14.7 s | 3,199–3,327 ms | 0.22 | 2,646 ms | 6,338 ms | (WER 0.23, mostly spelling: काफी/काफ़ी, मां/माँ) |

Load and lifecycle (Metal):

| | GGUF | MLX 4-bit (spike) |
|---|---|---|
| First load ever after build (Metal compiles the embedded shaders) | 8.4 s, then first transcribe 0.78 s | 0.59 s + 4.5 s first transcribe |
| Load in a new process (OS Metal cache warm) | 0.20–1.15 s | 0.75 s |
| First transcribe after load (2.5 s clip) | 0.30–0.32 s (no extra warm-up) | 0.76 s |
| Reload in the same process after `unload()` | 0.12–0.65 s | — |
| First 7.4 s clip after ≥ 15 s idle | 0.77–1.14 s (weights re-wired) | — |
| …with `prewarm()` on activation (0.47 s, runs while the owner talks) | **0.655 s** (= warm) | — |

RAM:

| | GGUF Metal | GGUF CPU | MLX 4-bit (spike) |
|---|---|---|---|
| Process phys_footprint, loaded | 313–316 MB | 313 MB | ~71 MB (lazy) |
| **Lifetime peak footprint** | **341–349 MB** | 633 MB | **1.84–2.10 GB** |
| System-wide while busy | +1.0–1.4 GB **wired** (850 MB weights + KV cache + buffers) | weights as clean page cache (RSS 1.19 GB), 0 wired | footprint above + weights |
| Wired after idle (loaded) | ggml default: ~1.0 GB for 3 min; with Omi's 10 s keep-alive: **~0 after 15 s** | 0 | — |
| After `unload()` | footprint 51–78 MB (Metal device/library caches; was 11–13 MB before load); wired released within 0.5–10 s | 49 MB | 81–92 MB |

- The KV cache is pre-allocated at 2,048 tokens (est. ~230 MB f16) per session; it only grows (doubling) for audio over
  ~1.5 minutes, which Omi never sends (chunks ≤ 25 s).
- Weights are memory-mapped. Per-process footprint doesn't count them, but Metal **wires** them while in use, and
  ggml keeps them wired for `GGML_METAL_RESIDENCY_KEEP_ALIVE_S` (default 180 s) after the last run. Omi sets it to
  10 s (configurable), so idle weights become reclaimable page cache; `prewarm()` hides the re-wire cost.
  `GGML_METAL_NO_RESIDENCY=1` made no difference to wired memory while busy.
- Budget check (Step 2.13, RSS ≤ 900 MB): process footprint passes easily (343 MB). System-wide, the model costs
  ~1.2–1.4 GB while active and ~0.35 GB (+ reclaimable cache) when idle-loaded, vs ~2 GB for MLX 4-bit.

## Quality notes (synthetic voices only)
- English: identical to Core ML INT8 and MLX (WER 0 on medium/long; "30" vs "thirty" on short is ITN).
- Hindi/Hinglish: **same output as the Core ML INT8 run** in the speech spike (Devanagari + Latin loanwords:
  "माँ को WhatsApp पे बोलो … meeting शाम को है"), i.e. clearly better than MLX 4-bit ("माको व्वाट्सएप …", "मीठिं").
  Q8_0 behaves like the INT8 reference.
- Vocabulary works like Handy's custom words: with `terms: ["Sukku", …]` "सुखकुक" → "Sukku".
- Remaining errors are the voices' fault as much as the model's (Rishi reading Roman Hinglish: "लगातू" for "laga do";
  Lekha: "भाषण" for "WhatsApp"). Real owner clips + Handy side-by-side are still needed (Step 2.2).
- Language detection reported "en"/"hi" correctly; the foreign-script re-run never triggered.
- `Hinglish.romanize` (Cleanup.swift) has rough edges visible here: "लगा"→"lag", "शाम"→"sam", "हुई"→"hu'i".

## Verdict vs the Step 2.13 gate
- 8 s clip p50 ≤ 400 ms: **miss** (594–667 ms; MLX 4-bit also missed at ~485 ms). Mitigation already in the plan:
  incremental chunking at VAD pauses (Step 8.3) so only the last chunk is transcribed after the owner stops; 2–3 s
  command clips take ~0.3 s (English) / ~0.5 s (Hindi).
- Quality ≥ Handy: by construction (same model file, same library, same options).
- RAM: pass on process footprint; ~1.3 GB system-wide while active. Must not be co-resident with Kokoro.
- **Decision: use GGUF Q8_0 via transcribe.cpp as the final ASR engine.** MLX 4-bit (speech-swift) is not needed.
  Options if latency must drop later: Q6_K / Q5_K_M files from the same repo (smaller, likely faster decode, quality
  to verify), or Apple's partial for English-only turns (Step 8.4).

## Reproduce
```sh
Scripts/build-qwen-asr.sh                       # ~100 s, -j 2
cd Packages/OmiCore
OMI_SLOW=1 ../../Scripts/swift-test.sh -j 2 --filter QwenGGUF
# OMI_QWEN_CPU=1 (CPU backend), OMI_QWEN_RUNS=5, OMI_QWEN_IDLE_PROBE=1 (idle/wired/prewarm probe, +2 min)
```
