# Spike: local English TTS bake-off for Omi, 20 Nov 2026

Goal: pick the most natural-sounding **local, open** English TTS for Omi's voice output (Step 10, `OmiTTS`), given
an 8 GB M1 Air and the ≤ 1.2 GB active-RAM budget for ASR + TTS + embeddings (implementation.md).

**Where to listen:** `~/Desktop/Omi voice samples/` (numbered folders in my recommended order, MP3, loudness-matched
to −18 LUFS, `README.txt` + `index.html`) and `build/tts-samples/index.html` (same samples as AAC .m4a, with metrics).
**Naturalness needs the owner's ears.** Below are only measured numbers plus what published blind tests say.

**Result (pending listening):** shortlist **Phonon 31M**, **Kokoro-82M**, **Kyutai Pocket TTS**. Phonon is the
only one that is fast, small, permissively licensed, streams for real, *and* ships an official Swift package.

## Method
- One model loaded at a time, in its own `uv` venv in the session scratch dir (nothing installed system-wide);
  every process ran alone and exited before the next started. Python run with `-I`.
- Per model: load → one warm-up sentence → line b streamed twice (best time to first chunk) when the model streams →
  all four lines synthesised in full (RTF = total synth time / total audio length).
- Peak RAM = `/usr/bin/time -l` max RSS of the whole process (Python + runtime + model). For MLX runs the Metal
  allocations are not in RSS, so the "peak memory footprint" is given too.
- Intelligibility: every raw sample transcribed by whisper-large-v3-turbo (MLX, the copy already in the HF cache);
  WER vs. the script after normalising numbers (“4 p.m.” = “four PM”).
- Lines: a) small talk, b) meeting reminder, c) “Done…” confirmation with names/times, d) “Hmm…” thinking.

## Results (MacBook Air M1, 8 GB, macOS 26)

| # | Model (runtime used) | Voice | First audio, line b | RTF | Peak RAM (RSS) | Download | Streams | Whisper WER | Licence | Swift path |
|---|---|---|---|---|---|---|---|---|---|---|
| 1 | **Phonon 31M** (ptts 0.7.1, Metal) | Juniper | **9 ms** | 0.10 | 348 MB | 99 MB | yes, 80 ms frames | 0 % | Apache-2.0 | Official Swift package (`gradium-ai/xn-ptts`, Core ML bundle, macOS 15+) |
| 5 | Phonon 31M | Miles | 9 ms | 0.11 | 262 MB | – | yes | 0 % | " | " |
| – | Phonon 31M (ptts, **CPU only**) | Juniper | 21 ms | 0.09 | 303 MB | – | yes | – | " | " |
| 2 | **Kokoro-82M v1.0** (kokoro-onnx 0.6.1, ONNX fp32 CPU) | af_heart | 1377 ms* | 0.29 | 701 MB | 354 MB | chunk-level only | 1.4 % | Apache-2.0 | ONNX Runtime, or Core ML via speech-swift; needs a G2P (espeak-ng is GPL-3) |
| 6 | Kokoro-82M | am_michael | 1781 ms* | 0.35 | 711 MB | – | " | 1.4 % | " | " |
| 10 | Kokoro-82M | af_bella | 1638 ms* | 0.32 | 707 MB | – | " | 1.4 % | " | " |
| 11 | Kokoro-82M | bf_emma | 1745 ms* | 0.37 | 702 MB | – | " | 1.4 % | " | " |
| 3 | Kokoro-82M (mlx-audio 0.6.7, MLX bf16, misaki G2P) | af_heart | 695 ms (full line) | 0.11 | 555 MB RSS / **2.25 GB footprint** | 355 MB | no | 0 % | Apache-2.0 | MLX Swift (mlx-audio-swift) |
| 4 | **Kyutai Pocket TTS 100M** (pocket-tts 4.0.1, PyTorch CPU) | alba | **57 ms** | 0.24 | 1239 MB | 225 MB | yes | 0 % | CC-BY-4.0 weights, MIT code | No official Swift; community ONNX (PocketTTS.cpp, sherpa-onnx has Swift API), Core ML and MLX ports |
| 7 | Pocket TTS | george | 57 ms | 0.31 | 923 MB | – | yes | 0 % | " | " |
| 8 | Qwen3-TTS 0.6B CustomVoice (mlx-audio, MLX 8-bit) | Ryan | 453 ms (0.5 s stream interval) | **0.87** | 1034 MB RSS / **5.5 GB footprint** | 1.97 GB | yes | 0 % | Apache-2.0 | MLX Swift (mlx-audio-swift) |
| 9 | Supertonic 3 (supertonic SDK 1.3.1, ONNX CPU, 8 steps) | F1 | 2214 ms (full line) | 0.37 | 526 MB | 380 MB | no | 0 % | OpenRAIL-M weights (commercial OK with use restrictions), MIT code | **Official Swift example on ONNX Runtime** (repo `swift/`, `swift build`) |
| 12 | Supertonic 3 | M1 | 2395 ms | 0.41 | 527 MB | – | no | 0 % | " | " |
| 13 | Kitten TTS mini 0.8 (kittentts 0.8.1, ONNX CPU) | Jasper | 1023 ms (full line) | 0.18 | 465 MB | 81 MB | no | 7.9 % | Apache-2.0 | ONNX Runtime + espeak-ng G2P (GPL-3) |
| 14 | Kitten TTS mini 0.8 | Bella | 1766 ms | 0.22 | 509 MB | – | no | 9.3 % | " | " |
| 15 | macOS `say -v Rishi` (today) | Rishi | 917 ms (incl. process launch) | 0.14 | 36 MB (CLI only) | built in | (AVSpeechSynthesizer does) | 1.4 % | Apple system voice | `AVSpeechSynthesizer` |

