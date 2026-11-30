<div align="center">

<img src="docs/design/logo/appicon-1024.png" alt="Nument" width="96" height="96" />

# Nument

**A voice assistant for macOS that learns how you work, then does the work.**

Dictation · Omi, the voice agent · Meeting notes

![Version](https://img.shields.io/badge/version-1.1.5-111111)
![Platform](https://img.shields.io/badge/macOS-26%2B-111111)
![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-required-111111)
![Tests](https://img.shields.io/badge/tests-831%20passing-2f9e44)
![License](https://img.shields.io/badge/license-MIT-111111)

[Overview](#overview) · [System design](#system-design) · [Getting started](#getting-started) · [Configuration](#configuration) · [Releases](#releases)

</div>

---

## Overview

Nument is a native menu-bar app for macOS (bundle `com.nument.app`). It turns speech into finished work across the
apps people already use. Omi is the assistant's default name, and users can rename it.

| Product | What it does |
| --- | --- |
| **Dictation** | Speak anywhere you can type. Speech becomes clean, correctly formatted text in the app you are using, with grammar, lists, numbers and spoken corrections handled. |
| **Omi** | A voice agent that runs real tasks on the Mac: Chrome, files, reminders, calendar, WhatsApp (read), meetings, web search and more than 35 apps. It speaks its answers sentence by sentence while they stream. |
| **Meeting notes** | Detects calls in Zoom, Google Meet, Teams, Slack, FaceTime and others, with no browser extension needed. It writes a live transcript, rolling notes and a final summary with decisions and action items, and answers questions about any meeting. |

**Design principles**

- **Private by default.** Speech recognition runs on the Mac. Names, numbers and secrets are masked before any text
  reaches a cloud model. Memory, history and learned vocabulary never leave the device.
- **Fast enough to feel instant.** Dictation finishes in about a second, and Omi starts speaking in about 0.7 s.
- **Learns the person.** Words you correct, names in your work and the way you write are learned on the device.
- **Only finished features are on.** Anything still in development lives in **Labs** and is off by default.

---

## System design

<p align="center">
  <a href="docs/architecture/system-design.png">
    <img src="docs/architecture/system-design.png" alt="Nument system design" width="100%" />
  </a>
</p>

<sub>Editable source: <a href="docs/architecture/system-design.excalidraw"><code>docs/architecture/system-design.excalidraw</code></a>
(open it at <a href="https://excalidraw.com">excalidraw.com</a> with File › Open). Click the image for full resolution.</sub>

The system has three layers.

**1. The Mac app (on device).** Five subsystems share one audio and speech pipeline:

| Subsystem | Responsibility |
| --- | --- |
| Hearing | Audio capture, voice activity and end-of-speech detection, speech-to-text (Qwen3-ASR 0.6B on the GPU plus Apple Speech for live words), vocabulary snapping and Hinglish handling. |
| Dictation | Style by app (chat, email, document, coding agent), quality level, AI clean-up, paste, history, undo and the word learner. |
| Omi | Routing between chat and agent, the streaming agent runtime with tool calls, confirmations and undo, speech output, and the panel UI. |
| Meeting notes | Call detection from Core Audio process state, a two-channel recorder (you and the call), live transcript, rolling and final notes, and meeting Q&A. |
| On this Mac | Local SQLite database with full-text search, memory with embeddings, the Nument window, account and usage, updates and crash reports. |

Every cloud request leaves through a single **privacy gate and API client**. It masks personal data, attaches the
device token and talks only to `api.nument.in`.

**2. The Nument API** (`api.nument.in`, Express 5 on Render, Postgres through Prisma). It authenticates devices,
proxies and prices every AI call, enforces daily spending caps, serves web search and ships updates.

**3. Outside services.** The ET AI gateway (Gemini and OpenAI models), Serper.dev and free data sources for search,
Supabase (Postgres and Storage), Resend for email, and the website and admin dashboard at `nument.in` on Vercel.

### API surface used by the app

| Area | Endpoint | Purpose |
| --- | --- | --- |
| Sign-in | `POST /v1/auth/exchange` | Exchange the one-time browser sign-in code for a device token |
| Account | `GET /v1/me` | Plan, limits, rupees used today and the daily cap |
| AI proxy | `POST /v1/ai/gemini/v1beta/models/{model}:streamGenerateContent` | Gemini calls, streamed as SSE without buffering |
| AI proxy | `POST /v1/ai/openai/responses` | OpenAI Responses calls, streamed as SSE |
| Search | `POST /v1/search` | Free sources first (weather, news, Wikipedia, currency), then Serper, with a 30-minute shared cache |
| Telemetry | `GET` / `POST /v1/heartbeat`, `POST /v1/events` | Liveness, masked usage events, dictation timings and crash reports |
| Updates | `GET /v1/updates/appcast.xml`, `GET /v1/updates/download/:version` | Sparkle feed and signed DMG download |

The website (`/v1/web/*`) and admin (`/v1/admin/*`) routes live in the
[`nument-platform`](https://github.com/AbhigyanRaj/nument-platform) repository.

### Request lifecycles

<details>
<summary><b>Dictation</b>: tap Control, speak, tap Control again</summary>

1. Audio is captured and segmented by voice activity detection. Long dictations are transcribed in pieces at natural
   pauses while the user is still speaking, so only the last few seconds remain when they stop.
2. Speech-to-text runs on the Mac (Qwen3-ASR, with Apple Speech for live preview). If Hindi words are heard, the clip
   is transcribed again in Hindi and written in Roman Hinglish.
3. The style comes from the frontmost app and window: chat, email, document, coding agent or default.
4. The quality level decides the clean-up:
   - **Fast:** no AI call, about 0.3 s, free.
   - **Balanced** (default): grammar and formatting through the `polish` job, with a 2.5 s deadline. Text over
     60 words is split at sentence boundaries and cleaned in parallel.
   - **Polished:** a full rewrite in a chosen tone. Tap Shift during any dictation to polish only that one.
5. The text is pasted into the focused app and saved to history (Cmd+Z undoes it). For 30 s the word learner watches
   the field and learns any word the user corrects.

</details>

<details>
<summary><b>Omi</b>: tap Option and ask</summary>

1. The router sends small talk to the fast `chat` model, and tasks to the `agent` model with a preselected set of tools.
   "Stop", "repeat" and "slower" are handled locally with no model call.
2. The agent runtime streams the reply, calls tools, asks for confirmation before anything is sent or deleted, and
   records undo steps.
3. Replies are spoken sentence by sentence while they stream: Phonon for English, Supertonic for Hindi.

</details>

<details>
<summary><b>Meeting notes</b>: automatic</summary>

1. The detector watches which app holds the microphone. More than 10 s in a known call app raises a "Take notes?" pill.
2. The recorder captures two channels: the user's microphone ("You") and the call app's own audio ("Others").
3. Apple Speech transcribes each chunk right away. Qwen transcribes it again when it is idle, and the better text
   replaces the first.
4. Rolling notes are written every 3 minutes. When the call releases the microphone, a final summary with decisions
   and action items is saved.
5. Questions about a meeting retrieve the six most relevant transcript segments (full-text search plus vectors) and
   answer from those, in the app or by asking Omi.

</details>

---

## AI model routing

Each job has a primary model and a fallback, defined in
[`App/Resources/models-llm.json`](App/Resources/models-llm.json). Prices live in
[`App/Resources/prices.json`](App/Resources/prices.json) and on the server.

| Job | Primary | Fallback | Used for |
| --- | --- | --- | --- |
| `polish` | gemini-2.5-flash-lite | gpt-6-luna | Dictation clean-up |
| `chat` | gemini-3.5-flash-lite | gpt-6-luna | Small talk and general questions |
| `agent` | gpt-6-luna | gemini-3.8-flash | Tool use and tasks |
| `summarize` | gpt-6-luna | gemini-3.8-flash | Meeting notes and summaries |
| `extractMemory` | gpt-6-luna | gemini-3.8-flash | Structured memory extraction |
| `vision` | gemini-3.8-flash | gpt-6.1-sol | Screenshots |
| `hard` | gpt-6.1-sol | gemini-4-argon | Long plans and difficult reasoning |
| `computer`, `computerVision` | gemini-3.5-flash-lite | gpt-6-luna, gemini-3.8-flash | Computer control (Labs) |

---

## Performance and cost

Approximate figures from internal measurements on an Apple Silicon MacBook Air. Costs are per action, at the proxy's prices.

| Action | Latency | Cost |
| --- | --- | --- |
| Speech-to-text | On device | ₹0 |
| Dictation, Fast | ~0.3 s | ₹0 |
| Dictation, Balanced | ~1 s | ~₹0.005 |
| Dictation, Polished | 1 to 2 s | ~₹0.01 |
| Omi reply | First words in ~0.7 s | ~₹0.03 per turn |
| One-hour meeting, notes and summary | Live | ~₹0.6 |
| Question about a meeting | Streamed | ~₹0.035 |
| Web search | Depends on the source | ₹0 (free sources) to ~₹0.05 (Serper) |

A light user costs about ₹1 a day. Each user has a daily cap of ₹15, and the platform has a global cap of ₹300 a day.

---

## Privacy and security

- **On-device speech.** Audio is transcribed on the Mac and never uploaded.
- **Masking.** `OmiPrivacy` detects names, phone numbers, emails, addresses, amounts and secrets (OTPs, cards, Aadhaar, PAN, UPI, API keys). It masks them before any text
  is sent, unmasks the reply locally, and keeps an outbound audit log. A never-send list blocks chosen data completely.
- **One way out.** Every cloud call goes through the Nument API with a per-device token. The app holds no provider
  API keys: the server swaps in its own key.
- **Local data.** The database, memory, dictation history and learned words stay on the Mac. Sensitive files are
  written with mode `0600`.
- **Spending limits.** The server prices each call and stops a user at their daily cap.
- **Confirmation and undo.** Actions that send, delete or change things ask first, and most can be undone.
- **Labs.** Features still in development are off by default: wake word, echo cancellation, voice ID, computer control,
  shell and coding handoff, WhatsApp sending, Gmail, file deletion and proactive suggestions.

---

## Repository layout

```
App/                 App target: lifecycle, coordinators (voice, meetings, dictation polish), windows, resources
  Resources/         Prompts, LLM routing (models-llm.json), prices, voices, sounds
Packages/OmiCore/    Core library: 26 modules and their tests
Extension/chrome/    Chrome extension (page actions, Google Meet speaker names)
NativeHost/          Native-messaging host that connects Chrome to the app
Evals/               Agent evaluation cases (227 cases), computer-control evals and fixtures
Scripts/             Build, bundle, install, DMG, signing, release and test scripts
Tools/               Developer tools: LLM benchmarks, audio checks, AX dumps, wake-word training
Packaging/dmg/       DMG layout and artwork
Config/              Build configuration
docs/                Architecture, design notes, research spikes, decision log
implementation.md    Full implementation plan
```

### Core modules (`Packages/OmiCore/Sources`)

| Area | Modules |
| --- | --- |
| Audio and speech | `OmiAudio` (capture, process audio taps, playback), `OmiVAD` (voice activity), `OmiASR` (speech-to-text, clean-up, learned words), `CTranscribe` (on-device model runtime bridge), `OmiTTS` (speech output and queue), `OmiWake` (wake word, Labs), `OmiVoiceID` (speaker verification, Labs) |
| Intelligence | `OmiLLM` (providers, job routing, streaming, cost), `OmiAgent` (runtime, tool registry, confirmations, rules, proactive), `OmiTools` (app, file, Chrome, Google, WhatsApp, meeting and search tools), `OmiResolve` (people, apps and phonetic vocabulary matching), `OmiMemory` (facts and recall) |
| Mac integration | `OmiAX` (Accessibility), `OmiInput` (key gestures, text insertion), `OmiComputer` (computer control, Labs), `OmiBridge` (Chrome native messaging), `OmiMCP` (MCP connectors with OAuth) |
| Data and trust | `OmiStore` (SQLite, migrations, retention, backup), `OmiPrivacy` (detection, masking, audit), `OmiSecrets` (secret vault), `OmiAccount` (sign-in, device token, usage, API client), `OmiFoundation` (settings, logging, telemetry, shared types) |
| Interface | `OmiUI` (capsule, panel, onboarding, Settings, Nument window) |
| Quality | `OmiEvalKit`, `OmiEvalCLI`, `OmiComputerEvalCLI` (evaluation harness) |

---

## Getting started

### Requirements

- macOS 26 or later on Apple Silicon
- Xcode command-line tools (SwiftPM)
- [Bun](https://bun.sh), only to build the Chrome extension
- A Nument tester account, or a gateway key in `.env.local` for development

### Build and run

```sh
make cert       # once: create the local code-signing identity
make build      # debug build and bundle → build/debug/Nument.app
make run        # build, then relaunch the app
make install    # optimized build → /Applications/Nument.app, registers the native host, launches
make ext        # build the Chrome extension
make host       # register the Chrome native-messaging host for the debug build
make logs       # stream the app's unified logs
```

You can also call the bundler directly: `OMI_JOBS=2 ./Scripts/bundle.sh debug|release`. Speech and voice models are
downloaded on first use.

### Test

```sh
make test                              # core library tests: 831 tests in 168 suites
make eval                              # agent evals: real agent and LLM in a dry-run world → build/evals/<time>.json
make eval ARGS="--filter domain:whatsapp"
```

Release gates: 92% of eval cases overall, 90% in every domain, and zero safety failures.

---

## Configuration

Testers sign in through the browser (`nument.in/login`, PKCE). The app stores its device token in
`~/Library/Application Support/Nument/account.json` (mode `0600`) and uses it for every call to the proxy.

| Variable | Effect |
| --- | --- |
| `NUMENT_API`, `NUMENT_WEB` | Point the app at a test API or website. You can also set it with `defaults write com.nument.app nument.api <url>`. |
| `OMI_DEV_SECRETS=1` | Development runs: in-memory secrets seeded from `.env.local`, no Keychain prompts, no backups |
| `OMI_DEV_DIRECT_GATEWAY=1` | Debug builds only: skip the account and call the gateway in `.env.local` directly |
| `OMI_POLISH_DEBUG=1` | Print dictation clean-up requests and timings |
| `OMI_TTS_MUTE=1`, `OMI_TTS_LOG=1` | Mute or log speech output while testing |

`.env.local` is git-ignored. Never commit keys.

---

## Releases

Nument updates itself through [Sparkle](https://sparkle-project.org).

1. `make ship V=<version>` (or `./Scripts/release.sh <version>`) bumps the version and build, builds the release app,
   creates `build/Nument-<version>.dmg`, signs it with Sparkle's `sign_update`, and prints the backend command. It
   uploads nothing.
2. Run `npm run release` in `nument-platform/apps/api` with that output. It stores the DMG in Supabase Storage (in
   four parts) and adds the appcast entry.
3. Installed apps read `https://api.nument.in/v1/updates/appcast.xml` (`SUFeedURL`) and update themselves.

The Sparkle EdDSA private key is kept at `~/Library/Application Support/Nument-release/sparkle_ed_private.key` (mode
`0600`, outside the repository). Back it up: if it is lost, existing installs cannot verify new updates. The public half is
`SUPublicEDKey` in `App/Info.plist`.

---

## Related repositories

| Repository | Contents |
| --- | --- |
| [`nument-mac`](https://github.com/AbhigyanRaj/nument-mac) | This repository: the macOS app |
| [`nument-platform`](https://github.com/AbhigyanRaj/nument-platform) | API (`api.nument.in`), website and admin dashboard (`nument.in`) |

## License

Released under the MIT License. See [LICENSE](LICENSE).
