// Content script injected on demand. Exposes globalThis.__omi.run(cmd, args).
// Builds a compact accessibility-like snapshot, acts on elements by ref, extracts readable text,
// controls <video>, reads the selection. Page content is untrusted: it is returned as data only.
import { Readability } from "@mozilla/readability";
import type { Action, SnapshotElement } from "../shared/protocol";
import { agentAct, agentSnapshot } from "./agent";

type Ctx = { refs: Map<string, WeakRef<Element>>; byEl: WeakMap<Element, string>; next: number };

const g = globalThis as unknown as { __omi?: { run: (cmd: string, args: any) => Promise<unknown> }; __omiCtx?: Ctx };
const ctx: Ctx = g.__omiCtx ?? (g.__omiCtx = { refs: new Map(), byEl: new WeakMap(), next: 1 });

const INTERACTIVE = "a[href],button,input,select,textarea,summary,[role=button],[role=link],[role=menuitem],[role=tab],[role=checkbox],[role=radio],[role=switch],[role=option],[role=combobox],[role=textbox],[contenteditable=''],[contenteditable=true],[tabindex]:not([tabindex='-1'])";
const MEANINGFUL = "h1,h2,h3,[role=heading],[role=row],[role=listitem],[role=dialog],[role=alert],label";
const RISKY = /\b(buy|pay|place order|checkout|purchase|submit|send|post|publish|delete|remove|confirm|transfer|book now|subscribe)\b/i;

function refFor(el: Element): string {
  let r = ctx.byEl.get(el);
  if (!r) { r = `e${ctx.next++}`; ctx.byEl.set(el, r); ctx.refs.set(r, new WeakRef(el)); }
  return r;
}
function elFor(ref: string): HTMLElement {
  const el = ctx.refs.get(ref)?.deref();
  if (!el || !el.isConnected) throw Object.assign(new Error(`element ${ref} is gone`), { code: "NOT_FOUND" });
  return el as HTMLElement;
}
function visible(el: Element): boolean {
  const s = getComputedStyle(el);
  if (s.visibility === "hidden" || s.display === "none" || Number(s.opacity) === 0) return false;
  const r = el.getBoundingClientRect();
  return r.width > 1 && r.height > 1;
}
function inViewport(el: Element): boolean {
  const r = el.getBoundingClientRect();
  return r.bottom > 0 && r.right > 0 && r.top < innerHeight && r.left < innerWidth;
}
function clean(s: string | null | undefined, max = 120): string {
  const t = (s ?? "").replace(/\s+/g, " ").trim();
  return t.length > max ? t.slice(0, max - 1) + "…" : t;
}
function accessibleName(el: Element): string {
  const aria = el.getAttribute("aria-label");
  if (aria) return clean(aria);
  const by = el.getAttribute("aria-labelledby");
  if (by) {
    const t = by.split(/\s+/).map(id => document.getElementById(id)?.textContent ?? "").join(" ");
    if (t.trim()) return clean(t);
  }
  if (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement || el instanceof HTMLSelectElement) {
    const lab = el.labels?.[0]?.textContent;
    if (lab) return clean(lab);
    if ("placeholder" in el && el.placeholder) return clean(el.placeholder);
  }
  const text = (el as HTMLElement).innerText ?? el.textContent;
  if (text && text.trim()) return clean(text);
  return clean(el.getAttribute("title") ?? el.getAttribute("alt") ?? (el as HTMLElement).dataset?.tooltip ?? "");
}
function roleOf(el: Element): string {
  const explicit = el.getAttribute("role");
  if (explicit) return explicit;
  const tag = el.tagName.toLowerCase();
  if (tag === "a") return "link";
  if (tag === "button" || tag === "summary") return "button";
  if (tag === "select") return "combobox";
  if (tag === "textarea") return "textbox";
  if (tag === "input") {
    const t = (el as HTMLInputElement).type;
    if (t === "checkbox" || t === "radio") return t;
    if (t === "submit" || t === "button") return "button";
    return "textbox";
  }
  if (/^h[1-6]$/.test(tag)) return "heading";
  if ((el as HTMLElement).isContentEditable) return "textbox";
  return tag;
}
function collect(root: Document | ShadowRoot, out: Element[]) {
  root.querySelectorAll(`${INTERACTIVE},${MEANINGFUL}`).forEach(el => out.push(el));
  root.querySelectorAll("*").forEach(el => { if (el.shadowRoot) collect(el.shadowRoot, out); });
}

