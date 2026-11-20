// Wire protocol shared with Omi (see implementation.md Appendix D).
export const PROTOCOL_VERSION = 1;

export type Envelope =
  | { v: 1; id: string; type: "hello"; ext: string; chrome: string; profile: { email: string; id: string } }
  | { v: 1; id: string; type: "welcome"; session: string; features?: string[] }
  | { v: 1; id: string; type: "req"; cmd: Command; args: Record<string, unknown>; timeoutMs?: number }
  | { v: 1; id: string; type: "res"; ok: true; data: unknown }
  | { v: 1; id: string; type: "res"; ok: false; error: { code: ErrorCode; message: string } }
  | { v: 1; id: string; type: "event"; kind: EventKind; data: unknown }
  | { v: 1; id: string; type: "ping" | "pong" };

export type Command =
  | "tabs.list" | "tabs.open" | "tabs.activate" | "tabs.close" | "tabs.navigate" | "tabs.active"
  | "page.snapshot" | "page.act" | "page.read" | "page.wait" | "page.screenshot" | "page.selection"
  | "media.control" | "events.subscribe";

export type EventKind = "tab.activated" | "tab.updated" | "meet.call" | "meet.speaker" | "media.state";
export type ErrorCode = "NO_TAB" | "NOT_FOUND" | "NOT_APPLIED" | "TIMEOUT" | "BLOCKED" | "TOO_LARGE" | "NOT_ALLOWED" | "INTERNAL" | "BAD_REQUEST";

export class OmiError extends Error {
  constructor(public code: ErrorCode, message: string) { super(message); }
}

export type Action =
  | { op: "click"; ref: string }
  | { op: "type"; ref: string; text: string; clear?: boolean }
  | { op: "select"; ref: string; value: string }
  | { op: "check"; ref: string; checked: boolean }
  | { op: "press"; key: string; ref?: string }
  | { op: "scroll"; direction: "up" | "down"; amount?: number }
  | { op: "hover"; ref: string };

export interface SnapshotElement {
  ref: string; role: string; name: string; value?: string;
  states?: string[]; inViewport: boolean; risky?: boolean;
}
