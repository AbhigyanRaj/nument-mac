# Spike results

Baseline (20 Nov 2026): macOS 26.5 (25F71), arm64, 8 GB RAM, ~34 GB free, Swift 6.3.2 (CLT), no Xcode.
Apple Intelligence off. SpeechTranscriber locales: 30 incl. en-IN (installed), no Hindi.
Gateway: OpenAI /models 200 in 0.33 s, Gemini /models 200 in 0.30 s.

## Speech spike (Steps 2.3, 2.4, 2.5, 2.12), 20 Nov 2026

Tool: `Tools/omi-spike` (standalone SwiftPM package; `swift build -c release -j 2`, 340 s clean build with CLT only).
Raw JSON lines: `build/spike/results.jsonl` (gitignored). Models: `~/Library/Application Support/Omi/models/qwen3-speech/models/…`
(`python3 -I Tools/omi-spike/Scripts/fetch-models.py`, then run with `QWEN3_CACHE_DIR="$HOME/Library/Application Support/Omi/models"`).

**Caveats (read first)**
- **Synthetic audio only.** There are no owner recordings yet. The 12 fixtures in `Tools/omi-spike/fixtures/` (2.2–22 s) are macOS `say`
  voices: Rishi/Tara (en-IN) for English and Roman Hinglish, Lekha (hi-IN) for Devanagari Hindi/Hinglish. WER, Smart Turn
  accuracy and Hinglish behaviour are **indicative only**. Redo with the 60 real clips (Step 2.2) and compare with Handy.
- **Memory pressure:** every run had the usual apps open (Devin, Chrome, Claude), with 1.5–5 GB of swap in use. These are
  "daily reality" numbers, not best case.
- `phys_footprint` under-reports models whose weights are memory-mapped (Core ML on CPU/ANE, MLX safetensors). Example: the
  CPU-decoder Qwen run showed a 44 MB footprint while system-wide used memory (wired + active + compressed) rose ~870 MB.
  Where the two differ, both are given. Lifetime peak (`ledger_phys_footprint_peak`) is the most reliable number.

### Library verdict: speech-swift works without Xcode, with two workarounds
- `soniqo/speech-swift` @ `acc12681` (Apache-2.0) **compiles and links with Command Line Tools only**. Its `Qwen3ASR` and
  `SpeechVAD` targets import MLX, so mlx-swift (C++) gets compiled as well, which also works with CLT.
- **Workaround 1: `mlx.metallib`.** CLT has no Metal compiler (`xcrun metal` missing), so `make build` can't produce the MLX
  shader library. Core ML paths never evaluate MLX at runtime and work as is (`CoreMLASRModel.transcribeWithoutMLX`, Silero
  `.coreml`, Smart Turn, Kokoro). For MLX (GPU) paths, the prebuilt `mlx.metallib` (131 MB) from the PyPI `mlx-metal==0.31.1`
  wheel, which matches mlx-swift's MLX core 0.31.1, is copied next to the binary by `Tools/omi-spike/Scripts/fetch-metallib.sh`.
  This works: MLX Qwen3-ASR runs correctly with it. If MLX ships, `Omi.app` must bundle this file, and its version must be bumped
  in lockstep with mlx-swift.
- **Workaround 2: autorelease pool.** A CLI never drains the autorelease pool, so Core ML outputs piled up to 7 GB until each
  inference was wrapped in `autoreleasepool { }`. The app's model actors must do the same.
- FluidAudio (Apache-2.0) was checked and has **no Qwen3-ASR**. Keep it only as a voice-ID/diarization candidate (Step 2.7).
- Resolving speech-swift clones ~40 packages (hummingbird, swift-nio, WhisperKit, xgrammar, MCP SDK, …). That costs ~650 MB of
  SwiftPM cache and ~2 GB of `.build`, but only the targets we import are compiled.

### Qwen3-ASR-0.6B, Core ML INT8 (`aufklarer/Qwen3-ASR-CoreML`, 941 MB download + 4.5 MB tokenizer)
- **The M1's Neural Engine can't compile the decoder.** Under the library's default `.cpuAndNeuralEngine`, `decoder_part1.mlmodelc`
  fails with `ANECCompile() FAILED … error code: -14`. The encoder (`.all`) loads fine.
- The fallback compute units work, but autoregressive decoding costs **~170–200 ms per token on the GPU and on the CPU alike**:

