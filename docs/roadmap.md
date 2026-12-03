# Roadmap

## 1.2 "Intelligent Omi" (in progress)

Plan: Omi speaks English only, meetings handle mixed English/Hindi, Omi knows what's open, acts in one round when it can, runs long jobs in the background, controls apps with its own visible cursor and starts learning from feedback.

### Shipped in the 1.2 branch

| Area | What | Commit |
|---|---|---|
| Voice | Omi always speaks English (understands Hindi and Hinglish); stray Devanagari is romanized before speech | 83eafaa |
| Meetings | Mixed-script text kept, Hindi romanized word by word, language cross-check per chunk, shorter overlapping chunks, hint words, English notes | 83eafaa |
| Mic | Open only while dictating, talking to Omi or in a meeting | 83eafaa |
| Metrics | Speech end to first audio, per turn | 83eafaa |
| Awareness | "What's open": Chrome tabs, what plays, next event, running apps, every turn | 15e3991 |
| Media | YouTube and sites reuse open tabs; other sound pauses | 15e3991 |
| Speed | One model round for verified simple actions; "On it." after 700 ms; tool signature index (no tools.load round); accessibility reads capped at 100 ms; Qwen final wait capped at 1.2 s | 899312f, 3c87d2e |
| Talking over Omi | "go on", "say that again", "louder", "softer" | 97dbaef |
| Follow-ups | Numbered tool results kept for "open the second one" | 1f24075 |
| Screen reading | On-device OCR before any paid vision call | 9587b15 |
| Terminal | Always on: reads run at once, changes need a spoken yes | 20729e7 |
| Native apps | `script.run` (AppleScript/JXA) with read/write classification | f600c6f |
| GitHub | Repos and numbered commits via gh, the public API or a local clone | 8524679 |
| Omi cursor | Visible Omi cursor overlay; the owner's pointer never moves; Omi's events are tagged; pauses while the owner uses the Mac | 5795c14 |
| Menus | Menu-bar commands by path through accessibility | 95cacb1 |
| Long tasks | `task.start` / `task.status` / `task.cancel`: background worker on the thinking model (60 steps, 8 min, ₹10) | 7329966 |
| Learning | Feedback rewards from the next turn; workflow memory from multi-step runs that worked; JSONL trace export | cc19b2f |
| Evals | `omi-eval --mode real` (captured context only, Labs as shipped, speculative turns); 1.2 cases (aware, terminal, github, tasks) | e53fc31 |
| Editors | `editor.open`: a project or file in Cursor, VS Code, Windsurf, Zed or Xcode, at a line | 4addc10 |
| Out of Labs | WhatsApp sending and Gmail (they confirm before sending); tools still in Labs say which switch turns them on | 4addc10, 9d3933f |
| Websites | "Open Gmail" switches to its Chrome tab or opens the site, never a Mac app | d0c1dd9, ea18a41 |
| Files | `files.read`: text inside PDFs, Word, RTF and text files (keys and credentials refused) | 2bbd890 |
| Evals | `omi-eval --suite hard`: 45 cases with real background workers, 5 to 7 turn conversations, messy Hinglish speech, reasoning and hard safety | 0de1ce1 |
| Robustness | Owner-only text for acknowledgements ("ok" never runs instructions from a chat); a false "can't" is bounced when the tool exists; quick questions never start background jobs | 09cbcb0 |

### Still open for 1.2

| # | Task | Why it waits |
|---|---|---|
| D1 | Smart Turn v3 end-of-turn model (CoreML) | Needs a model conversion run; silence detection stays meanwhile |
| D2 | Router tiers with an orchestrator lane | Background worker covers long jobs today |
| D6 | Speculative read-only tools on stable partials | After the latency eval |
| D8 | Agent model bake-off (accuracy and first audio) | Paid eval runs |
| E4 | "this/that" resolution ladder (selection, page, AX text, OCR) | |
| E6 | Learned preferences (YouTube vs Spotify, profiles, folders) | Builds on feedback data |
| F7 | Gmail important-mail summary and drafts through Chrome | |
| F8 | VS Code / Cursor: run tests from the editor (open at a line shipped) | |
| G3, G4, G7, G8 | Stable AX ids, menu index in perception, speculative multi-action, DOM iframes | |
| J3, J4, J5 | Latency eval on recorded clips, computer-use suites, long-task suite | |
| A7 | Meeting ASR eval (WER per language) | Needs recorded mixed-language clips |

### Known limitations

| Area | Limitation |
|---|---|
| Money math | Amounts are masked before the cloud model, so Omi can't split a bill or add up invoices; a local calculator over unmasked values would fix it |
| Keyword guards | "Long job or quick question", pack keywords and the false-"can't" bounce match words, so a phrasing they don't expect slips past; the D3 on-device intent classifier (example sentences, embeddings) replaces them |
| Model variance | The hard suite swings a few points between runs on the same code; gates are checked on more than one run |

### Next version (P2)

| # | Idea |
|---|---|
| K1 | Clean up each dictated sentence while speaking |
| K2 | macOS 26 SpeechAnalyzer for live words |
| K3 | Screen-aware name biasing (window text, contacts, attendees) |
| K4 | Voice edits on the selection or last dictation ("shorter", "formal") |
| K5 | Ghost reply, promise tracker, writes-like-you, per-person language, whisper mode, evening recap |
| I3 | Teach once: "Omi, watch this" records a routine |
