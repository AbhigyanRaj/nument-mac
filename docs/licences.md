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
