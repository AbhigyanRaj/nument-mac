# Licences (implementation.md Step 2.12)

Verified 20 Nov 2026 from the upstream LICENSE file or Hugging Face model card (`cardData.license`).
"Public OK" = usable in a public/commercial release with attribution. Nothing below is non-commercial.

## Speech stack (Phase 0 speech spike)

| Item | Pinned as | Licence | Public OK | Attribution / notes |
|---|---|---|---|---|
| soniqo/speech-swift | commit `acc12681e84cbeab885130fab740a8e3db95a5f1` (18 Nov 2026) | Apache-2.0 | yes | Keep NOTICE/licence text. Pulls a large dependency graph at resolve time (mlx-swift, mlx-swift-lm, WhisperKit, hummingbird/swift-nio, MCP swift-sdk, xgrammar, swift-transformers, speech-core xcframework); only the targets we import are compiled. Per-model notices in `ThirdPartyNotices/` cover TTS models we don't use. |
| ml-explore/mlx-swift (transitive, compiled+linked, not executed) | via speech-swift (`from: 0.30.0`) | MIT | yes | Linked because speech-swift's `Qwen3ASR`/`SpeechVAD` targets import MLX. |
| huggingface/swift-transformers, swift-huggingface (transitive) | via speech-swift | Apache-2.0 | yes | Hub download client. |
| FluidInference/FluidAudio (evaluated, not used for ASR) | commit `e0c6103b` (19 Nov 2026) | Apache-2.0 | yes | Has no Qwen3-ASR; still a candidate for voice ID / diarization (Step 2.7). |
| Model: Qwen/Qwen3-ASR-0.6B | upstream sha `5eb14417` | Apache-2.0 | yes | Base model. |
| Model: aufklarer/Qwen3-ASR-CoreML (Core ML INT8 conversion) | HF sha `8c6bc87b87856930b435550e94ce47de710ce4ed` | Apache-2.0 | yes | Encoder/embedding/decoder `.mlmodelc`. |
| Model: aufklarer/Qwen3-ASR-0.6B-MLX-4bit | HF sha `bc441bd1` | Apache-2.0 | yes | MLX 4-bit weights (708 MB) + the tokenizer files the Core ML path also uses. |
| mlx-metal 0.31.1 (PyPI wheel, only `mlx.metallib` extracted) | `mlx_metal-0.31.1-py3-none-macosx_26_0_arm64.whl` | MIT (ml-explore/mlx) | yes | Prebuilt MLX shader library, needed because CLT has no Metal compiler. Ship it inside Omi.app if MLX is used; keep the version in lockstep with mlx-swift's MLX core. |
| Model: snakers4 Silero VAD v6.2.1 → aufklarer/Silero-VAD-v6.2.1-CoreML | HF sha `523876545a57961474fee9df913e833e130560b8` | MIT | yes | Credit snakers4/silero-vad. |
| Model: pipecat-ai/smart-turn-v3 → aufklarer/Smart-Turn-v3.2-CoreML | HF sha `75f069717f500947195fa1945c46ddb472559cff` | BSD-2-Clause | yes | Reproduce "Copyright (c) 2024-2025, Daily" + licence text in About/acknowledgements. |
| Model: hexgrad/Kokoro-82M → aufklarer/Kokoro-82M-CoreML | HF sha `d21aa979562ed8c0f4ff6b9e64807cef8e7a38e4` | Apache-2.0 | yes | Model card: weights, Core ML conversion, G2P models and pronunciation dictionaries all Apache-2.0. |
| handy-computer/transcribe.cpp (final ASR engine, `libtranscribe.dylib`) | tag `v0.4.2` = `275cd50d2c4104c204009a197ac091b9687668e5` | MIT (vendors ggml MIT, miniz MIT, Silero VAD MIT) | yes | Same library Handy uses (crate `transcribe-cpp`). `Scripts/build-qwen-asr.sh` copies `LICENSE.transcribe.cpp` + `LICENSE.ggml` next to the dylib; `bundle.sh` puts them in Resources. `transcribe.h` vendored in `Sources/CTranscribe`. |
| Model: handy-computer/Qwen3-ASR-0.6B-gguf, `Qwen3-ASR-0.6B-Q8_0.gguf` | file sha256 `f081b2d5e23bd669d92cc331d722a8a0681943b8e6f34b48996fd5c319b5acd8` (Handy snapshot `e4e16599`) | Apache-2.0 | yes | GGUF conversion of Qwen/Qwen3-ASR-0.6B (credit both). |
| Apple Speech (SpeechAnalyzer/SpeechTranscriber/DictationTranscriber), AVSpeechSynthesizer | macOS 26.5 SDK | Apple SDK | yes | System frameworks. |

