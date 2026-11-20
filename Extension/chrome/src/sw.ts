// Service worker: keeps a native-messaging port to Omi (via omi-native-host), routes commands,
// forwards tab events for the activity timeline. Incognito tabs are never read or reported.
import { PROTOCOL_VERSION, type Envelope, type ErrorCode } from "./shared/protocol";
import { meetWatcher } from "./content/meet";

const HOST = "com.voicely.omi";
const EXT_VERSION = chrome.runtime.getManifest().version;
let port: chrome.runtime.Port | null = null;
let backoffMs = 1000;
let subscribed = new Set<string>();

const uid = () => crypto.randomUUID();
function send(msg: Envelope) { try { port?.postMessage(msg); } catch { /* reconnect handles it */ } }

async function profile() {
  try {
    const p = await chrome.identity.getProfileUserInfo({ accountStatus: chrome.identity.AccountStatus.ANY });
    return { email: p.email ?? "", id: p.id ?? "" };
  } catch { return { email: "", id: "" }; }
}

async function connect() {
  if (port) return;
  try {
    port = chrome.runtime.connectNative(HOST);
  } catch { scheduleReconnect(); return; }
  port.onMessage.addListener(onMessage);
  port.onDisconnect.addListener(() => { port = null; scheduleReconnect(); });
  send({ v: PROTOCOL_VERSION, id: uid(), type: "hello", ext: EXT_VERSION, chrome: navigator.userAgent, profile: await profile() });
}
function scheduleReconnect() {
  setTimeout(() => void connect(), backoffMs);
  backoffMs = Math.min(backoffMs * 2, 60_000);
}

async function onMessage(msg: Envelope) {
  if (msg.type === "welcome") { backoffMs = 1000; return; }
  if (msg.type === "ping") { send({ v: 1, id: msg.id, type: "pong" }); return; }
  if (msg.type !== "req") return;
  try {
    const data = await withTimeout(handle(msg.cmd, msg.args ?? {}), msg.timeoutMs ?? 15_000);
    send({ v: 1, id: msg.id, type: "res", ok: true, data });
  } catch (e: any) {
    const code: ErrorCode = e?.code ?? (String(e?.message).includes("Cannot access") ? "BLOCKED" : "INTERNAL");
    send({ v: 1, id: msg.id, type: "res", ok: false, error: { code, message: String(e?.message ?? e).slice(0, 300) } });
  }
}

function withTimeout<T>(p: Promise<T>, ms: number): Promise<T> {
  return new Promise((res, rej) => {
    const t = setTimeout(() => rej(Object.assign(new Error("timeout"), { code: "TIMEOUT" })), ms);
    p.then(v => { clearTimeout(t); res(v); }, e => { clearTimeout(t); rej(e); });
  });
}

async function tabOrActive(tabId?: number): Promise<chrome.tabs.Tab> {
  const tab = tabId != null ? await chrome.tabs.get(tabId) : (await chrome.tabs.query({ active: true, lastFocusedWindow: true }))[0];
  if (!tab?.id) throw Object.assign(new Error("no tab"), { code: "NO_TAB" });
  if (tab.incognito) throw Object.assign(new Error("incognito"), { code: "NOT_ALLOWED" });
  return tab;
}

async function inContent(tabId: number, cmd: string, args: unknown) {
  const probe = await chrome.scripting.executeScript({ target: { tabId }, func: () => Boolean((globalThis as any).__omi) });
  if (!probe[0]?.result) await chrome.scripting.executeScript({ target: { tabId }, files: ["content.js"] });
  const [r] = await chrome.scripting.executeScript({
    target: { tabId },
    func: async (c: string, a: unknown) => {
      try { return { ok: true, data: await (globalThis as any).__omi.run(c, a) }; }
      catch (e: any) { return { ok: false, code: e?.code ?? "INTERNAL", message: String(e?.message ?? e) }; }
    },
    args: [cmd, args],
  });
  const out = r?.result as any;
  if (!out?.ok) throw Object.assign(new Error(out?.message ?? "content error"), { code: out?.code ?? "INTERNAL" });
  return out.data;
}

function waitForLoad(tabId: number, ms: number): Promise<void> {
  return new Promise(resolve => {
    const t = setTimeout(done, ms);
    function done() { clearTimeout(t); chrome.tabs.onUpdated.removeListener(listener); resolve(); }
    function listener(id: number, info: chrome.tabs.TabChangeInfo) { if (id === tabId && info.status === "complete") done(); }
    chrome.tabs.onUpdated.addListener(listener);
  });
}

