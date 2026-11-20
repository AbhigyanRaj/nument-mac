# Wake-word training ("Omi" / "Hey Omi")

Trains the classifier head that `OmiWake.WakeWordModel` runs in the app. Everything runs on the Mac's CPU
(8 GB M1 is enough; one heavy job at a time). Generated audio/features stay outside git (scratch or `build/`).

## Pipeline

```
16 kHz audio ─▶ log-mel (32 bands, 10 ms hop)          features.py  ==  OmiWake/WakeFeatures.swift (Accelerate)
             ─▶ speech embedding every 80 ms (96-d)     Google speech_embedding (via openWakeWord, Apache-2.0)
                                                        → Core ML: Resources/WakeEmbedding.mlmodelc
             ─▶ last 16 embeddings (1.28 s) ─▶ MLP head  train.py → Resources/WakeHead.{json,bin}
                                                        outputs: omi (any phrase ending in "Omi"), hey (Hey/Hi/Okay Omi)
```

Only the feature extractor comes from openWakeWord's releases (`embedding_model.onnx`; its `melspectrogram.onnx`
is re-derived from the formula in `features.py`, max diff 4e-6). openWakeWord's **pre-trained wake-word models are
CC BY-NC-SA and are not used**; the head is trained from scratch on the data below.

## Data

| Source | Use | Licence |
|---|---|---|
| TTS positives/negatives (`corpus.py`): Kokoro-82M ONNX (54 voices + 36 blends), Phonon 31M (57 catalog voices), macOS `say` (25 voices incl. en-IN Rishi/Aman/Tara, hi-IN Lekha), Kitten TTS (8), Pocket TTS (27), Supertonic 3 (10) | "Omi"/"Hey Omi" in many spellings, phonemes (/oːmi/, /oʊmi/), Hindi script; ~100 confusables ("homie", "Naomi", "oh my", "hum", "o maa" …); generic English/Hinglish/Hindi sentences | Generated audio is training data only, never shipped |
| LibriSpeech (openslr/librispeech_asr on HF) train-clean-100 shard 0, train-other-500 shard 0; test-clean, test-other | real negative speech (train / held-out test) | CC BY 4.0 |
| FLEURS hi_in (google/fleurs) train / test | real Hindi negative speech | CC BY 4.0 |
| DEMAND (voice-biomarkers/DEMAND-acoustic-noise) shard 0 (train), shard 11 (test rooms) | background noise | CC BY 4.0 |
| Synthetic | rooms (RIRs), coloured noise, fan/hum, keyboard clicks, music beds, babble, device EQ/clipping | — |

Held out for testing (never trained on): the whole **Supertonic** engine, 8 Pocket voices, 9 Kokoro voices
(incl. Indian hf_beta, hm_psi) + 6 blends of them, every 5th Phonon voice, 6 `say` voices (incl. Tara en-IN), 2 Kitten
voices; LibriSpeech test sets, FLEURS test, DEMAND shard 11 rooms. ~10% of training voices are a validation split
(used only to pick thresholds).

## Reproduce

```sh
S=build/wake                                     # or any scratch dir with ~12 GB free
uv venv --python 3.12 $S/venv
VIRTUAL_ENV=$S/venv uv pip install torch numpy scipy soundfile onnx onnxruntime coremltools pyarrow
PY=$S/venv/bin/python
# 1. feature models (untrusted download: keep in its own dir, run python with -I)
mkdir -p $S/dl/oww && curl -L -o $S/dl/oww/embedding_model.onnx \
  https://github.com/dscripka/openWakeWord/releases/download/v0.5.1/embedding_model.onnx      # sha256 70d16429…5c1f
curl -L -o $S/dl/oww/melspectrogram.onnx \
  https://github.com/dscripka/openWakeWord/releases/download/v0.5.1/melspectrogram.onnx       # only for the parity check
$PY -I Tools/wake/convert_embedding.py $S/dl/oww/embedding_model.onnx $S/dl/oww/melspectrogram.onnx $S/models
swift Tools/wake/compile_coreml.swift $S/models/WakeEmbedding.mlpackage Packages/OmiCore/Sources/OmiWake/Resources
# 2. TTS (each engine in its own venv; see gen_tts.sh for the env vars KOKORO_PY, PHONON_PY, …)
$PY -I Tools/wake/corpus.py $S/data
SAY_PY=$PY Tools/wake/gen_tts.sh $S/data            # ~1.5–3 h on an M1 Air
# 3. real audio: download into $S/dl/{libri,fleurs,demand} (files listed in prep_real.sh), then
Tools/wake/prep_real.sh $PY $S/dl/oww/embedding_model.onnx $S/data $S/dl
# 4. render + embed TTS clips (train: 4 augmented renderings per positive, test: 4 fixed conditions)
$PY -I Tools/wake/build_features.py $S/dl/oww/embedding_model.onnx $S/data train
$PY -I Tools/wake/build_features.py $S/dl/oww/embedding_model.onnx $S/data test
# 5. train, pick thresholds on validation, export, test
$PY -I Tools/wake/train.py $S/data $S/models/head.pt
$PY -I Tools/wake/evaluate.py $S/data $S/models/head.pt val --export Packages/OmiCore/Sources/OmiWake/Resources
$PY -I Tools/wake/evaluate.py $S/data $S/models/head.pt test --ops Packages/OmiCore/Sources/OmiWake/Resources/WakeHead.json
$PY -I Tools/wake/make_fixtures.py $S/dl/oww/embedding_model.onnx $S/models/head.pt \
  Packages/OmiCore/Tests/OmiWakeTests/Fixtures/parity.json
cd Packages/OmiCore && ../../Scripts/swift-test.sh -j 2 --filter OmiWakeTests
```

## Files

| File | What |
|---|---|
| `features.py` | mel + embedding recipe shared by every step (must match `WakeFeatures.swift`) |
| `convert_embedding.py`, `compile_coreml.swift` | ONNX → Core ML ML Program (fp32) → `.mlmodelc`, with parity checks |
| `corpus.py`, `phonon_voices.txt` | texts, voices, train/test split → job lists |
| `tts_run.py`, `gen_tts.sh` | synthesis per engine (resumable) |
| `augment.py` | rooms, noise, music, device colouring, levels |
| `real_speech.py`, `prep_real.sh` | LibriSpeech/FLEURS/DEMAND → embedding streams (audio is not kept) |
| `build_features.py` | TTS clip → realistic stream (speech before/after, room, noise, gain) → embeddings + labels |
| `train.py`, `wakedata.py` | head training; window labelling |
| `evaluate.py` | streaming metrics (recall per condition, FA/h, latency), threshold table, export |
| `make_fixtures.py` | Swift parity fixture |
