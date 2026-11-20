# Spike: LLM gateway (Step 2.8 / 11)

Measured 20 Nov 2026 from the owner's Mac (Wi-Fi, India) with `Tools/llm-probe` (built on OmiLLM itself).
Gateway: LiteLLM 1.108 in front of OpenAI-style and Gemini-style endpoints. Times in ms; TTFT = request
start → first text delta or complete tool call. Re-run: `cd Tools/llm-probe && swift run -j 2 llm-probe`
(add `stream-check` for the streaming test).

## Model IDs

| ID | Status |
|---|---|
| `gpt-6-luna` | works |
| `gpt-6.1-sol` | works (rejects effort `none`; `low` accepted) |
| `gpt-6.1-terra` | **403 — not enabled for this key** |
| `gpt-transcribe` | **403 — not enabled for this key** (`/audio/transcriptions`) |
| `gemini-3.8-flash` | listed, works |
| `gemini-3.5-flash-lite` | listed (not called) |
| `gemini-3.5-transcribe` | listed (not called) |
| `gemini-3.8-flash-tts`, `gemini-4-argon` | listed (not called) |

OpenAI-side `GET /models` returns an empty list (0 models), so OpenAI IDs can only be confirmed by calling
them. Gemini `GET /v1beta/models` returns 66 models over 2 pages (`nextPageToken`).

## Parameters

| Parameter | Result |
|---|---|
| `store: false` (Responses) | accepted on every call |
| `prompt_cache_key` | accepted (echoed back; response shows `prompt_cache_retention: 24h`) |
| Luna `reasoning.effort` | `none` ✓, `low` ✓, `minimal` ✗ (400 UnsupportedParams) |
| Sol `reasoning.effort` | `none` ✗ (400), `low` ✓ |
| Flash `thinkingConfig` | `thinkingBudget: 0` ✓, `thinkingLevel: low` ✓, `minimal` ✗ (400), `none` ✗ (invalid enum) |
| Gemini function calling | parallel `functionCall` parts with `id`; first part carries `thoughtSignature` |
| Gemini history without signature | accepted with the documented placeholder signature (Luna tool call → Flash answer worked) |
| Gemini auth on POST | header-only `x-goog-api-key` returned 200 in this run, but 404 was seen elsewhere; `GeminiProvider` sends the key as header **and** `?key=` (URL never logged; `key=` scrubbed from errors) |
| Dotted tool names | sent as `weather__get`, decoded back to `weather.get` (live test) |

## Connection: cold vs warm

| Endpoint | Request | Total | TCP+TLS connect | TLS | Reused |
|---|---|---|---|---|---|
| OpenAI | GET models, cold | 274 | 164 | 120 | no |
| OpenAI | GET models, warm | 51 / 53 | 0 | 0 | yes |
| Gemini | GET models, cold | 324 | 161 | 41 | no |
| Gemini | GET models, warm | 322 / 192 | 0 | 0 | yes |

| Model | Short prompt | TTFT | Total |
|---|---|---|---|
| Luna | cold (new session) | 1,117 | 1,120 |
| Luna | pre-warmed | 852 | 853 |
| Flash | cold (new session) | 1,886 | 1,886 |
| Flash | pre-warmed | – (no text delta) | 2,082 |

Pre-warming saves the ~160 ms TCP+TLS setup (single samples; the LLM-call rows are n=1 each).

## Latency (warm connection)

(a) ~70-token prompt, 60 output tokens max. (b) ~4.9k (Luna) / ~6.0k (Flash) input tokens incl. 15 tool
schemas, unique prefix per run. (c) exact repeat of each (b) run. Luna effort `none`; Flash `thinkingBudget: 0`
unless noted.

