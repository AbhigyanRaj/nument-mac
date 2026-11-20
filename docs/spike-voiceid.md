# Spike: Voice ID (speaker verification) for Omi, 20 Nov 2026

Goal (implementation.md Step 9.5, D25): only the owner's voice wakes Omi and drives follow-up turns; other people,
TV and videos are ignored. Runs on the Mac only; the voice print never leaves it.

**Result:** CAM++ (3D-Speaker, Apache-2.0 code and weights) on Core ML, new module `OmiVoiceID`.
On 68 TTS stand-in speakers with noise/room/AirPods simulation: **EER 3.45 %** overall (1.05 % quiet room, 2.0 % on
2 s clips, 5 % on 1 s clips). Default `.balanced` (accept ≥ 0.45, reject < 0.28, < 0.23 under 1.2 s of speech)
ignores **0.6 %** of owner clips (0.26 % at 2 s) while ignoring **89 %** of other voices and treating **1 %** of
them as the owner. **14 ms** per 2 s clip on an M1 (CPU, warm), 24 MB process footprint with the model loaded,
27.7 MB model committed as an `.mlpackage` and compiled on first use (1.6 s once, 0.13 s reloads).

**Honesty note.** Every number below comes from **TTS voices standing in for people** (macOS `say`, Phonon,
Kokoro), with simulated rooms, noise and an AirPods-like channel. TTS voices are far more self-consistent than a real
person (no colds, mood, whispering, distance changes), so real owner false-rejects will be **higher** than here,
and different TTS voices from one engine share artefacts, so some impostor scores are pessimistic. The real EER needs
the owner's own recordings (Step 9 tests: owner vs 20 other voices). The defaults are therefore deliberately biased
towards *not* rejecting the owner.

## Model choice

| Candidate | Code / weights licence | Size | Notes |
|---|---|---|---|
| **3D-Speaker CAM++ `speech_campplus_sv_zh_en_16k-common_advanced`** (chosen) | Apache-2.0 / Apache-2.0 | 7.2 M params, 27.7 MB fp32 | Trained on ~200k zh+en speakers (Alibaba data, no CC-BY dataset). Vox1-O EER 1.16 %, CN-Celeb 5.98 % (model card). 192-d. |
| 3D-Speaker CAM++ `speech_campplus_sv_en_voxceleb_16k` | Apache-2.0 card; trained on VoxCeleb (CC-BY-4.0 data) | 7.2 M, 29 MB | Vox1-O EER 0.73 %. Measured below as the alternative. |
| FluidAudio speaker embedding (pyannote/WeSpeaker ResNet34) | code Apache-2.0, **weights "scoped-cc-by-4.0"** | — | Not Apache/MIT/BSD → rejected. |
| FluidAudio `campplus-coreml` | "campplus-upstream" | 28 MB | Chinese-only CAM++ (`zh-cn_16k-common`); rejected for English/Hinglish. |
| WeSpeaker ResNet34 / CAM++ (VoxCeleb) | Apache-2.0 code; WeSpeaker says VoxCeleb models follow CC-BY-4.0 | 26–29 MB | Not needed. |
| SpeechBrain ECAPA (VoxCeleb) | Apache-2.0 | 83 MB fp32 | 3× bigger, slower; no advantage expected. |

Pipeline: 16 kHz mono → `SpeechTrimmer` (energy VAD, keeps speech + 100 ms) → Kaldi fbank 80-d (Accelerate,
matches `torchaudio.compliance.kaldi.fbank` to < 2e-3) → per-utterance mean subtraction → Core ML CAM++
(`feats [1, T, 80]`, T = 40…6000) → 192-d embedding → L2 → cosine vs the enrolled centroid.

