// Agent mode for the computer-use agent (Omi `computer.do`): a reading-order snapshot of the whole page (interactive
// elements with question context, options, values, states and screen rects, plus visible text blocks) and a batch
// executor that acts by ref, verifies each action and stops at the first failure. Password, one-time-code and card
// fields are marked `secure` and are never typed into, whatever the caller asks.

type Ctx = { refs: Map<string, WeakRef<Element>>; byEl: WeakMap<Element, string>; next: number };
const g = globalThis as unknown as { __omiCtx?: Ctx };
const ctx: Ctx = g.__omiCtx ?? (g.__omiCtx = { refs: new Map(), byEl: new WeakMap(), next: 1 });

const INTERACTIVE = [
  "a[href]", "button", "input:not([type=hidden])", "select", "textarea", "summary",
  "[role=button]", "[role=link]", "[role=menuitem]", "[role=menuitemcheckbox]", "[role=menuitemradio]", "[role=tab]",
  "[role=checkbox]", "[role=radio]", "[role=switch]", "[role=option]", "[role=combobox]", "[role=listbox]",
  "[role=textbox]", "[role=searchbox]", "[role=slider]", "[role=spinbutton]", "[role=treeitem]",
  "[contenteditable='']", "[contenteditable=true]",
].join(",");
const TEXTY = "h1,h2,h3,h4,h5,h6,[role=heading],[role=alert],[role=status],p,li,td,th,dt,dd,label,legend,figcaption,blockquote,pre,div,span";
const RISKY = /\b(buy|pay|place order|checkout|purchase|submit|send|post|publish|delete|remove|confirm|transfer|book now|subscribe|sign up|register)\b/i;
const SECURE_AUTOCOMPLETE = /\b(one-time-code|cc-number|cc-csc|cc-exp|current-password|new-password)\b/i;
const SECURE_WORDS = /\b(otp|one[- ]?time|passcode|password|cvv|cvc|card ?number|security code|verification code|pin)\b/i;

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
function clean(s: string | null | undefined, max = 140): string {
  const t = (s ?? "").replace(/\s+/g, " ").trim();
  return t.length > max ? t.slice(0, max - 1) + "…" : t;
}
function visible(el: Element): boolean {
  const s = getComputedStyle(el);
  if (s.visibility === "hidden" || s.display === "none" || Number(s.opacity) === 0) return false;
  const r = el.getBoundingClientRect();
  return r.width > 1 && r.height > 1;
}
function inViewport(r: DOMRect): boolean { return r.bottom > 0 && r.right > 0 && r.top < innerHeight && r.left < innerWidth; }
function textOf(el: Element | null | undefined): string { return clean((el as HTMLElement | null)?.innerText ?? el?.textContent ?? ""); }

export function roleOf(el: Element): string {
  const explicit = el.getAttribute("role");
  if (explicit) return explicit === "searchbox" ? "textbox" : explicit;
  const tag = el.tagName.toLowerCase();
  if (tag === "a") return "link";
  if (tag === "button" || tag === "summary") return "button";
  if (tag === "select") return "combobox";
  if (tag === "textarea") return "textarea";
  if (tag === "input") {
    const t = (el as HTMLInputElement).type;
    if (t === "checkbox" || t === "radio") return t;
    if (t === "submit" || t === "button" || t === "reset" || t === "image") return "button";
    if (t === "range") return "slider";
    return "textbox";
  }
  if ((el as HTMLElement).isContentEditable) return "textbox";
  return tag;
}

function labelledBy(el: Element): string {
  const by = el.getAttribute("aria-labelledby");
  if (!by) return "";
  return clean(by.split(/\s+/).map(id => document.getElementById(id)?.textContent ?? "").join(" "));
}
function nameOf(el: Element): string {
  const aria = el.getAttribute("aria-label");
  if (aria) return clean(aria);
  const by = labelledBy(el);
  if (by) return by;
  if (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement || el instanceof HTMLSelectElement) {
    const lab = el.labels?.[0];
    if (lab) {
      const own = clean(lab.innerText);
      if (own) return own;
    }
    if ("placeholder" in el && el.placeholder) return clean(el.placeholder);
    if (el.title) return clean(el.title);
    if (el.name) return clean(el.name);
  }
  const role = roleOf(el);
  if (role === "listbox" || role === "combobox") {
    const cur = el.querySelector("[aria-selected=true]") ?? el;
    return textOf(cur);
  }
  const text = textOf(el);
  if (text) return text;
  return clean(el.getAttribute("title") ?? el.getAttribute("alt") ?? (el as HTMLElement).dataset?.tooltip ?? "");
}

