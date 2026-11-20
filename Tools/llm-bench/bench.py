#!/usr/bin/env python3
"""Streaming latency bench for the chat models behind the gateway (plan B2).

Measures, per model, on a warm keep-alive connection:
  - TTFT: first non-empty text delta
  - first sentence: first time the streamed text holds a complete sentence (what the TTS can start on)
  - total: last byte
with the real system prompt (App/Resources/Prompts/system.md) plus the dynamic "## Now" block, no tools
(the `chat` job). Optional --tools adds the always-sent core tool schemas' size as padding.

Credentials come from the nearest .env.local (OMI_OPENAI_BASE, OMI_GEMINI_BASE, OMI_GATEWAY_KEY) and are never
printed. Usage:
  python3 Tools/llm-bench/bench.py --list
  python3 Tools/llm-bench/bench.py --runs 5 gpt-6-luna gemini-3.8-flash gemini-3.1-flash-lite
"""
import argparse
import http.client
import json
import os
import re
import statistics
import sys
import time
import urllib.parse

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))

PROMPTS = [
    ("en small talk", "English", "hey Omi, how are you?"),
    ("hi small talk", "Hindi (Devanagari script)", "kaise ho Omi? aaj ka din kaisa ja raha hai?"),
    ("en question", "English", "what's the capital of Australia?"),
    ("en chat", "English", "I have my demo on Monday and I'm kind of nervous"),
    ("hi question", "Hindi (Devanagari script)", "chai aur coffee mein se kya better hai?"),
]

SENTENCE_END = re.compile(r"[.!?।](\s|$)|⁂")


def find_env():
    d = os.getcwd()
    for _ in range(10):
        p = os.path.join(d, ".env.local")
        if os.path.exists(p):
            return p
        d = os.path.dirname(d)
    d = ROOT
    for _ in range(10):
        p = os.path.join(d, ".env.local")
        if os.path.exists(p):
            return p
        d = os.path.dirname(d)
    sys.exit("missing .env.local")


def load_env():
    out = {}
    for line in open(find_env(), encoding="utf-8"):
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        if line.startswith("export "):
            line = line[7:]
        k, v = line.split("=", 1)
        v = v.strip()
        if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
            v = v[1:-1]
        out[k.strip()] = v
    return out


ENV = load_env()
KEY = ENV.get("OMI_GATEWAY_KEY") or sys.exit("missing OMI_GATEWAY_KEY")


class Endpoint:
    """One keep-alive HTTPS connection to a base URL (host + path prefix)."""

    def __init__(self, base):
        u = urllib.parse.urlsplit(base.rstrip("/"))
        self.host, self.prefix, self.https = u.netloc, u.path, u.scheme == "https"
        self.conn = None

    def _conn(self):
        if self.conn is None:
            cls = http.client.HTTPSConnection if self.https else http.client.HTTPConnection
            self.conn = cls(self.host, timeout=60)
        return self.conn

    def request(self, method, path, body=None, headers=None):
        for attempt in range(2):
            try:
                c = self._conn()
                c.request(method, self.prefix + path, body=body, headers=headers or {})
                return c.getresponse()
            except (http.client.HTTPException, OSError):
                self.conn = None
                if attempt:
                    raise


OPENAI = Endpoint(ENV["OMI_OPENAI_BASE"]) if ENV.get("OMI_OPENAI_BASE") else None
GEMINI = Endpoint(ENV["OMI_GEMINI_BASE"]) if ENV.get("OMI_GEMINI_BASE") else None


def system_prompt():
    text = open(os.path.join(ROOT, "App/Resources/Prompts/system.md"), encoding="utf-8").read()
    text = re.sub(r"<!--.*?-->\s*", "", text, flags=re.S)
    return text.replace("{{owner_name}}", "Alex").strip()


def now_block(language):
    return ("## Now\nSaturday, 21 November 2026, 10:30 am (Asia/Kolkata) · Frontmost: Google Chrome · "
            f"Voice: owner · Reply language: {language}")


PADDING_TOOLS = None