\* kokoro-onnx's `create_stream` splits at its ~510-phoneme batch, not at sentences, so on short replies the first
chunk *is* the whole line. Omi already plans sentence streaming; splitting line b at the full stop would make Kokoro's
first audio roughly the first sentence's synth time (estimated, not measured: ~0.8–0.9 s on ONNX CPU, ~0.4 s on MLX).

RAM numbers are for a stand-alone Python process; in Omi the Python/PyTorch overhead goes away, so the model's own
share is smaller (e.g. Pocket TTS ≈ 225 MB of fp32 weights + activations; most of its 0.9–1.2 GB is PyTorch).

### Measurable quality notes (no listening involved)
- **Kitten** rewrites text before speaking: “I'm” → “I am”, “It's been” → “It has been” (that is all of its WER), and
  its pacing is slow, with long pauses — its lines are ~40 % longer than every other model's.
- **Kokoro via kokoro-onnx** reads “Hmm” as “hum” (espeak-only G2P). The same weights through mlx-audio use misaki's
  dictionary first and get it right, so **#2 vs #3 is a fair A/B of the G2P front-end**, not of the model.
- **Pocket TTS** voices are cloned from reference clips and inherit their style: `javert` (a donated voice) put
  0.6–1.7 s pauses inside sentence a, so it was dropped for `george`.
- **Qwen3-TTS** is the most expressive model class here (literature), but on this M1 it is barely real-time (RTF
  0.87) and the MLX process peaked at ~5.5 GB footprint — not shippable on an 8 GB machine next to ASR.
- **Supertonic 3** has no streaming in the SDK and was slower here than its marketing (RTF ~0.37 at the default
  8 steps; 5 steps took line b from ~1.4 s to ~1.0 s in a quick check).
- Loudness varied 3× between models (peak 0.28–0.91), so the listening copies are normalised to −18 LUFS.

### What published blind tests say (vendor-run, not independently verified)
- Gradium's pairwise test (1,189 raters, 17,270 votes, US English Elo): Phonon 40M 2117, **Phonon 31M 2098**,
  **Pocket TTS 100M 2056**, **Kokoro 2043**, Pocket TTS 15.6M 1997, Magpie 1939. Supertonic and Kitten not included.