/** The question / group title an input belongs to ("Year of study"), from ARIA groups, fieldsets or the nearest card. */
function contextOf(el: Element, name: string): string {
  const group = el.closest("[role=radiogroup],[role=group],[role=listbox],fieldset,[role=list],[role=listitem],[role=region],form");
  for (let a: Element | null = el.parentElement, depth = 0; a && depth < 7; a = a.parentElement, depth++) {
    const by = labelledBy(a);
    if (by && by !== name) return by;
    if (a.tagName === "FIELDSET") {
      const lg = a.querySelector("legend");
      if (lg) return textOf(lg);
    }
    const role = a.getAttribute("role");
    const al = a.getAttribute("aria-label");
    if (al && (role === "radiogroup" || role === "group" || a.tagName === "FIELDSET")) return clean(al);
    if (role === "listitem" || role === "radiogroup" || role === "group" || a === group || a.tagName === "FORM") {
      const head = a.querySelector("[role=heading],h1,h2,h3,h4,h5,h6,legend");
      if (head && !head.contains(el)) {
        const t = textOf(head);
        if (t && t !== name) return t;
      }
    }
  }
  return "";
}

function isSecure(el: Element, name: string): boolean {
  if (!(el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement || (el as HTMLElement).isContentEditable)) return false;
  if (el instanceof HTMLInputElement && el.type === "password") return true;
  const ac = el.getAttribute("autocomplete") ?? "";
  if (SECURE_AUTOCOMPLETE.test(ac)) return true;
  const hay = [name, el.getAttribute("name"), el.id, el.getAttribute("placeholder")].join(" ");
  return SECURE_WORDS.test(hay);
}

function optionsOf(el: Element): string[] | undefined {
  if (el instanceof HTMLSelectElement) return Array.from(el.options).map(o => clean(o.text, 60)).filter(Boolean).slice(0, 40);
  const role = roleOf(el);
  if (role !== "listbox" && role !== "combobox") return undefined;
  const ctl = el.getAttribute("aria-controls") ?? el.getAttribute("aria-owns");
  const scope = (ctl && document.getElementById(ctl)) || el.closest("[role=listitem],.dd,[data-dropdown]") || el.parentElement || el;
  const opts = Array.from(scope.querySelectorAll("[role=option]")).map(o => clean(o.getAttribute("aria-label") ?? o.textContent, 60));
  return opts.length ? opts.filter(Boolean).slice(0, 40) : undefined;
}

function valueOf(el: Element, secure: boolean): string | undefined {
  if (el instanceof HTMLInputElement) {
    if (el.type === "checkbox" || el.type === "radio") return undefined;
    if (secure) return el.value ? "••••" : "";
    return clean(el.value, 200);
  }
  if (el instanceof HTMLTextAreaElement) return secure ? (el.value ? "••••" : "") : clean(el.value, 300);
  if (el instanceof HTMLSelectElement) return clean(el.selectedOptions[0]?.text ?? "", 80);
  const role = roleOf(el);
  if (role === "listbox" || role === "combobox") {
    const v = (el as HTMLElement).dataset?.value;
    if (v !== undefined) return clean(v, 80);
    return clean(el.querySelector("[aria-selected=true]")?.textContent ?? "", 80);
  }
  if ((el as HTMLElement).isContentEditable) return clean((el as HTMLElement).innerText, 300);
  if (role === "slider" || role === "spinbutton") return el.getAttribute("aria-valuenow") ?? undefined;
  return undefined;
}