def core_tool_padding():
    """~ size of the six core tool specs the agent job always sends (text only, for the --tools variant)."""
    return [
        {"type": "function", "name": n, "description": d, "parameters": {"type": "object", "properties": {
            "q": {"type": "string", "description": d}}, "required": ["q"], "additionalProperties": False}, "strict": True}
        for n, d in [
            ("memory_search", "Search what Omi remembers about the owner, their people, projects, plans and past conversations."),
            ("memory_save", "Remember something the owner asked you to remember. Use a short standalone sentence."),
            ("memory_forget", "Forget a memory: give its id from memory.search, or describe it."),
            ("ask_user", "Ask the owner one short question with 2-3 concrete options when WHO or WHICH is unclear."),
            ("report_unsupported", "Say honestly that Omi can't do something yet (no tool for it), with the closest thing it can do."),
            ("tools_load", "Load another pack of tools (only if the tool you need isn't listed already)."),
        ]]


def sse_lines(resp):
    while True:
        line = resp.readline()
        if not line:
            return
        line = line.decode("utf-8", "replace").strip()
        if line.startswith("data:"):
            data = line[5:].strip()
            if data and data != "[DONE]":
                try:
                    yield json.loads(data)
                except json.JSONDecodeError:
                    pass


# Gemini thinking config per model: thinkingBudget 0 first; on http 400 thinkingLevel "minimal", then the default.
THINKING_STEPS = [{"thinkingBudget": 0}, {"thinkingLevel": "minimal"}, None]
THINKING = {}


def call(model, language, user, tools=False, max_tokens=300):
    """Returns dict(ttft, first_sentence, total, text, input_tokens, error)."""
    out = _call(model, language, user, tools, max_tokens)
    while out["error"] == "http_400" and model.startswith("gemini") and THINKING.get(model, 0) < len(THINKING_STEPS) - 1:
        THINKING[model] = THINKING.get(model, 0) + 1
        out = _call(model, language, user, tools, max_tokens)
    return out


def _call(model, language, user, tools, max_tokens):
    sys_text = system_prompt()
    gemini = model.startswith("gemini")
    if gemini:
        body = {
            "systemInstruction": {"parts": [{"text": sys_text + "\n\n" + now_block(language)}]},
            "contents": [{"role": "user", "parts": [{"text": user}]}],
            "generationConfig": {"maxOutputTokens": max_tokens},
        }
        step = THINKING_STEPS[THINKING.get(model, 0)]
        if step:
            body["generationConfig"]["thinkingConfig"] = step
        if tools:
            body["tools"] = [{"functionDeclarations": [
                {"name": t["name"], "description": t["description"], "parameters": {
                    "type": "object", "properties": {"q": {"type": "string"}}, "required": ["q"]}}
                for t in core_tool_padding()]}]
        path = f"/v1beta/models/{model}:streamGenerateContent?alt=sse&key={urllib.parse.quote(KEY, safe='')}"
        headers = {"Content-Type": "application/json", "x-goog-api-key": KEY}
        ep = GEMINI
    else:
        body = {
            "model": model,
            "input": [{"role": "system", "content": sys_text}, {"role": "system", "content": now_block(language)},
                      {"role": "user", "content": user}],
            "stream": True, "store": False, "max_output_tokens": max_tokens, "reasoning": {"effort": "none"},
        }
        if tools:
            body["tools"] = core_tool_padding()
            body["tool_choice"] = "auto"
        path = "/responses"
        headers = {"Content-Type": "application/json", "Authorization": f"Bearer {KEY}"}
        ep = OPENAI
    out = {"ttft": None, "first_sentence": None, "total": None, "text": "", "input_tokens": None, "error": None}
    start = time.perf_counter()
    try:
        resp = ep.request("POST", path, json.dumps(body).encode(), headers)
        if resp.status != 200:
            resp.read()
            out["error"] = f"http_{resp.status}"
            return out
        for ev in sse_lines(resp):
            delta = ""
            if gemini:
                for cand in ev.get("candidates", []):
                    for part in cand.get("content", {}).get("parts", []):
                        delta += part.get("text", "")
                if "usageMetadata" in ev:
                    out["input_tokens"] = ev["usageMetadata"].get("promptTokenCount")
            else:
                if ev.get("type") == "response.output_text.delta":
                    delta = ev.get("delta", "")
                elif ev.get("type") == "response.completed":
                    out["input_tokens"] = (ev.get("response", {}).get("usage") or {}).get("input_tokens")
            if delta:
                t = (time.perf_counter() - start) * 1000
                if out["ttft"] is None and delta.strip():
                    out["ttft"] = t
                out["text"] += delta
                if out["first_sentence"] is None and SENTENCE_END.search(out["text"]):
                    out["first_sentence"] = t
    except Exception as e:  # never print the exception text: it may carry the URL
        out["error"] = type(e).__name__
        if ep.conn:
            ep.conn.close()
        ep.conn = None
    out["total"] = (time.perf_counter() - start) * 1000
    if out["first_sentence"] is None and out["ttft"] is not None:
        out["first_sentence"] = out["total"]
    return out