Conversion (`Tools/voiceid/convert.py`, coremltools 9.0 / torch 2.7.0): two fixes vs upstream code were needed so the
flexible-length model is exact — `FCM` reshape via `flatten(1, 2)` (traced shape ints don't convert), and segment
pooling with `count_include_pad=False` so Core ML divides the last partial 100-frame segment by its real length
(FluidAudio's first CAM++ conversion divided by 100 and produced wrong embeddings at some lengths). Parity: cosine
to PyTorch ≥ 0.9999998 for 13 lengths from 0.45 s to 7.3 s on CPU; Swift end-to-end vs PyTorch 1.0000 (slow test).

## Measurements

### Speed and memory (MacBook Air M1 8 GB, debug build, `VoiceIDSlowTests`, machine quiet)

| | Value | Budget |
|---|---|---|
| Embed a 2 s clip (fbank + Core ML, CPU only, warm) | **13.8 ms p50**, 18 ms max | < 60 ms |
| Kaldi fbank alone (2 s) | 0.45 ms | — |
| First use: compile `.mlpackage` → cached `.mlmodelc` + load | 1.6 s (once per install/model version) | — |
| Reload after unload (cached) | 0.13 s | — |
| Process `phys_footprint` with model loaded (test runner) | 24 MB (weights are file-mapped) | < 120 MB |
| Core ML compute units (Python, same model, 2 s clip) | CPU 27 ms · CPU+GPU 60 ms · ALL 71 ms (under heavy load) | CPU chosen |

Under heavy parallel load (load average ≈ 100 from other agents) the same embed took 70 ms p50.

### Accuracy on TTS stand-ins (`Tools/voiceid/eval_voiceid.py` → `analyze.py`, `policy_rates.py`)

Data: 68 voices = 12 macOS `say` (incl. en-IN Rishi, Aman, Tara; hi-IN Lekha), 24 Phonon (US/UK), 32 Kokoro
(US/UK + Hindi hf_alpha, hf_beta, hm_omega, hm_psi). Each voice says the same 13 owner-style lines (English, Hinglish;
Devanagari Hindi for the Hindi voices). **Enrollment**: 3 lines (≈ 2.5–4 s) through a "built-in mic, quiet room"
channel (RT60 0.25 s, 35 dB SNR). **Tests**: 10 other lines, cut to the first 1.0 / 1.5 / 2.0 / 3.0 s, through
5 conditions: *quiet* (RT60 0.3 s, 30 dB), *airpods* (150–7000 Hz band-limit, soft compression, 28 dB, close mic),
*babble10* (3 other voices at 10 dB SNR, RT60 0.4 s), *noisy5* (pink + white noise at 5 dB), *far* (RT60 0.6 s,
0 dB direct-to-reverb, 5 kHz low-pass, 15 dB); random gain −20…+3 dB. 13,595 owner trials, 910,865 impostor trials.

| Subset | EER, chosen model (zh-en CAM++) | EER, VoxCeleb CAM++ |
|---|---|---|
| All | **3.45 %** | 4.42 % |
| Same-engine impostors only (harder) | 4.74 % | 5.76 % |
| Quiet / AirPods / babble 10 dB / noise 5 dB / far | 1.05 / 2.28 / 3.05 / 5.11 / 2.70 % | 1.28 / 2.36 / 5.26 / 6.39 / 3.06 % |
| 1.0 / 1.5 / 2.0 / 3.0 s clips | 4.96 / 2.56 / 2.00 / 1.62 % | 5.99 / 3.83 / 3.05 / 2.40 % |
| Indian voices vs Indian voices (8 voices) | 6.5 % | 8.6 % |

The zh-en model wins everywhere, including Indian/Hindi voices, and has the cleaner licence → shipped.
Closest impostor pairs (mean score): Kokoro af_heart↔af_bella 0.53, **say Aman↔Rishi 0.47**, Kokoro hf_alpha↔hf_beta
0.47, Phonon Micah↔Miles 0.47 — sibling voices from one engine (likely related voice talent/training data); real
different people are expected to be further apart. Enrollment self-consistency (leave-one-out): min 0.72, median 0.86.

Shipped presets (rates on the set above; "opens" = Omi answers but personal data stays locked):

| Preset | accept / reject / reject < 1.2 s | Owner ignored | Owner uncertain | Others ignored | Others open (no personal data) | Others accepted as owner |
|---|---|---|---|---|---|---|
| relaxed | 0.45 / 0.22 / 0.18 | 0.24 % | 10.2 % | 79.4 % | 19.6 % | 0.97 % |
| **balanced (default, "Only my voice")** | 0.45 / 0.28 / 0.23 | **0.60 %** | 9.9 % | **88.9 %** | 10.2 % | **0.97 %** |
| strict | 0.50 / 0.36 / 0.32 | 2.30 % | 15.1 % | 96.0 % | 3.6 % | 0.42 % |

Balanced by clip length / condition — owner ignored: 1 s 1.56 %, 1.5 s 0.44 %, 2 s 0.26 %, 3 s 0.12 %; quiet 0 %,
AirPods 0.37 %, babble 0.96 %, noise 5 dB 1.40 %, far 0.26 %. Others accepted as owner: 0.35 % (AirPods) to 2.35 %
(quiet: clean TTS voices of one engine look alike). Threshold sweep (all clips): τ 0.25 → FRR 0.71 % / FAR 13.3 %;
0.30 → 1.57 / 7.5 %; 0.35 → 2.97 / 4.0 %; 0.40 → 5.77 / 2.1 %; 0.45 → 10.5 / 0.97 %; 0.50 → 17.4 / 0.42 %.

What these numbers do **not** cover: the owner's real voice day to day (cold, morning voice, laughing, shouting
across the room), a real AirPods HFP codec, real TV audio, and real Indian colleagues. Before trusting `strict`,
record the owner (≥ 50 clips, 2 mics) + 10–20 other people and rerun `eval_voiceid.py` on them.

## Integration

Not wired yet (VoiceCoordinator/App untouched). Steps:

1. **Build:** add `"OmiVoiceID"` to the app target's dependencies in the root `Package.swift`. `Scripts/bundle.sh`
   already copies `OmiCore_OmiVoiceID.bundle` (the `.mlpackage`) into `Omi.app/Contents/Resources`; the embedder finds
   it there. First use compiles it once (~1–4 s) into `~/Library/Application Support/Omi/models/voiceid/`.
2. **Create once** (AppDelegate, next to `VoiceCoordinator`): `let voiceID = VoiceIDService.live()` (Keychain store)
   and pass it in. On launch and in `applySettings`:
   `await voiceID.setStrictness(VoiceIDStrictness(onlyMyVoice: snapshot.voiceIDEnabled))`.
   When wake listening starts, `await voiceID.prewarm()`; when wake is turned off, `await voiceID.unload()`
   (it also unloads itself after 5 idle minutes).
3. **Wake** (`startWakeListening`, where `spotter.spot` hits, *before* `EarconPlayerShared.play()`):
   ```swift
   let end = engine.ring.endIndex
   let wakeAudio = engine.ring.copy(from: end - 40_000, to: end).samples   // last 2.5 s: "Hey Omi" + first words
   let check = await voiceID.verify(wakeAudio, mic: .builtIn)            // idle capture is always the built-in mic
   if VoiceIDPolicy.onWake(check) == .ignore { restart wake listening silently; return }   // no ting, no panel
   personalAllowed = (VoiceIDPolicy.onWake(check) == .proceed(personalDataAllowed: true))
   ```
   (~25–40 ms with the model warm, so the ting stays inside the 150 ms budget.)
4. **Every voice turn** (`endOfTurn`, after `stopFeeding()`, before `run(said, …)`), using the whole utterance —
   longer audio is the most reliable check:
   ```swift
   let audio = engine.ring.copy(from: captureStart, to: engine.ring.endIndex).samples
   let check = await voiceID.verify(audio, mic: currentMicKind())
   if wasFollowUp, VoiceIDPolicy.onFollowUp(check) == .ignore { beginFollowUp(); return }   // drop it, keep listening
   ```
   For the first turn after a wake, an `.ignore` here means the wake was borderline and the speech is clearly someone
   else: close silently (`cancelAll()`). Pass "personal data allowed"
   (`VoiceIDPolicy.onFollowUp(check) == .proceed(personalDataAllowed: true)`) into the agent so memory/WhatsApp/Gmail/Calendar/files stay locked for `.uncertain` (D25;
   `AgentInput` has no field for it yet — add one in OmiAgent).
   `currentMicKind()`: `AudioDevices.defaultInputDevice()` → `.builtIn` / `.bluetooth` (AirPods) / `.wired` / `.unknown`.
5. **Enrollment UI** (onboarding step 7 "Teach Omi your voice" + Settings → Voice → "Re-teach my voice" / "Forget my
   voice"): show three phrases, one at a time, e.g. "Hey Omi, what's on my calendar today?", "Omi, send a message to
   Rahul that I'll be ten minutes late.", "Hey Omi, kal subah ka alarm saat baje laga do." For each: on Record, note
   `start = engine.ring.endIndex`; stop on 0.8 s of VAD silence after speech or after 6 s; then
   `clip = engine.ring.copy(from: start, to: engine.ring.endIndex).samples`;
   `try VoiceIDService.validateEnrollmentClip(clip)` → on error show `error.userMessage` and redo that phrase.
   After all three: `try await voiceID.enroll(clips, mic: currentMicKind())` (≈ 0.2 s); `inconsistentEnrollment`
   → redo all three. Show a level meter while recording (`processor.levels()`). Settings shows "Voice ID: set up
   on <date>" from `await voiceID.voicePrint?.createdAt`, a "Test it" button (record 2 s → `verify` → show
   "That's you" / "Not sure" / "Not you"), and an "Improve over time" toggle → `setAdaptive(_:)` (off by default).
   "Forget my voice" → `try await voiceID.deleteEnrollment()`.
6. **Not enrolled** = Voice ID can't check → everything behaves as today (fail open). Nudge enrollment once.