function collect(root: Document | ShadowRoot, sel: string, out: Element[]) {
  root.querySelectorAll(sel).forEach(el => out.push(el));
  root.querySelectorAll("*").forEach(el => { if (el.shadowRoot) collect(el.shadowRoot, sel, out); });
}

function requiredOf(el: Element, name: string, context: string): boolean {
  if ((el as HTMLInputElement).required || el.getAttribute("aria-required") === "true") return true;
  if (el.closest("[data-required],[aria-required=true]")) return true;
  return /\*\s*$/.test(name) || /\*\s*$/.test(context);
}
const stripStar = (s: string) => s.replace(/\s*\*\s*$/, "");

export function agentSnapshot(args: { maxElements?: number; maxTexts?: number }) {
  const maxEl = args.maxElements ?? 250, maxTexts = args.maxTexts ?? 80;
  const nodes: Element[] = [];
  collect(document, INTERACTIVE, nodes);
  const seen = new Set<Element>();
  const elements: any[] = [];
  for (const el of nodes) {
    if (seen.has(el)) continue;
    seen.add(el);
    const role = roleOf(el);
    // Options of a closed custom dropdown are listed on the dropdown itself.
    if (role === "option" && !visible(el)) continue;
    if (!visible(el)) continue;
    // An input inside a labelled custom control (radio wrapper) is represented by the control.
    if (el.closest("[role=radio],[role=checkbox],[role=option]") && el.closest("[role=radio],[role=checkbox],[role=option]") !== el) continue;
    const rawName = nameOf(el);
    const rawContext = contextOf(el, rawName);
    const secure = isSecure(el, rawName);
    const name = stripStar(rawName), context = stripStar(rawContext);
    if (!name && !context && !["textbox", "textarea", "combobox", "listbox"].includes(role)) continue;
    const states: string[] = [];
    if ((el as HTMLButtonElement).disabled || el.getAttribute("aria-disabled") === "true") states.push("disabled");
    if ((el as HTMLInputElement).checked || el.getAttribute("aria-checked") === "true") states.push("checked");
    if (el.getAttribute("aria-expanded") === "true") states.push("expanded");
    if (el.getAttribute("aria-selected") === "true") states.push("selected");
    if (document.activeElement === el) states.push("focused");
    const r = el.getBoundingClientRect();
    const isButton = role === "button" || role === "link" || role === "menuitem";
    elements.push({
      ref: refFor(el), role, name, context: context && context !== name ? context : undefined,
      value: valueOf(el, secure), options: optionsOf(el), states: states.length ? states : undefined,
      required: requiredOf(el, rawName, rawContext) || undefined, secure: secure || undefined,
      risky: (isButton && RISKY.test(name)) || undefined, inViewport: inViewport(r),
      rect: { x: Math.round(r.left), y: Math.round(r.top), w: Math.round(r.width), h: Math.round(r.height) },
      docY: Math.round(r.top + scrollY), tag: el.tagName.toLowerCase(), type: (el as HTMLInputElement).type || undefined,
    });
    if (elements.length >= maxEl) break;
  }
  // Visible text blocks (question titles, errors, confirmations) that are not part of an interactive element.
  const texts: any[] = [];
  const textNodes: Element[] = [];
  collect(document, TEXTY, textNodes);
  const seenText = new Set<string>();
  for (const el of textNodes) {
    if (texts.length >= maxTexts) break;
    if (el.closest(INTERACTIVE)) continue;
    // Only elements that own text directly (avoids repeating a whole card for each wrapper div).
    const own = Array.from(el.childNodes).filter(n => n.nodeType === Node.TEXT_NODE).map(n => n.textContent ?? "").join(" ");
    const isHead = /^H[1-6]$/.test(el.tagName) || el.getAttribute("role") === "heading" || el.getAttribute("role") === "alert";
    if (!isHead && clean(own).length < 2) continue;
    if (!visible(el)) continue;
    const t = textOf(el);
    if (!t || seenText.has(t)) continue;
    seenText.add(t);
    const r = el.getBoundingClientRect();
    texts.push({ text: clean(t, 200), heading: isHead || undefined, alert: el.getAttribute("role") === "alert" || /error|invalid/i.test((el as HTMLElement).className || "") || undefined,
                 inViewport: inViewport(r), docY: Math.round(r.top + scrollY) });
  }
  return {
    title: document.title, url: location.href,
    viewport: { screenX, screenY, outerWidth, outerHeight, innerWidth, innerHeight, dpr: devicePixelRatio, scrollY: Math.round(scrollY),
                scrollHeight: document.documentElement.scrollHeight },
    elements, texts, truncated: elements.length >= maxEl,
  };
}