def list_models():
    names = []
    if OPENAI:
        r = OPENAI.request("GET", "/models", headers={"Authorization": f"Bearer {KEY}"})
        data = json.loads(r.read() or b"{}")
        names += [m.get("id") for m in data.get("data", [])]
    if GEMINI:
        r = GEMINI.request("GET", f"/v1beta/models?pageSize=1000&key={urllib.parse.quote(KEY, safe='')}",
                           headers={"x-goog-api-key": KEY})
        data = json.loads(r.read() or b"{}")
        for m in data.get("models", []):
            if "generateContent" in m.get("supportedGenerationMethods", ["generateContent"]):
                names.append(m.get("name", "").removeprefix("models/"))
    return sorted(n for n in names if n)


def p(values, q):
    v = sorted(x for x in values if x is not None)
    if not v:
        return None
    return v[min(len(v) - 1, max(0, int(round(q * len(v) + 0.4999)) - 1))]


def fmt(x):
    return "-" if x is None else f"{int(round(x)):,}"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("models", nargs="*")
    ap.add_argument("--runs", type=int, default=5, help="runs per prompt")
    ap.add_argument("--prompts", type=int, default=2, help="how many of the built-in prompts")
    ap.add_argument("--tools", action="store_true", help="add the core tool schemas (agent-job shape)")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--json", help="write raw samples here")
    a = ap.parse_args()
    if a.list:
        print("\n".join(list_models()))
        return
    prompts = PROMPTS[: a.prompts]
    rows, raw = [], {}
    for model in a.models:
        call(model, prompts[0][1], "hi")  # warm the connection (not counted)
        samples = []
        for run in range(a.runs):
            for label, lang, user in prompts:
                s = call(model, lang, user, tools=a.tools)
                s["prompt"] = label
                samples.append(s)
                print(f"  {model:24} {label:14} ttft {fmt(s['ttft']):>6}  first {fmt(s['first_sentence']):>6}  "
                      f"total {fmt(s['total']):>6}  {s['error'] or ''}", file=sys.stderr)
        raw[model] = samples
        ok = [s for s in samples if not s["error"] and s["text"]]
        rows.append({
            "model": model, "ok": f"{len(ok)}/{len(samples)}",
            "ttft50": p([s["ttft"] for s in ok], .5), "ttft95": p([s["ttft"] for s in ok], .95),
            "first50": p([s["first_sentence"] for s in ok], .5), "first95": p([s["first_sentence"] for s in ok], .95),
            "total50": p([s["total"] for s in ok], .5),
            "intok": statistics.mean([s["input_tokens"] for s in ok if s["input_tokens"]]) if any(
                s["input_tokens"] for s in ok) else None,
            "samples": {lbl: next((s["text"].strip().replace("\n", " ") for s in ok if s["prompt"] == lbl), "")
                        for lbl, _, _ in prompts},
        })
    print("| Model | OK | TTFT p50 | TTFT p95 | First sentence p50 | First sentence p95 | Total p50 | Input tok |")
    print("|---|---|---|---|---|---|---|---|")
    for r in rows:
        print(f"| {r['model']} | {r['ok']} | {fmt(r['ttft50'])} | {fmt(r['ttft95'])} | {fmt(r['first50'])} | "
              f"{fmt(r['first95'])} | {fmt(r['total50'])} | {fmt(r['intok'])} |")
    for m, i in sorted(THINKING.items()):
        print(f"\n{m}: rejected thinkingBudget 0; ran with {THINKING_STEPS[i] or 'the default thinking config'}")
    print()
    for r in rows:
        for lbl, text in r["samples"].items():
            print(f"- {r['model']} / {lbl}: {text[:200]}")
    if a.json:
        json.dump(raw, open(a.json, "w"), ensure_ascii=False, indent=1)


if __name__ == "__main__":
    main()
