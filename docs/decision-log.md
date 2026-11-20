# Decision log

Decisions D1–D30 are in implementation.md Part C. Changes after 20 Nov 2026 are recorded here.

| Date | # | Change | Why |
|---|---|---|---|
| 2026-11-20 | D3 (changed) | **No Xcode.** Build everything with SwiftPM + Command Line Tools (Swift 6.3.2). `Package.swift` at the root (app + native host) and `Packages/OmiCore` (libraries). `Scripts/bundle.sh` wraps binaries into `Omi.app`. No XcodeGen/project.yml. | Saves ~12 GB; CLT has the macOS 26.5 SDK. Lost: `#Preview`, `@Generable`, App Intents export, Instruments (use signposts + `sample`/`leaks`/`heap` CLIs). Avoid dependencies that need those macros. |
| 2026-11-20 | D4 (changed) | Signing with a self-signed local identity "Omi Local Signing" (`Scripts/make-signing-cert.sh`), used by SHA-1 hash. Designated requirement pins the cert hash, so macOS permissions persist across rebuilds. | No Apple ID/Xcode needed for personal use. |
| 2026-11-20 | Tests | Swift Testing via CLT needs `-F/-rpath` to `CommandLineTools/Library/Developer/Frameworks` → `Scripts/swift-test.sh` (`make test`). | CLT ships Testing.framework outside default search paths. |
| 2026-11-20 | Commits | Local commits allowed, authored as the owner, **no Claude author/co-author trailers**. Never push without asking. | Owner's instruction. |
| 2026-11-20 | Gateway | `.env.local` holds `OMI_OPENAI_BASE`, `OMI_GEMINI_BASE`, `OMI_GATEWAY_KEY` (gitignored). Both endpoints answered 200 in ~0.3 s. | Dev/testing only; the app will use the Keychain. |