- On the public Artificial Analysis open-weights arena, Kokoro-82M remains the small-model reference; I found no
  independent arena result yet for Phonon or Pocket TTS.

## Skipped / failed
- **NeuTTS Air / Nano (Neuphonic, GGUF)** — not run. Every `neuphonic/neutts-*` repo, including the GGUFs, is
  **gated** on Hugging Face (needs a logged-in account that accepts the terms; there is no HF token on this Mac).
  Third-party ungated mirrors exist, but using them would bypass the licence click-through. Also: Nano is under the
  “NeuTTS Open License 1.0” (not Apache; Air is Apache-2.0), it needs espeak-ng + reference audio/transcript per
  voice, the NeuCodec decoder is PyTorch/ONNX on top of llama.cpp, and output is watermarked by default.
  To run it later: `hf auth login`, accept the terms on `neuphonic/neutts-air` (Apache) and `neuphonic/neucodec`, and
  re-run with `pip install "neutts[llama]"`.
- **Kitten TTS**: first run failed because `phonemizer-fork` 3.3.2 ignores the bundled espeak-ng data path
  (`/Users/runner/.../phontab` not found); swapping in `phonemizer` 3.6.0 fixed it.
- **Kokoro on MLX** needed `misaki[en]` and the spaCy `en_core_web_sm` wheel installed into its venv.
- No 8th model: fresh search found nothing else small with a blind-test claim over Kokoro except Phonon (Gradium,
  31M/40M, released 20 Oct 2026; the 40M models are CC-BY-NC and gated, so only 31M was tested).

## Ranking

| | Naturalness (literature + measurable signs) | Speed (first audio on M1) | RAM | Fit for a Swift app |
|---|---|---|---|---|
| Best | Phonon 31M ≈ Pocket TTS ≈ Kokoro (MLX/misaki) > Kokoro (espeak) | Phonon (9–21 ms) > Pocket (57 ms) > Qwen3 (453 ms) > the rest (0.7–2.4 s, no streaming) | Phonon (~0.3 GB) < Kitten, Supertonic (~0.5 GB) < Kokoro ONNX (~0.7 GB) < Pocket (~1 GB, mostly PyTorch) < Kokoro MLX (~2.2 GB) < Qwen3 (~5.5 GB) | Phonon (official Swift pkg) > Supertonic (official Swift/ORT) > Kokoro (speech-swift Core ML / ORT) > Pocket (community ports) > Qwen3 (MLX, too heavy) |
| Worst | Kitten (contraction rewriting, slow pacing) | Supertonic (no streaming) | Qwen3 | Kitten (espeak GPL) |

**Shortlist (ears decide the order):**
1. **Phonon 31M** — the best vendor-reported blind-test score of anything that fits, true streaming with first audio
   in ~10–20 ms, ~0.3 GB, Apache-2.0 for weights and code, no espeak, official Swift package with a Core ML bundle.
   To check before adopting: the Swift product is a prebuilt binary framework (fine with SwiftPM/CLT, but verify it
   loads under the hardened runtime with the self-signed identity, like the ASR dylib needed
   `disable-library-validation`), and the vendor Elo is not independently replicated.
2. **Kokoro-82M** — the proven, widely used baseline (Apache-2.0) and what implementation.md already assumes.
   Use a misaki-quality G2P (the MLX/speech-swift path), not espeak-only; do sentence-level streaming in `OmiTTS`.
   Costs ~0.7 s per first sentence and 0.55–0.7 GB (more on MLX).
3. **Kyutai Pocket TTS** — true streaming (57 ms) and a blind-test score just under Phonon, CC-BY-4.0 (attribution
   needed). Weak spot: no official Swift/Core ML runtime; we'd depend on a community ONNX export or port, and the
   reference implementation is PyTorch.