async function settle(maxMs = 1500, quietMs = 90) {
  await new Promise<void>(resolve => {
    let timer = setTimeout(done, quietMs);
    const hard = setTimeout(done, maxMs);
    const mo = new MutationObserver(() => { clearTimeout(timer); timer = setTimeout(done, quietMs); });
    mo.observe(document, { subtree: true, childList: true, attributes: true, characterData: true });
    function done() { mo.disconnect(); clearTimeout(timer); clearTimeout(hard); resolve(); }
  });
}
function pointer(el: Element, click = true) {
  const r = el.getBoundingClientRect();
  const o = { bubbles: true, cancelable: true, composed: true, clientX: r.left + r.width / 2, clientY: r.top + r.height / 2 };
  el.dispatchEvent(new PointerEvent("pointerover", o)); el.dispatchEvent(new MouseEvent("mouseover", o));
  if (!click) return;
  el.dispatchEvent(new PointerEvent("pointerdown", o)); el.dispatchEvent(new MouseEvent("mousedown", o));
  (el as HTMLElement).focus?.();
  el.dispatchEvent(new PointerEvent("pointerup", o)); el.dispatchEvent(new MouseEvent("mouseup", o));
  (el as HTMLElement).click();
}
function setNativeValue(el: HTMLInputElement | HTMLTextAreaElement, v: string) {
  const proto = el instanceof HTMLTextAreaElement ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
  Object.getOwnPropertyDescriptor(proto, "value")?.set?.call(el, v);
  el.dispatchEvent(new InputEvent("input", { bubbles: true, inputType: "insertText", data: v }));
  el.dispatchEvent(new Event("change", { bubbles: true }));
}
function pressKey(el: Element, key: string) {
  const o = { key, code: key === "Enter" ? "Enter" : undefined, keyCode: key === "Enter" ? 13 : undefined, bubbles: true, cancelable: true, composed: true } as KeyboardEventInit;
  el.dispatchEvent(new KeyboardEvent("keydown", o)); el.dispatchEvent(new KeyboardEvent("keypress", o)); el.dispatchEvent(new KeyboardEvent("keyup", o));
  if (key === "Enter" && el instanceof HTMLInputElement) el.form?.requestSubmit?.();
}
const norm = (s: string | null | undefined) => clean(s).toLowerCase();
function matchOption(opts: Element[], want: string): Element | undefined {
  const w = norm(want);
  const label = (o: Element) => norm(o.getAttribute("aria-label") ?? (o as HTMLElement).dataset?.value ?? o.textContent);
  const text = (o: Element) => norm(o.textContent);
  return opts.find(o => text(o) === w || label(o) === w) ?? opts.find(o => text(o).startsWith(w)) ?? opts.find(o => text(o).includes(w));
}
const isChecked = (el: Element) => (el as HTMLInputElement).checked === true || el.getAttribute("aria-checked") === "true";
const fail = (code: string, message: string) => Object.assign(new Error(message), { code });

type AgentAction =
  | { op: "click"; ref: string } | { op: "hover"; ref: string }
  | { op: "type"; ref: string; text: string; clear?: boolean; enter?: boolean }
  | { op: "select"; ref: string; option: string }
  | { op: "check"; ref: string; checked: boolean }
  | { op: "scroll"; ref?: string; direction?: "up" | "down"; amount?: number }
  | { op: "press"; key: string; ref?: string }
  | { op: "focus"; ref: string };