| Decoder | clip | dur s | p50 ms | p95 ms | RTF | encoder ms | prefill ms | decode ms (tokens) |
|---|---|---|---|---|---|---|---|---|
| GPU | en-short | 2.5 | 3,142 | 3,166 | 1.28 | 71 | 693 | 2,377 (14) |
| GPU | en-medium | 7.4 | 5,657 | 5,689 | 0.76 | 139 | 686 | 4,773 (27) |
| GPU | en-long | 22.1 | 17,676 | 21,201 | 0.80 | 279 | 1,696 | 19,210 (80) |
| GPU | hinglish-short-lekha | 2.2 | 5,734 | 5,762 | 2.57 | 83 | 708 | 4,942 (26) |
| GPU | hinglish-medium-rishi | 6.3 | 15,113 | 15,306 | 2.40 | 123 | 752 | 13,950 (69) |
| GPU | hindi-long-lekha | 14.7 | 36,330 | 37,553 | 2.47 | 135 | 826 | 34,270 (190) |
| CPU | en-short | 2.5 | 2,905 | 2,919 | 1.18 | 60 | 821 | 2,038 (14) |
| CPU | en-medium | 7.4 | 5,408 | 5,466 | 0.73 | 60 | 523 | 4,882 (27) |

- Load: cold (first GPU load after download) 5.6 s + 2.7 s warm-up. Warm process: 2.9 s (GPU) or 5.9 s (CPU), + 0.7 s warm-up.
  In-process reload: 0.22 s.
- RAM, GPU decoder: footprint 747 MB loaded, **1,746 MB lifetime peak**, 970 MB after unload (Core ML/Metal keep their caches; the
  system-wide delta fell back to +172 MB). CPU decoder: footprint 44 MB, peak 233 MB, system-wide +0.87–1.06 GB.
- Quality on synthetic audio is the best of the variants tested. English WER: 0.00 (medium), 0.00 (long), 0.14 (short: "30" vs
  "thirty", a normalization artefact). Language ID was right on every clip.
  **Hindi and Hinglish come out in Devanagari, with English loanwords kept in Latin**: "माँ को WhatsApp पे बोलो मैं दस मिनट में आ
  रहा हूँ और … meeting शाम को है", "कल सुबह 9 बजे का Reminder लगा दो". This also happens for the Roman-text Rishi clips, so the
  Step 8.5 Devanagari→Roman normalizer is required, and Step 23.6 should assume Devanagari + Latin loanwords by default.
  Devanagari WER: 0.00 (short), 0.23–0.24 (medium/long).
- Context biasing works: with "Names: Sukku, nument, …" in the system prompt, "सुखकुक" became "Sukku".

### Qwen3-ASR-0.6B, MLX 4-bit on the GPU (`aufklarer/Qwen3-ASR-0.6B-MLX-4bit`, 708 MB), with the PyPI metallib

| clip | dur s | p50 ms | p95 ms | RTF | WER |
|---|---|---|---|---|---|
| en-short-rishi | 2.5 | 236–257 | 238–678 | 0.10 | 0.14 |
| en-medium-rishi | 7.4 | **481–486** | 503–550 | 0.065 | 0.00 |
| en-long-tara | 22.1 | 1,489 | 1,568 | 0.067 | 0.00 |
| hinglish-short-lekha | 2.2 | 346–374 | 367–378 | 0.16 | 0.13 (Devanagari ref) |
| hinglish-short-rishi | 2.7 | 341–363 | 347–388 | 0.13 | n/a (Roman ref, Devanagari out) |
| hinglish-medium-lekha | 5.8 | 898 | 914 | 0.16 | 0.48 |
| hinglish-medium-rishi | 6.3 | 938–965 | 1,012 | 0.15 | n/a |
| hindi-long-lekha | 14.7 | 2,646 | 2,677 | 0.18 | 0.21 |

- Load 0.59 s (cold) / 0.75 s; **first transcribe after load is 4.5 s cold (Metal pipeline compile) / 0.76 s warm**, so prewarm
  on activation (Step 8.3) is essential.
- RAM: footprint ~71 MB after load (lazy, mmapped weights). **Lifetime peak 1.84 GB on command-length clips and 2.10 GB including
  the 22 s clip**; `top` showed ~1.6–1.9 GB while transcribing. Most of this is MLX's buffer cache, and the library's default cache
  limit is too generous for an 8 GB Mac. After `unload()`: 81–92 MB. A lower `MLX.Memory.cacheLimit` (and/or 8-bit weights) still
  has to be measured.
- Quality is **noticeably worse than Core ML INT8 on Hinglish** (4-bit quantisation). Examples: "माको व्वाट्सएप पे बोलो मेन दस
  मिनट मेन आ रहाहून" (Core ML INT8: "माँ को WhatsApp पे बोलो में दस मिनट में आ रहा हूँ"); "सुकुकु" for Sukku; "मीठिं" for
  meeting; "लगा डू"; and the context prompt did not fix "Sukku". English is unaffected.
  **`aufklarer/Qwen3-ASR-0.6B-MLX-8bit` was not tested** (library-recommended for 8–16 GB Macs; ~1 GB download). It is the next thing
  to measure.