Not recommended for Omi on this Mac: Qwen3-TTS 0.6B (too slow and too much memory), Kitten (text rewriting, pacing,
GPL espeak), Supertonic 3 (no streaming, OpenRAIL use restrictions; keep as a fallback since its Swift/ORT path is
official).

## Reproduce
Scripts (outside the repo, session scratch): `…/scratchpad/tts-bakeoff/scripts/` — `common.py` (harness),
`run_{phonon,kokoro,pocket,supertonic,kitten,mlxaudio}.py`, `asr_check.py`, `publish.py` (WAV → loudness-matched
MP3/M4A, both index pages, README). Raw 16-bit WAVs, per-voice `*-metrics.json`, `/usr/bin/time -l` logs and
`asr.json` live next to them. The scratch dir is temporary; copy it if you want to keep the raw WAVs.

## Follow-up: the voice library in Omi (Swift, same evening)

After listening, the owner ranked **Kokoro Heart and Pocket TTS Alba** best, then Phonon Juniper, Kokoro Bella,
Supertonic F1. Juniper stays built in; the rest are optional downloads (Settings → Voice → Voice library), all through
**FluidAudio 0.18.4** Core ML ports (Kokoro with its Misaki lexicon + BART G2P, so "Hmm" is right; Pocket TTS streaming
80 ms frames; Supertonic 3 with an int4 ANE vector estimator). Native Swift, no ONNX Runtime, no espeak, no Python.

Measured in Omi's engines (`VoiceLibrarySlowTests`, OMI_SLOW=1), line "Hmm, let me check. Your meeting with the design
team starts in ten minutes on Google Meet. Want me to open it?", output resampled to 48 kHz, best of 3 warm runs,
M1 Air 8 GB, macOS 26.5, other agents' jobs running (load average 20 to 35):

| Voice | Download | First load (fresh process / after Core ML compile) | First audio | RTF | Process footprint while loaded |
|---|---|---|---|---|---|
| Phonon Juniper (built in) | 99 MB (installed) | ~13 s / under 1 s | **32 ms** | 0.16 | ~95 MB |
| Kokoro Heart | 97 MB (shared with Bella) | ~110 s once (ANE compile), then 5 to 8 s | 414 ms (first sentence) | 0.24 | ~0.9 to 1.1 GB |
| Kokoro Bella | (same) | (same) | 415 ms | 0.23 | (same) |
| Pocket TTS Alba | 370 MB | ~40 s once, then 3.6 s | **173 ms** (streams) | 0.72 | ~0.75 to 0.8 GB |
| Supertonic F1, 8 steps (default) | 169 MB | ~60 s once, then 0.5 s | 143 ms (first sentence) | 0.07 | ~10 MB (weights live with the ANE service) |
| Supertonic F1, 5 / 3 steps | | | 108 / 80 ms | 0.05 / 0.04 | |

- Kokoro and Supertonic render one sentence at a time (Omi splits at sentence ends), so first audio is the first
  sentence's synthesis time. Pocket TTS streams inside the sentence.
- Pocket TTS on the M1: GPU + CPU (`avoidNeuralEngine`) beats FluidAudio's default ANE routing (173 vs 257 ms first
  audio, same RTF), so Omi uses it on M1-family chips. Under heavy contention (load average ~100) Pocket fell to RTF
  1.7 on the default routing, the only engine to drop below real time; Kokoro stayed at 0.3 to 0.8.
- Memory after unloading: the first unload returns to the baseline; after a reload Core ML/Metal keep ~0.5 GB of
  caches in-process (flat over 3 load/unload cycles, not a leak). Only one engine is loaded at a time.
- FluidAudio flags macOS 26.4 and 26.5 for an Apple BNNS crash in Kokoro (issue #844). A 60-call soak (~180
  sentences) on this Mac did not crash; Omi still guards every synthesis with a marker file and pauses a pack that
  took the app down.
- Kokoro logs one `ANECCompile() FAILED` per load on the M1 (one graph falls back off the ANE); output is fine.