async function handle(cmd: string, a: any): Promise<unknown> {
  switch (cmd) {
    case "tabs.list": {
      const tabs = await chrome.tabs.query({});
      return tabs.filter(t => !t.incognito).map(t => ({ id: t.id, windowId: t.windowId, title: t.title, url: t.url, active: t.active, audible: t.audible }));
    }
    case "tabs.open": {
      if (a.newWindow) { const w = await chrome.windows.create({ url: a.url, focused: a.active !== false }); return { tabId: w?.tabs?.[0]?.id }; }
      const t = await chrome.tabs.create({ url: a.url, active: a.active !== false });
      if (a.active !== false && t.windowId != null) await chrome.windows.update(t.windowId, { focused: true });
      return { tabId: t.id };
    }
    case "tabs.activate": {
      const t = await tabOrActive(a.tabId);
      await chrome.tabs.update(t.id!, { active: true });
      await chrome.windows.update(t.windowId, { focused: true });
      return { tabId: t.id };
    }
    case "tabs.navigate": {
      const t = await tabOrActive(a.tabId);
      await chrome.tabs.update(t.id!, { url: a.url });
      await waitForLoad(t.id!, a.timeoutMs ?? 10_000);
      const done = await chrome.tabs.get(t.id!);
      return { tabId: t.id, url: done.url, title: done.title };
    }
    case "tabs.active": {
      const t = await tabOrActive(a.tabId);
      return { tabId: t.id, windowId: t.windowId, url: t.url, title: t.title, status: t.status };
    }
    case "tabs.close": { const t = await tabOrActive(a.tabId); await chrome.tabs.remove(t.id!); return { closed: t.id }; }
    case "page.screenshot": {
      const t = await tabOrActive(a.tabId);
      return { png: await chrome.tabs.captureVisibleTab(t.windowId, { format: "png" }) };
    }
    case "events.subscribe": subscribed = new Set<string>(a.kinds ?? []); return { subscribed: [...subscribed] };
    case "page.snapshot": case "page.act": case "page.read": case "page.wait": case "page.selection": case "media.control": {
      const t = await tabOrActive(a.tabId);
      return inContent(t.id!, cmd, a);
    }
    default: throw Object.assign(new Error(`unknown command ${cmd}`), { code: "BAD_REQUEST" });
  }
}

// Timeline events (titles + URLs only; never incognito).
function emit(kind: "tab.activated" | "tab.updated", tab: chrome.tabs.Tab) {
  if (!subscribed.has(kind) || tab.incognito || !tab.url?.startsWith("http")) return;
  send({ v: 1, id: uid(), type: "event", kind, data: { tabId: tab.id, title: tab.title, url: tab.url, at: Date.now() } });
}
chrome.tabs.onActivated.addListener(async ({ tabId }) => { try { emit("tab.activated", await chrome.tabs.get(tabId)); } catch { /* closed */ } });
chrome.tabs.onUpdated.addListener((_id, info, tab) => { if (info.status === "complete" || info.title) emit("tab.updated", tab); });

// Google Meet (Step 25): inject the call/speaker watcher into meet.google.com tabs and forward its reports as
// `meet.call` / `meet.speaker` events (only when Omi subscribed to them; never incognito).
const MEET = "https://meet.google.com/";
const meetTabs = new Set<number>();
async function watchMeet(tab: chrome.tabs.Tab) {
  if (tab.id == null || tab.incognito || !tab.url?.startsWith(MEET)) return;
  try { await chrome.scripting.executeScript({ target: { tabId: tab.id }, func: meetWatcher }); } catch { /* tab gone */ }
}
chrome.tabs.onUpdated.addListener((_id, info, tab) => { if (info.status === "complete") void watchMeet(tab); });
chrome.runtime.onMessage.addListener((msg: any, sender) => {
  const m = msg?.omiMeet;
  const tab = sender.tab;
  if (!m || !tab?.id || tab.incognito || !sender.url?.startsWith(MEET)) return;
  if (m.kind !== "meet.call" && m.kind !== "meet.speaker") return;
  if (m.kind === "meet.call") { if (m.data?.state === "started") meetTabs.add(tab.id); else meetTabs.delete(tab.id); }
  if (!subscribed.has(m.kind)) return;
  send({ v: 1, id: uid(), type: "event", kind: m.kind, data: { ...m.data, tabId: tab.id } });
});
chrome.tabs.onRemoved.addListener(tabId => {
  if (!meetTabs.delete(tabId) || !subscribed.has("meet.call")) return;
  send({ v: 1, id: uid(), type: "event", kind: "meet.call", data: { state: "ended", code: "", tabId, at: Date.now() } });
});

chrome.alarms.create("omi-keepalive", { periodInMinutes: 1 });
chrome.alarms.onAlarm.addListener(() => void connect());
chrome.runtime.onStartup.addListener(() => void connect());
chrome.runtime.onInstalled.addListener(() => void connect());
void connect();
