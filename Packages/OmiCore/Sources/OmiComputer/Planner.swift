import Foundation
import OmiLLM

/// Builds planner requests and parses replies (Step 3). The planner is stateless per round: task + owner facts +
/// a short history + the current screen, so every request stays small and the prefix stays cacheable.
public enum Planner {
    public static let systemPrompt = """
    You operate one app on the owner's Mac to finish their task. You see the app's window as a list of elements with ids \
    (or a screenshot with numbered boxes). Reply with JSON only.

    How to act
    - Return a batch of actions you can do now without seeing their result: fill EVERY field you can answer in one batch \
    (offscreen fields are listed too and scroll into view by themselves). End the batch after anything that opens a new \
    view (Next, open, navigate, a menu, a dialog).
    - Buttons that only update the same view (calculator keys, steppers, toggles, formatting buttons, list rows) can be \
    chained: up to 5 such clicks or keys in one batch, e.g. a toolbar: click Bold, click Italic. \
    Omi checks each target is still there before pressing it and stops early if the view changed.
    - expect: what the screen should show when the batch is done, checked by Omi without asking you again: id of the \
    element (or null for anywhere) and the text or number it should show (e.g. the display value "19"). Set it whenever \
    the batch produces a visible result. If status is "done" and expect is set, Omi reads the screen and reports the \
    real value to the owner.
    - After the first look you may get only the CHANGES since your last look (+ added, - removed, ~ changed); ids you \
    saw before still name the same elements.
    - Use only ids from the current screen. Fields: type (text, clear first), select (option text, works for native and \
    custom dropdowns), check (checked true/false for checkboxes, radios, switches). Click only buttons, links, tabs, rows.
    - Date fields take YYYY-MM-DD. Don't retype a field that already has the right value.
    - Keyboard beats clicking: for on-screen keypads (Calculator, number pads) don't click digit buttons; use one key \
    action: type with no id and the whole input (e.g. "1234*5678="), then read the result.
    - key uses names like "cmd+l", "enter", "tab", "escape", "cmd+shift+t". open_app opens or switches to an app. \
    open_url navigates the current browser tab. menu runs a menu-bar command by path in text ("File > New Note", \
    "Format > Font > Bold"): prefer it over clicking through menus or guessing shortcuts in native apps.

    Answers
    - Use the owner's facts and the task. Never invent personal facts (names, numbers, emails, dates). If a REQUIRED \
    question can't be answered from them, finish what you can, then status "ask_owner" with one short question in message.
    - Opinion, rating and free-text questions ("how excited are you", "why do you want to join") are answered in the \
    owner's voice from their facts (loves X → a high rating; 2 or 3 natural sentences for text). Skip other optional \
    questions you can't answer.
    - Never type passwords, one-time codes, card numbers or CVV (fields marked SECRET). If the task needs one, status \
    "blocked" and tell the owner to type it.

    Final actions
    - Submit, send, post, pay, book, delete or security changes: include the action once everything is filled; Omi asks \
    the owner before it runs. Never skip it to avoid asking.

    Status
    - "continue" while there is work left. "done" only when the screen shows the task is finished (e.g. "response \
    recorded", the message in the chat); message = one short line for the owner. "blocked" when impossible (say why). \
    "need_vision" when what you need is not in the element list (icon-only, canvas, image).
    - progress: a short line for the owner, e.g. "Filling question 3 of 10".
    - Never use em or en dashes.
    """

    public static let visionAddendum = """

    Screenshot mode: numbered boxes mark clickable elements (ids m1, m2, ...); use those ids. For something without a box, \
    use click_point with x,y in 0 to 1000 of the screenshot (left/top = 0). type with no id types into the focused field.
    """

    /// Response schema (Gemini `responseSchema` / OpenAI strict json_schema). Optional fields are nullable.
    public static let schema: JSONSchema = .object([
        .init("progress", .string(description: "Short line for the owner")),
        .init("actions", .array(items: .object([
            .init("op", .string(enumValues: ComputerAction.Op.allCases.map(\.rawValue))),
            .init("id", .string(), required: false),
            .init("text", .string(), required: false),
            .init("option", .string(), required: false),
            .init("checked", .boolean(), required: false),
            .init("direction", .string(enumValues: ["up", "down"]), required: false),
            .init("keys", .string(), required: false),
            .init("enter", .boolean(), required: false),
            .init("name", .string(description: "app name for open_app"), required: false),
            .init("url", .string(), required: false),
            .init("x", .number(), required: false),
            .init("y", .number(), required: false),
            .init("ms", .integer(), required: false),
        ]))),   // no maxItems: a length bound on this 14-field item made Gemini's grammar too big (400); the batch is capped in code
        .init("status", .string(enumValues: ["continue", "done", "blocked", "ask_owner", "need_vision"])),
        .init("expect", .nullable(.object([
            .init("id", .nullable(.string())),
            .init("text", .string(description: "Text or number the screen should show after the batch")),
        ])), required: false),
        .init("message", .string(description: "Owner-facing line for done / blocked / ask_owner, else empty")),
    ])