async function one(a: AgentAction): Promise<Record<string, unknown>> {
  switch (a.op) {
    case "click": case "hover": {
      const el = elFor(a.ref);
      el.scrollIntoView({ block: "center", inline: "nearest" });
      pointer(el, a.op === "click");
      return {};
    }
    case "focus": { const el = elFor(a.ref); el.scrollIntoView({ block: "center" }); el.focus(); return {}; }
    case "type": {
      const el = elFor(a.ref);
      if (isSecure(el, nameOf(el))) throw fail("NOT_ALLOWED", "secure field: the owner must type this");
      el.scrollIntoView({ block: "center" });
      el.focus();
      const clear = a.clear !== false;
      if (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement) {
        setNativeValue(el, (clear ? "" : el.value) + a.text);
        if (a.enter) pressKey(el, "Enter");
        const got = el.value;
        if (el.type !== "date" && !got.includes(a.text.slice(0, 40))) throw fail("NOT_APPLIED", `value is "${clean(got, 60)}"`);
        return { value: clean(got, 120) };
      }
      if (el.isContentEditable) {
        if (clear) { document.execCommand("selectAll"); document.execCommand("delete"); }
        document.execCommand("insertText", false, a.text);
        if (a.enter) pressKey(el, "Enter");
        return { value: clean(el.innerText, 120) };
      }
      throw fail("BAD_REQUEST", `${a.ref} is not editable`);
    }
    case "select": {
      const el = elFor(a.ref);
      el.scrollIntoView({ block: "center" });
      if (el instanceof HTMLSelectElement) {
        const opt = matchOption(Array.from(el.options), a.option) as HTMLOptionElement | undefined;
        if (!opt) throw fail("NOT_FOUND", `no option "${a.option}"`);
        el.value = opt.value;
        el.dispatchEvent(new Event("input", { bubbles: true })); el.dispatchEvent(new Event("change", { bubbles: true }));
        return { value: clean(opt.text) };
      }
      // Custom dropdown: open it, then click the matching role=option.
      pointer(el);
      await settle(800, 60);
      const ctl = el.getAttribute("aria-controls") ?? el.getAttribute("aria-owns");
      const scope = (ctl && document.getElementById(ctl)) || el.closest("[role=listitem],.dd,[data-dropdown]") || document;
      let opts = Array.from(scope.querySelectorAll("[role=option]")).filter(visible);
      if (!opts.length) opts = Array.from(document.querySelectorAll("[role=option]")).filter(visible);
      const opt = matchOption(opts, a.option);
      if (!opt) { pressKey(el, "Escape"); throw fail("NOT_FOUND", `no option "${a.option}"`); }
      pointer(opt);
      await settle(800, 60);
      return { value: valueOf(el, false) ?? clean(opt.textContent) };
    }
    case "check": {
      const el = elFor(a.ref);
      el.scrollIntoView({ block: "center" });
      if (isChecked(el) !== a.checked) pointer(el);
      await settle(600, 40);
      if (isChecked(el) !== a.checked) throw fail("NOT_APPLIED", `still ${isChecked(el) ? "checked" : "unchecked"}`);
      return { checked: isChecked(el) };
    }
    case "scroll": {
      if (a.ref) { elFor(a.ref).scrollIntoView({ block: "center" }); return { scrollY: Math.round(scrollY) }; }
      scrollBy({ top: (a.direction === "up" ? -1 : 1) * (a.amount ?? Math.round(innerHeight * 0.85)), behavior: "instant" as ScrollBehavior });
      return { scrollY: Math.round(scrollY) };
    }
    case "press": {
      const el = a.ref ? elFor(a.ref) : (document.activeElement as HTMLElement | null) ?? document.body;
      pressKey(el, a.key);
      return {};
    }
  }
  throw fail("BAD_REQUEST", "unknown op");
}

export async function agentAct(args: { actions: AgentAction[] }) {
  const results: Record<string, unknown>[] = [];
  for (const a of args.actions) {
    try {
      const extra = await one(a);
      await settle();
      results.push({ op: a.op, ok: true, ...extra });
    } catch (e: any) {
      results.push({ op: a.op, ok: false, code: e?.code ?? "INTERNAL", error: String(e?.message ?? e).slice(0, 200) });
      break;
    }
  }
  return { results, url: location.href, title: document.title };
}
