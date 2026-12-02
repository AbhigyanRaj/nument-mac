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
    (offscreen fields are listed too and scroll into view by themselves). End the batch after anything that changes the \
    screen (Next, open, navigate, a menu).
    - Use only ids from the current screen. Fields: type (text, clear first), select (option text, works for native and \
    custom dropdowns), check (checked true/false for checkboxes, radios, switches). Click only buttons, links, tabs, rows.
    - Date fields take YYYY-MM-DD. Don't retype a field that already has the right value.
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
        ]), maxItems: 16)),
        .init("status", .string(enumValues: ["continue", "done", "blocked", "ask_owner", "need_vision"])),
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
        for raw in (obj["actions"] as? [[String: Any]]) ?? [] {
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

public enum PlannerError: Error, Equatable {
    case unparseable(String)
}