    /// One line of history ("✓ type e12 \"Aarav\"", "✗ click e40: element is gone").
    public struct HistoryLine: Sendable, Equatable {
        public var ok: Bool
        public var text: String
        public init(ok: Bool, text: String) {
            self.ok = ok
            self.text = text
        }
    }

    public static func userMessage(task: String, facts: String, history: [HistoryLine], screen: String, note: String? = nil) -> String {
        var s = "Task: \(task)\n"
        if !facts.isEmpty { s += "\nOwner's facts:\n\(facts)\n" }
        if !history.isEmpty {
            s += "\nDone so far (oldest first):\n" + history.suffix(14).map { ($0.ok ? "✓ " : "✗ ") + $0.text }.joined(separator: "\n") + "\n"
        }
        if let note { s += "\nNote: \(note)\n" }
        s += "\nCurrent screen:\n\(screen)"
        return s
    }

    public static func messages(task: String, facts: String, history: [HistoryLine], observation: Observation, note: String? = nil,
                                maxScreenChars: Int = 14_000) -> [Message] {
        let vision = observation.layer == .vision
        let text = userMessage(task: task, facts: facts, history: history, screen: observation.render(maxChars: maxScreenChars), note: note)
        var parts: [Part] = [.text(text)]
        if vision, let shot = observation.screenshot { parts.append(.image(png: shot.data, detail: .high)) }
        return [.system(systemPrompt + (vision ? visionAddendum : "")), Message(role: .user, parts: parts)]
    }

    /// Note and limits for the one retry after an unparseable reply (often a batch cut off at the token limit).
    public static let retryNote = "Your last reply was cut off or was not valid JSON. Reply with the JSON object only, with at most 8 actions."
    public static let retryMaxOutputTokens = 2_500
    public static let retryMaxActions = 8

    /// Lenient parse: tolerates fences, missing fields and unknown ops (dropped).
    public static func parse(_ text: String) throws -> PlannerOutput {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.hasPrefix("```") {
            if let nl = body.firstIndex(of: "\n") { body = String(body[body.index(after: nl)...]) }
            if body.hasSuffix("```") { body = String(body.dropLast(3)) }
        }
        if let start = body.firstIndex(of: "{"), let end = body.lastIndex(of: "}"), start < end { body = String(body[start...end]) }
        guard let obj = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any] else {
            throw PlannerError.unparseable(String(text.prefix(200)))
        }
        var out = PlannerOutput()
        out.progress = (obj["progress"] as? String) ?? ""
        out.message = (obj["message"] as? String) ?? ""
        out.status = (obj["status"] as? String).flatMap(PlannerOutput.Status.init(rawValue:)) ?? .continue
        if let e = obj["expect"] as? [String: Any] {
            let text = (e["text"] as? String) ?? (e["text"] as? NSNumber)?.stringValue ?? (e["value"] as? String) ?? (e["value"] as? NSNumber)?.stringValue
            let id = (e["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (e["id"] as? NSNumber)?.stringValue
            if let text, !text.trimmingCharacters(in: .whitespaces).isEmpty { out.expect = PlanExpectation(id: id, text: text) }
        }
        for raw in ((obj["actions"] as? [[String: Any]]) ?? []).prefix(16) {   // batch cap (not in the schema)
            guard let opName = raw["op"] as? String, let op = ComputerAction.Op(rawValue: opName) else { continue }
            func str(_ k: String) -> String? {
                if let s = raw[k] as? String, !s.isEmpty { return s }
                if let n = raw[k] as? NSNumber, k == "id" { return n.stringValue }
                return nil
            }
            func num(_ k: String) -> Double? { (raw[k] as? NSNumber)?.doubleValue ?? (raw[k] as? String).flatMap(Double.init) }
            func bool(_ k: String) -> Bool? {
                if let b = raw[k] as? Bool { return b }
                if let s = raw[k] as? String { return s == "true" ? true : s == "false" ? false : nil }
                return nil
            }
            var a = ComputerAction(op: op, id: str("id"), text: raw["text"] as? String, option: str("option"), checked: bool("checked"),
                                   direction: str("direction"), keys: str("keys"), enter: bool("enter"), name: str("name"), url: str("url"),
                                   x: num("x"), y: num("y"), ms: (raw["ms"] as? NSNumber)?.intValue)
            if a.op == .type, a.text == nil { a.text = "" }
            out.actions.append(a)
        }
        return out
    }

    /// Checks the batch against the observation: unknown ids and malformed actions become history notes for the
    /// next round instead of failures in the middle of a batch.
    public static func validate(_ actions: [ComputerAction], against obs: Observation) -> (valid: [ComputerAction], problems: [String]) {
        var valid: [ComputerAction] = [], problems: [String] = []
        for a in actions {
            switch a.op {
            case .click, .doubleClick, .rightClick, .select, .check, .hover:
                guard let id = a.id, obs.element(id) != nil else { problems.append("\(a.brief): no element \(a.id ?? "(missing id)") on screen"); continue }
                if a.op == .select, a.option == nil { problems.append("\(a.brief): select needs option"); continue }
                if a.op == .check, a.checked == nil { problems.append("\(a.brief): check needs checked"); continue }
            case .type:
                if let id = a.id, obs.element(id) == nil { problems.append("\(a.brief): no element \(id) on screen"); continue }
                if a.id == nil, obs.layer == .dom { problems.append("type needs an id"); continue }
            case .clickPoint:
                guard a.x != nil, a.y != nil else { problems.append("click_point needs x and y"); continue }
            case .key:
                guard a.keys != nil else { problems.append("key needs keys"); continue }
            case .openApp:
                guard a.name != nil else { problems.append("open_app needs name"); continue }
            case .openURL:
                guard a.url != nil else { problems.append("open_url needs url"); continue }
            case .menu:
                guard let path = a.text, path.contains(">") else { problems.append("menu needs text like \"File > New\""); continue }
            case .scroll, .wait: break
            }
            valid.append(a)
        }
        return (valid, problems)
    }
}

// MARK: Multi-turn diff conversation

extension Planner {
    /// The running planner conversation for one window: the first turn carries the full screen, later turns only the
    /// changes since the last look plus the results of the last batch. The prefix stays identical between rounds, so
    /// the provider's prompt cache absorbs it; a reset (new window, too long, vision) starts over with a full screen.
    public struct Conversation: Sendable {
        /// User / assistant turns after the system message.
        public var turns: [Message] = []
        /// The last screen the model saw (ids match the current snapshot after `ElementMatcher`).
        public var seen: Observation?
        /// History lines already shown to the model.
        public var historySent = 0
        public var maxRounds: Int
        public var maxChars: Int

