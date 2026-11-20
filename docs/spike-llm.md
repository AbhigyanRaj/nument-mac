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