### Apple SpeechAnalyzer (en-IN, installed): WAV fed in real time, 100 ms buffers
Installed SpeechTranscriber locales here: en_AU, en_CA, en_GB, en_IE, en_IN, en_NZ, en_SG, en_US, en_ZA (no hi-IN).
"First partial" = time of the first volatile result minus the speech onset (by energy). `prepareToAnalyze` took 55–260 ms.

| Module / options | first partial (8 clips) | updates/s | final after end of audio | English WER (short / med / long) | Roman Hinglish (Rishi) |
|---|---|---|---|---|---|
| SpeechTranscriber `[.volatileResults]` | 2,264–4,006 ms | 4–11 | 99–252 ms | 0.29 / 0.00 / 0.06 | garbled (WER 0.50–0.57) |
| SpeechTranscriber `[.volatileResults, .fastResults]` | 1,012–1,043 ms | 4–7 | 53–320 ms | 0.14 / 0.00 / 0.07 | garbled (0.63–0.71) |
| **DictationTranscriber `.progressiveShortDictation`** | **507–750 ms** (p50 ≈ 545) | 4–6 | 43–627 ms | 0.14 / 0.00 / 0.07 | much better: "Maa ko WhatsApp pe bolo…" (0.14) |

Devanagari (Lekha) clips come out as phonetic English nonsense in every mode, as expected.

### Silero VAD v6.2.1 (Core ML, `aufklarer/Silero-VAD-v6.2.1-CoreML`, 0.6 MB)
- Cost per 32 ms frame (2,348 frames): mean 0.074 ms, p50 0.073 ms, p95 0.085–0.092 ms, max 0.16 ms, i.e. **0.23% of one core**.
- Load 188 ms cold / 85 ms warm; footprint +4–8 MB. Speech start was detected within 0–96 ms of energy onset on every clip.

### Smart Turn v3.2 (Core ML, `aufklarer/Smart-Turn-v3.2-CoreML`, 16.8 MB)
- Cost per 8 s window: **p50 3.4–3.5 ms, p95 4.0–4.6 ms** on the M1 (the reference is 3.5 ms on an M5 Pro). Load 1.9 s cold /
  58 ms warm; +2–3 MB.
- **Accuracy on synthetic clips isn't meaningful**, because `say` prosody carries no natural end-of-turn cues.
  - "Play some music on Spotify." scored 0.42 (0.55 when trimmed to VAD end + 200 ms).
  - "Open… uh… Spotify and" scored 0.006 (correct).
  - "Maa ko bolo ki matlab" scored 0.98 (wrong).
  - The complete en-medium sentence scored 0.12 (wrong).

  Measure the false-done rate on the 40 real command clips.

### Kokoro-82M (Core ML, `aufklarer/Kokoro-82M-CoreML`, 335 MB, fixed 5 s graph, 54 voices incl. hf_alpha, hf_beta, hm_omega, hm_psi)
Test sentence (12 words, ~5.6 s of audio): "Your meeting with the design team starts in ten minutes, on Google Meet." Text shorter than
5 s of audio is rendered in one call, so time to first audio = full synthesis time.

| Units | load (warm process) | warm-up | 12 words p50 (af_heart / bf_emma / am_michael) | Roman Hinglish (af_heart) | Devanagari (hf_alpha / hm_omega) | footprint loaded / peak / after unload |
|---|---|---|---|---|---|---|
| `.all` (default) | 1.4 s (cold 11.8 s) | 1.7 s (cold 15.3 s) | **946 / 1,029 / 987 ms** (RTF 0.16–0.19) | 1,483 ms | 1,875 / 1,879 ms | 782 / 1,231 / 942 MB |
| `.cpuAndNeuralEngine` | 10.7 s | 0.8 s | 1,666 / 1,271 / 1,305 ms | 2,111 ms | 3,084 / 2,499 ms | 105 / 966 / 165 MB (system +448 MB) |
| `.cpuAndGPU` | 9.3 s | 2.2 s | 920 / 956 / 976 ms | 1,690 ms | 2,553 / 2,704 ms | 885 / 1,247 / 946 MB |

Listening WAVs are in `build/spike/tts/kokoro-*.wav` (not committed). The owner hasn't done the listening test yet.

### Apple voices (`AVSpeechSynthesisVoice.speechVoices()`, novelty voices excluded)
- en-IN: Rishi (compact, default quality).
- en-US: Samantha (compact), the Eloquence voices (Eddy, Flo, Reed, Rocko, Sandy, Shelley, Grandma, Grandpa) and the legacy
  Fred, Junior, Kathy and Ralph.
- en-GB: Daniel (super-compact) and the Eloquence set.
- hi-IN: Lekha (compact).
- **No `.enhanced` or `.premium` voices are installed** for any of the four locales. The owner has to download them in System
  Settings → Accessibility → Spoken Content → System Voice → Manage Voices.