| Series | OK | TTFT p50 | TTFT p95 | Total p50 | Total p95 | Avg input tok | Avg cached tok |
|---|---|---|---|---|---|---|---|
| Luna (a) short | 10/10 | 1,074 | 2,076 | 1,076 | 2,077 | 75 | 0 |
| Luna (a) short, effort low | 2/2 | 939 | 1,228 | 940 | 1,229 | 75 | 0 |
| Luna (b) 4k + 15 tools | 6/6 | 1,309 | 1,588 | 1,349 | 1,592 | 4,867 | 0 |
| Luna (c) repeat of (b) | 6/6 | 1,204 | 2,169 | 1,236 | 2,202 | 4,867 | 4,864 |
| Flash (a) short | 10/10 | 2,092 | 2,615 | 2,093 | 2,615 | 70 | 0 |
| Flash (a) short, thinkingLevel low | 2/2 | 3,106 | 3,106 | 2,504 | 3,106 | 70 | 0 |
| Flash (b) 4k + 15 tools | 6/6 | 2,682 | 3,139 | 2,682 | 3,140 | 6,023 | 0 |
| Flash (c) repeat of (b) | 6/6 | 2,442 | 3,570 | 2,443 | 3,570 | 6,023 | 2,667 |

Cache hit on repeat: Luna 99.9 % of input tokens, Flash 44 % (implicit caching). p95 with n=6–10 is close to
the max.

## Streaming

| Model | TTFT | Total | Text deltas | Output tok | First → last delta |
|---|---|---|---|---|---|
| Luna (Responses) | 4,439 | 4,541 | 300 | 304 | 98 |
| Luna (Chat Completions) | 4,192 | 4,286 | 334 | 337 | 94 |
| Flash | 2,180 | 5,911 | 14 | 337 | 3,720 |

**The gateway buffers OpenAI-model streams**: all deltas arrive together at the end (both `/responses` and
`/chat/completions`), so Luna's TTFT ≈ its total generation time. Gemini streams incrementally (chunks of
~25 tokens).

## Tool round trips (through `LLMClient`)

| Path | Result | Total (2 calls) |
|---|---|---|
| Luna → Luna | tool call + final answer used the result | 2,150 |
| Flash → Flash | tool call (with signature) + final answer used the result | 4,418 |
| Luna tool call → Flash answer | accepted with placeholder signature, answer used the result | 3,145 |

6 `llm_call` rows recorded, all `ok`; ₹0.057 total. Per-call cost matched the gateway's own `usage.cost`
(e.g. 20 in / 9 out on Luna = $0.0000065).

## Decisions taken in `models-llm.json`

- Luna effort `none` for agent/chat/polish/summarize/extract/classify (`minimal` is rejected; `low` was no faster).
- Flash fallback with `thinkingBudget: 0` (`none`); `low` was ~1 s slower.
- Vision → Flash (low), fallback Sol (low): Terra is 403 for this key.
- Sol efforts `low/medium/high` (no `none`).

## Against the budget (Appendix I: Luna TTFT warm+cached p50 700 / p95 1,500)

Not met through this gateway: Luna warm TTFT p50 ≈ 1,070–1,200 ms, p95 ≈ 2,100 ms, and because the stream is
buffered, longer replies add their full generation time before the first word. Mitigations: keep the spoken
line first and short (C.1), pre-warm on activation, and ask the gateway owners whether stream buffering for
OpenAI models can be disabled.

Generation calls used by the probe and live tests: 84.

## 21 Nov 2026: chat-model benchmark after the prompt shrink (plan B2)

Measured with `python3 Tools/llm-bench/bench.py` (stdlib only, warm keep-alive connection, credentials from
`.env.local`, never printed). Request = the real `system.md` (v2, about 480 words) + the dynamic `## Now` block +
the user line, no tools (the `chat` job shape), Luna effort `none`, Gemini `thinkingBudget: 0`. "First sentence" =
time until the streamed text holds a complete sentence, which is when TTS can start. Times in ms.

Run 1: 5 runs x 2 prompts (English and Hinglish small talk) per model.