function snapshot(args: { maxElements?: number; maxChars?: number }) {
  const maxEl = args.maxElements ?? 300, maxChars = args.maxChars ?? 12000;
  const all: Element[] = [];
  collect(document, all);
  const items: SnapshotElement[] = [];
  for (const el of all) {
    if (!visible(el)) continue;
    const role = roleOf(el), name = accessibleName(el);
    if (!name && role !== "textbox" && role !== "combobox") continue;
    const states: string[] = [];
    if ((el as HTMLButtonElement).disabled || el.getAttribute("aria-disabled") === "true") states.push("disabled");
    if ((el as HTMLInputElement).checked || el.getAttribute("aria-checked") === "true") states.push("checked");
    if (el.getAttribute("aria-expanded") === "true") states.push("expanded");
    if (el.getAttribute("aria-selected") === "true") states.push("selected");
    const value = el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement || el instanceof HTMLSelectElement
      ? clean(el instanceof HTMLInputElement && el.type === "password" ? "••••" : el.value, 80) : undefined;
    const isRisky = (role === "button" || role === "link" || (el as HTMLInputElement).type === "submit") && RISKY.test(name);
    items.push({ ref: refFor(el), role, name, value: value || undefined, states: states.length ? states : undefined, inViewport: inViewport(el), risky: isRisky || undefined });
  }
  items.sort((a, b) => Number(b.inViewport) - Number(a.inViewport));
  const lines: string[] = [`[page] ${clean(document.title, 100)} · ${location.host}`];
  let chars = lines[0].length, count = 0;
  for (const it of items) {
    if (count >= maxEl) break;
    const line = `${it.ref} ${it.role} "${it.name}"${it.value ? ` value="${it.value}"` : ""}${it.states ? ` (${it.states.join(",")})` : ""}${it.risky ? " [risky]" : ""}${it.inViewport ? "" : " (offscreen)"}`;
    if (chars + line.length > maxChars) break;
    lines.push(line); chars += line.length + 1; count++;
  }
  return { title: document.title, url: location.href, text: lines.join("\n"), elements: items.slice(0, count), truncated: count < items.length };
}

async function settle(maxMs = 2000, quietMs = 150) {
  await new Promise<void>(resolve => {
    let timer = setTimeout(done, quietMs);
    const hard = setTimeout(done, maxMs);
    const mo = new MutationObserver(() => { clearTimeout(timer); timer = setTimeout(done, quietMs); });
    mo.observe(document, { subtree: true, childList: true, attributes: true, characterData: true });
    function done() { mo.disconnect(); clearTimeout(timer); clearTimeout(hard); resolve(); }
  });
}
function center(el: Element) { const r = el.getBoundingClientRect(); return { clientX: r.left + r.width / 2, clientY: r.top + r.height / 2 }; }
function setNativeValue(el: HTMLInputElement | HTMLTextAreaElement, v: string) {
  const proto = el instanceof HTMLTextAreaElement ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
  Object.getOwnPropertyDescriptor(proto, "value")?.set?.call(el, v);
  el.dispatchEvent(new Event("input", { bubbles: true }));
  el.dispatchEvent(new Event("change", { bubbles: true }));
}