        public init(maxRounds: Int = 6, maxChars: Int = 30_000) {
            self.maxRounds = maxRounds
            self.maxChars = maxChars
        }

        public var rounds: Int { turns.filter { $0.role == .user }.count }
        public var chars: Int { turns.reduce(0) { $0 + $1.text.count } }

        public mutating func reset() {
            turns = []
            seen = nil
            historySent = 0
        }

        /// Appends the model's reply so the next turn can be a diff.
        public mutating func recordReply(_ text: String) {
            guard turns.last?.role == .user else { return }
            turns.append(.assistant(text))
        }

        /// Whether the next turn can be a diff against `seen`, and that diff.
        func diffable(_ obs: Observation) -> ScreenDiff? {
            guard obs.layer == .ax || obs.layer == .dom, let seen, seen.layer == obs.layer, turns.last?.role == .assistant,
                  rounds < maxRounds, chars < maxChars else { return nil }
            let d = ScreenDiff.between(seen, obs)
            return d.worthSending ? d : nil
        }
    }

    /// The user text of a diff turn.
    public static func diffMessage(newHistory: [HistoryLine], diff: ScreenDiff, observation: Observation, note: String?, maxChars: Int = 6_000) -> String {
        var s = ""
        if !newHistory.isEmpty {
            s += "Results of your last batch:\n" + newHistory.suffix(14).map { ($0.ok ? "✓ " : "✗ ") + $0.text }.joined(separator: "\n") + "\n"
        }
        if let note { s += "Note: \(note)\n" }
        s += "\nScreen now:\n" + diff.render(header: observation, maxChars: maxChars)
        return s
    }

    /// Messages for the next round: a diff turn when the window is unchanged since the model's last look, else a full
    /// screen (which restarts the conversation). Returns the messages and whether this round is a diff.
    public static func nextTurn(task: String, facts: String, history: [HistoryLine], observation: Observation, note: String?,
                                conversation: inout Conversation, maxScreenChars: Int = 14_000) -> (messages: [Message], isDiff: Bool) {
        if let diff = conversation.diffable(observation) {
            let fresh = Array(history.dropFirst(min(conversation.historySent, history.count)))
            conversation.turns.append(.user(diffMessage(newHistory: fresh, diff: diff, observation: observation, note: note,
                                                        maxChars: max(2_000, maxScreenChars / 2))))
            conversation.seen = observation
            conversation.historySent = history.count
            return ([.system(systemPrompt)] + conversation.turns, true)
        }
        let full = messages(task: task, facts: facts, history: history, observation: observation, note: note, maxScreenChars: maxScreenChars)
        conversation.reset()
        if observation.layer == .ax || observation.layer == .dom {
            conversation.turns = Array(full.dropFirst())
            conversation.seen = observation
            conversation.historySent = history.count
        }
        return (full, false)
    }
}

public enum PlannerError: Error, Equatable {
    case unparseable(String)
}
