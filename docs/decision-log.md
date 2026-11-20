# Decision log

Decisions D1–D30 are in implementation.md Part C. Changes after 20 Nov 2026 are recorded here.

| Date | # | Change | Why |
|---|---|---|---|
| 2026-11-20 | D3 (changed) | **No Xcode.** Build everything with SwiftPM + Command Line Tools (Swift 6.3.2). `Package.swift` at the root (app + native host) and `Packages/OmiCore` (libraries). `Scripts/bundle.sh` wraps binaries into `Omi.app`. No XcodeGen/project.yml. | Saves ~12 GB; CLT has the macOS 26.5 SDK. Lost: `#Preview`, `@Generable`, App Intents export, Instruments (use signposts + `sample`/`leaks`/`heap` CLIs). Avoid dependencies that need those macros. |
| 2026-11-20 | D4 (changed) | Signing with a self-signed local identity "Omi Local Signing" (`Scripts/make-signing-cert.sh`), used by SHA-1 hash. Designated requirement pins the cert hash, so macOS permissions persist across rebuilds. | No Apple ID/Xcode needed for personal use. |
| 2026-11-20 | Tests | Swift Testing via CLT needs `-F/-rpath` to `CommandLineTools/Library/Developer/Frameworks` → `Scripts/swift-test.sh` (`make test`). | CLT ships Testing.framework outside default search paths. |
| 2026-11-20 | Commits | Local commits allowed, authored as the owner, **no Claude author/co-author trailers**. Never push without asking. | Owner's instruction. |
| 2026-11-20 | Gateway | `.env.local` holds `OMI_OPENAI_BASE`, `OMI_GEMINI_BASE`, `OMI_GATEWAY_KEY` (gitignored). Both endpoints answered 200 in ~0.3 s. | Dev/testing only; the app will use the Keychain. |
| 2026-11-20 | D5 (interim) | v1 wake detection = `PhraseSpotter` over Apple's on-device live transcription (en-IN), matching "Hey Omi"/"Omi" incl. common mishearings; trained openWakeWord models replace it later (Step 9). | No training data/Colab run yet; gets "Hey Omi" working now, fully on device. Voice ID still gates personal data. |
| 2026-11-20 | Gateway | OpenAI-model streams are buffered by the gateway (Luna TTFT ≈ 1.1 s p50); `gpt-6.1-terra` and `gpt-transcribe` are 403 for the key → vision uses Flash; cloud STT fallback = `gemini-3.5-transcribe`. | Measured by the LLM probe (docs/spike-llm.md). |
| 2026-11-20 | Audio | Idle capture uses a separate input-only HAL unit on the built-in mic (engine only plays); voice-processing mode only while active, falls back if it can't start. | AVAudioEngine can't share one unit across different in/out devices (-10851). |
| 2026-11-20 | D6 (changed) | Keys: **Option tap = Omi** (tap again to close), **Control tap = dictation** (tap again to insert), Esc cancels both; also "Hey Omi"/"Omi". No double-tap → both open instantly. | Owner's request. |