async function act(args: { actions: Action[] }) {
  const results: unknown[] = [];
  for (const a of args.actions) {
    switch (a.op) {
      case "click": case "hover": {
        const el = elFor(a.ref);
        el.scrollIntoView({ block: "center", inline: "center" });
        const c = center(el), o = { bubbles: true, cancelable: true, composed: true, ...c };
        el.dispatchEvent(new PointerEvent("pointerover", o)); el.dispatchEvent(new MouseEvent("mouseover", o));
        if (a.op === "click") {
          el.dispatchEvent(new PointerEvent("pointerdown", o)); el.dispatchEvent(new MouseEvent("mousedown", o));
          el.focus?.();
          el.dispatchEvent(new PointerEvent("pointerup", o)); el.dispatchEvent(new MouseEvent("mouseup", o));
          el.click();
        }
        break;
      }
      case "type": {
        const el = elFor(a.ref);
        el.focus();
        if (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement) {
          setNativeValue(el, (a.clear ? "" : el.value) + a.text);
        } else if (el.isContentEditable) {
          if (a.clear) { document.execCommand("selectAll"); document.execCommand("delete"); }
          document.execCommand("insertText", false, a.text);
        } else throw Object.assign(new Error(`${a.ref} is not editable`), { code: "BAD_REQUEST" });
        break;
      }
      case "select": {
        const el = elFor(a.ref);
        if (!(el instanceof HTMLSelectElement)) throw Object.assign(new Error(`${a.ref} is not a select`), { code: "BAD_REQUEST" });
        const opt = Array.from(el.options).find(o => o.value === a.value || clean(o.text).toLowerCase() === a.value.toLowerCase());
        if (!opt) throw Object.assign(new Error(`no option ${a.value}`), { code: "NOT_FOUND" });
        el.value = opt.value; el.dispatchEvent(new Event("change", { bubbles: true }));
        break;
      }
      case "check": {
        const el = elFor(a.ref) as HTMLInputElement;
        if (Boolean(el.checked) !== a.checked) el.click();
        break;
      }
      case "press": {
        const el = a.ref ? elFor(a.ref) : (document.activeElement as HTMLElement | null) ?? document.body;
        const o = { key: a.key, bubbles: true, cancelable: true, composed: true };
        el.dispatchEvent(new KeyboardEvent("keydown", o)); el.dispatchEvent(new KeyboardEvent("keyup", o));
        if (a.key === "Enter" && el instanceof HTMLInputElement) el.form?.requestSubmit?.();
        break;
      }
      case "scroll":
        scrollBy({ top: (a.direction === "down" ? 1 : -1) * (a.amount ?? Math.round(innerHeight * 0.8)), behavior: "instant" as ScrollBehavior });
        break;
    }
    await settle();
    results.push({ op: a.op, ok: true });
  }
  return { results, url: location.href, title: document.title };
}

function read(args: { maxChars?: number }) {
  const max = args.maxChars ?? 6000;
  let title = document.title, text = "";
  try {
    const art = new Readability(document.cloneNode(true) as Document).parse();
    if (art?.textContent) { title = art.title || title; text = art.textContent; }
  } catch { /* fall back below */ }
  if (!text) text = document.body?.innerText ?? "";
  text = text.replace(/\n{3,}/g, "\n\n").trim();
  return { title, url: location.href, text: text.slice(0, max), truncated: text.length > max };
}

function media(args: { op: "play" | "pause" | "toggle" | "volume" | "seek" | "state"; value?: number }) {
  const v = Array.from(document.querySelectorAll("video")).sort((a, b) => b.clientWidth - a.clientWidth)[0];
  if (!v) throw Object.assign(new Error("no video on this page"), { code: "NOT_FOUND" });
  if (args.op === "play") void v.play();
  if (args.op === "pause") v.pause();
  if (args.op === "toggle") v.paused ? void v.play() : v.pause();
  if (args.op === "volume" && typeof args.value === "number") v.volume = Math.max(0, Math.min(1, args.value));
  if (args.op === "seek" && typeof args.value === "number") v.currentTime = Math.max(0, v.currentTime + args.value);
  return { paused: v.paused, volume: v.volume, currentTime: v.currentTime, duration: v.duration };
}

async function waitFor(args: { text?: string; selector?: string; timeoutMs?: number }) {
  const deadline = Date.now() + (args.timeoutMs ?? 8000);
  while (Date.now() < deadline) {
    if (args.text && document.body?.innerText.includes(args.text)) return { found: true };
    if (args.selector && document.querySelector(args.selector)) return { found: true };
    await new Promise(r => setTimeout(r, 200));
  }
  throw Object.assign(new Error("timed out waiting"), { code: "TIMEOUT" });
}

function selection() {
  const s = getSelection()?.toString() ?? "";
  return { text: s.slice(0, 4000), title: document.title, url: location.href };
}

g.__omi = {
  async run(cmd: string, args: any) {
    switch (cmd) {
      case "page.snapshot": return args?.mode === "agent" ? agentSnapshot(args) : snapshot(args ?? {});
      case "page.act": return args?.mode === "agent" ? agentAct(args) : act(args);
      case "page.read": return read(args ?? {});
      case "page.wait": return waitFor(args ?? {});
      case "page.selection": return selection();
      case "media.control": return media(args);
      default: throw Object.assign(new Error(`unknown command ${cmd}`), { code: "BAD_REQUEST" });
    }
  },
};