- `say` also lists Aman and Tara (en-IN), but `AVSpeechSynthesisVoice` doesn't expose them.
- Time to first PCM buffer with `AVSpeechSynthesizer.write`, warm p50: en-IN Rishi 89 ms, en-GB Daniel 83 ms, en-US Samantha
  222 ms, hi-IN Lekha 79 ms. The first call in a process takes 143–2,650 ms. A full 12-word render takes 107–252 ms.

### Cloud STT fallback
Not measured in this spike. The gateway probe found that `gpt-transcribe` returns 403 for our key, so **the cloud fallback is
`gemini-3.5-transcribe`** (Gemini POST needs the `?key=` query parameter).

### Decisions (Step 2.13 rows covered)

| Item | Go if | Measured on M1 (synthetic audio, under load) | Decision |
|---|---|---|---|
| Qwen3-ASR (Core ML INT8) | p50 ≤ 500 ms for 8 s audio; quality ≥ Handy; RSS ≤ 900 MB | ANE can't compile the decoder on M1; GPU/CPU fallback p50 5.4–5.7 s for 7.4 s of audio; peak 1.75 GB | **No-go on M1.** Fall back to MLX. |
| ↳ fallback 1: Qwen3-ASR MLX 4-bit | same gate | p50 **481–486 ms** for 7.4 s ✔; 236–374 ms for 2–3 s; 1.49 s for 22 s. Peak 1.84–2.10 GB ✘. Hinglish clearly worse than INT8 | **Conditional go:** use MLX (bundled PyPI metallib). Before Step 8, (a) cap the MLX cache and re-measure the peak (target ≤ 900 MB), (b) test MLX **8-bit** for Hinglish quality, (c) compare with Handy on real clips. If (a) or (b) fails, the next fallback is GGUF via a C library as Handy does (llama.cpp/ggml compiles its Metal shaders at runtime, so no Xcode is needed), then Whisper large-v3-turbo. |
| Apple live partials | first partial ≤ 400 ms | SpeechTranscriber: 1.0 s with `.fastResults`, 2.3–4.0 s without. DictationTranscriber: 0.51–0.75 s | **Miss; keep as preview only.** Use `DictationTranscriber(.progressiveShortDictation)`: fastest, and the best Roman Hinglish. Show the audio-level glow until the first partial (~0.5 s). Re-test on real voice. |
| Smart Turn | ≤ 25 ms/window on M1; false-done ≤ 5% | 3.5 ms p50 / 4.6 ms p95 per window; accuracy can't be measured on synthetic speech | **Go on cost**; accuracy pending real clips. Keep the 700 ms silence fallback and the 1,600 ms hard stop. |
| Silero VAD (Step 2.4) | (cost) | 0.074 ms per 32 ms frame (0.23% CPU), ~5 MB | **Go** (Core ML engine). |
| Kokoro | first audio ≤ 250 ms; RSS ≤ 400 MB; owner rating ≥ Apple | ~0.95 s per 12-word sentence (RTF ≈ 0.17); 0.8–0.9 GB footprint, 1.2 GB peak; ANE-only is slower (1.3–1.7 s) | **No-go as the default voice on M1.** Fall back to an Apple voice via `AVSpeechSynthesizer.write` (80–90 ms to first buffer) once the owner downloads an Enhanced/Premium en-IN voice. Keep Kokoro as an optional lazy-loaded voice only if the owner prefers it in the listening test and accepts ~1 s extra latency per sentence. |
| Hinglish voice | owner rating ≥ 3.5 | Not rated (no owner session). Kokoro hf_alpha/hm_omega take ~1.9 s per Devanagari sentence | **Pending the listening test.** Candidates: Apple hi-IN Lekha (Enhanced, once downloaded), the Kokoro Hindi voices, cloud TTS. |
| Total RAM (speech share) | active ≤ 1.4 GB | VAD + Smart Turn ≈ 80 MB process total; Qwen MLX peak 1.8–2.1 GB (uncapped cache); Kokoro 0.8–1.2 GB | **Over budget as measured.** Required: an MLX cache cap; Apple TTS instead of Kokoro by default; Kokoro (if used) lazy-loaded and never resident together with Qwen. Re-run `omi-spike ram` after the cap. |

### Not measured / left for later
- Owner-voice WER and the Handy comparison (no recordings); the Smart Turn false-done rate; the Hinglish listening test.
- Qwen MLX 8-bit; an MLX cache cap; the GGUF/llama.cpp route; FluidAudio's Kokoro ANE / Paradee TTS as faster local voices.
- Cloud STT latency/WER (`gemini-3.5-transcribe`).
- `omi-spike` doesn't depend on `OmiCore` yet (Step 2.1 says it should); the `record`, `mic`, `ram` and `e2e` subcommands aren't written.