Not yet verified (outside this spike's scope): GRDB, KeyboardShortcuts, Yams, MCP swift-sdk, onnxruntime, EmbeddingGemma, openWakeWord, speaker-embedding models, Whisper large-v3-turbo.

## Voice library (Settings → Voice, optional downloads)

Runtime: FluidInference/FluidAudio `0.18.4` (commit `e0c6103bc87a88d25276cad491c86e757f58c865`), Apache-2.0, TTS trait
only (no diarizer, no NeMo Rust normalizer linked). Every model file is pinned to one Hugging Face commit with its size
and SHA-256 in `Packages/OmiCore/Sources/OmiTTS/VoiceCatalog+Files.swift`; FluidAudio's own downloader is pointed at an
unroutable host so it never fetches anything itself. No onnxruntime and no espeak-ng (GPL) anywhere.

| Item | Pinned as | Licence | Public OK | Attribution / notes |
|---|---|---|---|---|
| Phonon 31M (gradium/phonon-31m-en), built in | HF sha `92741c5b07d085ff840e26fea8ce43110b87852f`; Swift package gradium-ai/xn-ptts `0.7.1` | Apache-2.0 (code MIT/Apache-2.0) | yes | Default voice (Juniper). |
| Model: hexgrad/Kokoro-82M → FluidInference/kokoro-82m-coreml (ANE split, Misaki lexicon, BART G2P) | HF sha `51c072023b254cd02368102ab88bcfbff6cad4cd`, 49 files, 97 MB | Apache-2.0 | yes | Voices af_heart, af_bella. |
| Model: kyutai/pocket-tts → FluidInference/pocket-tts-coreml (english_2026-10, voice alba only) | HF sha `c2e998e269e4d4b51f74061faddb8450cd8f9a9a`, 24 files, 370 MB | **CC-BY-4.0** (Kyutai code MIT) | yes, with attribution | Shown under the Alba row: "Pocket TTS by Kyutai (CC BY 4.0), Core ML port by FluidInference". Keep it in About/acknowledgements too. |
| Model: Supertone/supertonic-3 → FluidInference/supertonic-3-coreml (int4 ANE-bucketed vector estimator, style F1) | HF sha `2b5b939dfa1bca362c5212dcafeb8aadde90b1bc`, 29 files, 169 MB | **BigScience OpenRAIL-M** | yes, with use restrictions | Commercial use allowed; the licence's use-based restrictions (no impersonation, disinformation, etc.) must be passed on to users. Shown on the row ("OpenRAIL-M"). |
## Voice ID (Step 9.5)

| Item | Pinned as | Licence | Public OK | Attribution / notes |
|---|---|---|---|---|
| Model: iic/speech_campplus_sv_zh_en_16k-common_advanced (3D-Speaker CAM++, 192-d, zh+en, 200k speakers) | ModelScope `campplus_cn_en_common.pt` sha256 `92f29b94e6948786a26778c9e302525d185bb08c8b9f5252ed98776902840199` | Apache-2.0 (model card `license: Apache License 2.0`) | yes | Trained on Alibaba's own large zh/en speaker data (no VoxCeleb CC-BY dependency). Credit "CAM++, 3D-Speaker, Alibaba DAMO Academy" + Apache text. |
| Core ML conversion `Packages/OmiCore/Sources/OmiVoiceID/Resources/CAMPPlus.mlpackage` | made by `Tools/voiceid/convert.py` (coremltools 9.0, torch 2.7.0), fp32, 27.7 MB | Apache-2.0 (derivative) | yes | Format conversion only; parity cos ≥ 0.99999 vs PyTorch for 0.45–7.3 s inputs. |
| modelscope/3D-Speaker (model code, adapted in `Tools/voiceid/campplus.py`) | commit `065629c313eaf1a01c65c640c46d77e61e9607b4` | Apache-2.0 (LICENSE file) | yes | Only the CAM++ network definition + fbank recipe are used (in the conversion script); nothing from it ships as code. |
| Rejected: FluidInference/speaker-diarization-coreml (pyannote/WeSpeaker ResNet34 embedding) | HF | "scoped-cc-by-4.0" (other) | — | Not Apache/MIT/BSD. |
| Rejected: FluidInference/campplus-coreml | HF `f316edbc` | "campplus-upstream" (other) | — | Chinese-only CAM++ (`zh-cn_16k-common`); licence field not a standard id. Same architecture as ours. |
| Considered: iic/speech_campplus_sv_en_voxceleb_16k, Wespeaker CAM++/ResNet (VoxCeleb) | ModelScope / HF | Apache-2.0 card, but WeSpeaker states VoxCeleb-trained models follow the dataset's CC-BY-4.0 | — | Measured as an alternative (docs/spike-voiceid.md); not shipped. |

Not yet verified (outside this spike's scope): GRDB, KeyboardShortcuts, Yams, MCP swift-sdk, onnxruntime, EmbeddingGemma, openWakeWord, Whisper large-v3-turbo.
## Wake word (OmiWake, `Tools/wake/`)

| Item | Pinned as | Licence | Public OK | Attribution / notes |
|---|---|---|---|---|
| Speech-embedding CNN: Google `speech_embedding` (TFHub) as re-implemented in openWakeWord's `embedding_model.onnx` → `OmiWake/Resources/WakeEmbedding.mlmodelc` | openWakeWord release v0.5.1, sha256 `70d164290c1d095d1d4ee149bc5e00543250a7316b59f31d056cff7bd3075c1f` | Apache-2.0 (Google model per the openWakeWord README; openWakeWord code Apache-2.0) | yes 🔬 | Credit Google (speech_embedding, arXiv 2002.01322) and openWakeWord (David Scripka). 🔬 The openWakeWord README puts its *included pre-trained models* under CC BY-NC-SA 4.0 while describing this backbone as Google's Apache-2.0 model; before a public release, confirm with upstream or re-export the weights from the TFHub module directly. |
| openWakeWord `melspectrogram.onnx` | v0.5.1 | — | — | **Not shipped.** Only used to verify that our formula (`features.py` / `WakeFeatures.swift`, Slaney mel 60–3800 Hz) reproduces it (max diff 4e-6). |
| openWakeWord pre-trained wake-word models (alexa, hey_jarvis, …) | — | CC BY-NC-SA 4.0 | **no** | **Not used.** The head `WakeHead.{json,bin}` is trained from scratch by `Tools/wake/train.py`. |
| Training data: LibriSpeech (openslr/librispeech_asr), FLEURS hi_in (google/fleurs), DEMAND (voice-biomarkers/DEMAND-acoustic-noise) | HF snapshots, Nov 2026 | CC BY 4.0 | yes | Used for training/eval only; nothing from them is shipped except what the trained weights learned. Credit in About. |
| Training data: synthetic speech from Kokoro-82M (Apache-2.0), Phonon 31M (Apache-2.0), Kitten TTS (Apache-2.0), Pocket TTS (CC BY 4.0 weights), Supertonic 3 (OpenRAIL-M, test only), macOS `say` voices | — | as listed | yes (training use) | Generated clips are not shipped or committed. macOS voices: used as training data on the owner's Mac only; replace with permissive TTS before any public retrain if Apple's terms are a concern (Step 34). |

Not yet verified (outside this spike's scope): GRDB, KeyboardShortcuts, Yams, MCP swift-sdk, onnxruntime, EmbeddingGemma, speaker-embedding models, Whisper large-v3-turbo.
