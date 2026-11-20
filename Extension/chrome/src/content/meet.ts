// Google Meet watcher (implementation.md Step 25.1/25.3). Injected by the service worker into meet.google.com tabs
// with chrome.scripting.executeScript({ func: meetWatcher }), so this function must be self-contained (no imports,
// no references to module-level values). It reports to the service worker with chrome.runtime.sendMessage:
//   { omiMeet: { kind: "meet.call",    data: { state: "started" | "ended", code, title, at } } }
//   { omiMeet: { kind: "meet.speaker", data: { code, name: string | null, self: boolean, at } } }
// Call detection = presence of the "Leave call" control. Active-speaker detection is BEST EFFORT: Meet's DOM is
// obfuscated and changes often; the heuristics are collected in SEL / speaking() below so they are easy to update.
// Nothing is read except participant names shown on tiles; no captions, chat or audio.

export function meetWatcher(): void {
  const w = window as unknown as { __omiMeetWatcher?: boolean };
  if (w.__omiMeetWatcher) return;
  w.__omiMeetWatcher = true;

  const SEL = {
    controls: "button[aria-label], [role=button][aria-label]",
    tile: "[data-participant-id], [data-requested-participant-id]",
    selfName: "[data-self-name]",
    audioLevel: "[data-audio-level]",
  };
  const LEAVE = /^(leave call|leave meeting|end call for everyone|कॉल छोड़ें)\b/i;
  const SELF = /(^you$|\(you\)$|^आप$)/i;
  const POLL_MS = 700;

  const code = (): string => location.pathname.split("/").filter(Boolean)[0] ?? "";
  const title = (): string => {
    const t = document.title.replace(/^(google )?meet\s*[-–:]\s*/i, "").trim();
    return t && t !== code() && !/^meet$/i.test(t) ? t.slice(0, 120) : "";
  };
  const post = (kind: "meet.call" | "meet.speaker", data: Record<string, unknown>) => {
    try { void chrome.runtime.sendMessage({ omiMeet: { kind, data: { ...data, code: code(), at: Date.now() } } }); }
    catch { /* extension reloaded: stop quietly */ stop(); }
  };

  function inCall(): boolean {
    for (const el of document.querySelectorAll(SEL.controls)) {
      if (LEAVE.test((el.getAttribute("aria-label") ?? "").trim())) return true;
    }
    return false;
  }

  function tileName(tile: Element): { name: string; self: boolean } | null {
    const selfAttr = tile.querySelector(SEL.selfName)?.getAttribute("data-self-name");
    const lines = ((tile as HTMLElement).innerText ?? "").split("\n").map(s => s.trim()).filter(Boolean);
    const label = lines.find(s => s.length >= 2 && s.length <= 60 && !/^(more options|pin|unpin|mute|unmute)/i.test(s));
    const name = (label ?? selfAttr ?? "").replace(/\s*\((you|presentation)\)\s*$/i, "").trim();
    if (!name) return null;
    const self = SELF.test(label ?? "") || (selfAttr != null && selfAttr !== "" && name === selfAttr.trim()) || /\(you\)/i.test(label ?? "");
    return { name, self };
  }

  // Heuristics for "this tile is speaking": an audio-level attribute > 0, or Meet's coloured speaking ring
  // (a visible box-shadow/outline on a small number of descendants).
  function speaking(tile: Element): boolean {
    const level = tile.querySelector(SEL.audioLevel)?.getAttribute("data-audio-level");
    if (level != null) return Number(level) > 0;
    const nodes = [tile, ...Array.from(tile.querySelectorAll("div")).slice(0, 40)];
    for (const n of nodes) {
      const s = getComputedStyle(n);
      const ring = (s.boxShadow && s.boxShadow !== "none" && /rgb\(\s*(26|66|138|174)/.test(s.boxShadow))
        || (s.outlineStyle !== "none" && parseFloat(s.outlineWidth) >= 2 && /rgb\(\s*(26|66|138|174)/.test(s.outlineColor));
      if (ring) return true;
    }
    return false;
  }

  let call = false;
  let lastSpeaker: string | null = null;
  let lastSelf = false;
  let timer: number | undefined;

  function tick() {
    const now = inCall();
    if (now !== call) {
      call = now;
      post("meet.call", { state: now ? "started" : "ended", title: title() });
      lastSpeaker = null;
    }
    if (!call) return;
    let found: { name: string; self: boolean } | null = null;
    for (const tile of Array.from(document.querySelectorAll(SEL.tile)).slice(0, 25)) {
      if (!speaking(tile)) continue;
      const t = tileName(tile);
      if (!t) continue;
      found = t;
      if (!t.self) break; // prefer someone else when several tiles light up
    }
    const name = found?.name ?? null;
    const self = found?.self ?? false;
    if (name !== lastSpeaker || self !== lastSelf) {
      lastSpeaker = name;
      lastSelf = self;
      post("meet.speaker", { name, self });
    }
  }

  function stop() {
    if (timer !== undefined) clearInterval(timer);
    timer = undefined;
  }

  addEventListener("pagehide", () => {
    if (call) post("meet.call", { state: "ended", title: title() });
    call = false;
    stop();
  });
  timer = setInterval(tick, POLL_MS) as unknown as number;
  tick();
}