| Model | OK | TTFT p50 | TTFT p95 | First sentence p50 | First sentence p95 | Total p50 | Input tok |
|---|---|---|---|---|---|---|---|
| gpt-6-luna | 10/10 | 1,026 | 1,079 | 1,026 | 1,079 | 1,026 | 762 |
| gemini-3.8-flash | 10/10 | 2,497 | 3,969 | 2,497 | 3,969 | 2,497 | 791 |
| gemini-3.1-flash-lite | 10/10 | 709 | 1,034 | 709 | 1,034 | 710 | 791 |
| gemini-3.5-flash | 10/10 | 1,236 | 3,361 | 1,236 | 3,361 | 1,236 | 791 |
| gemini-3.6-flash | 10/10 | 1,045 | 3,425 | 1,045 | 3,425 | 1,045 | 791 |
| gemini-3.7-flash | 10/10 | 2,337 | 6,165 | 2,337 | 6,165 | 2,337 | 791 |
| gemini-3.5-flash-lite | 0/10 | http 400 with `thinkingBudget: 0` | | | | | |
| gemini-flash-lite-latest | 0/10 | http 400 with `thinkingBudget: 0` | | | | | |

Run 2: 2 runs x 5 prompts (small talk EN/HI, a fact question, an emotional chat line, a Hindi opinion question).

| Model | OK | TTFT p50 | TTFT p95 | Total p50 |
|---|---|---|---|---|
| gpt-6-luna | 10/10 | 1,037 | 1,421 | 1,038 |
| gemini-3.1-flash-lite | 10/10 | 858 | 1,050 | 858 |
| gemini-3.6-flash | 10/10 | 1,182 | 1,957 | 1,182 |
| gpt-6-luna + core tool schemas (agent shape) | 10/10 | 1,077 | 2,268 | 1,078 |
| gemini-3.1-flash-lite + core tool schemas | 10/10 | 852 | 1,408 | 853 |

Run 3 (non-reasoning Flash / Flash-Lite, thinking off where accepted): 5 runs x 5 prompts per model.

| Model | Thinking config | OK | TTFT p50 | TTFT p95 | Total p50 | Quality sanity (5 prompts, Hindi in Devanagari) |
|---|---|---|---|---|---|---|
| gpt-6-luna | effort none | 25/25 | 1,032 | 1,643 | 1,033 | good |
| gemini-2.5-flash | budget 0 | 25/25 | 835 | 1,019 | 835 | poor: answered English in Hindi, gendered verb (समझ सकती) |
| gemini-2.5-flash-lite | budget 0 | 25/25 | 706 | 829 | 706 | poor: Roman Hinglish, leaked its own reasoning |
| gemini-flash-lite-latest | budget 0 rejected (400), minimal | 25/25 | 627 | 779 | 627 | good |
| gemini-3.1-flash-lite | budget 0 | 25/25 | 735 | 1,035 | 735 | mixed: non sequiturs, gendered verb, invented facts |
| gemini-3.1-flash-lite-preview | budget 0 | 25/25 | 726 | 982 | 726 | mixed: non sequiturs |
| gemini-3.5-flash-lite | budget 0 rejected (400), minimal | 25/25 | 698 | 806 | 698 | good: short, on persona, Devanagari, no gendered verbs; sometimes adds ⁂ details to a chat question |

Findings:
- For one-line replies every model delivers the whole reply in one or two chunks, so TTFT ≈ first sentence ≈ total;
  Gemini's real streaming only helps on long replies, which the 20-word spoken line rules out.
- gemini-3.5-flash-lite and gemini-flash-lite-latest are clearly sub-second (p95 under 820 ms) with acceptable
  quality. `-latest` is an alias that can change underneath us, so the pinned gemini-3.5-flash-lite is routed
  (about 70 ms slower at p50).
- gemini-3.8 / 3.7 Flash think by default and sit at 2.3 to 2.5 s p50.

Decision: `chat` → gemini-3.5-flash-lite (effort `minimal`, first-token timeout 3 s), fallback gpt-6-luna. `agent`
stays on Luna. `AgentRuntime` uses `chat` for a whole turn only when `ToolRegistry.preselect` finds nothing beyond
core, there is no selection or page context, and the utterance has no action verb or first-person possessive
(`ChatRouting`). Core tools stay attached, so a chat turn can still call memory.search, report_unsupported or
tools.load. Cost: Flash-Lite is 3x Luna's input and 5x its output price, which is about ₹0.002 more per chat
turn. The prompt shrink also halves a chat request, from about 1,500 to about 760 input tokens.
