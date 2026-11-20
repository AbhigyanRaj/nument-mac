import CoreGraphics
import Foundation
import OmiFoundation
import OmiLLM

/// One UI action proposed by Gemini's computer-use tool, in normalized 0...999 screenshot coordinates.
public enum CUAAction: Sendable, Equatable {
    case click(x: Double, y: Double, count: Int, right: Bool)
    case move(x: Double, y: Double)
    /// `x`/`y` nil → type into whatever has focus.
    case type(text: String, x: Double?, y: Double?, enter: Bool, clear: Bool)
    case key(String)
    case scroll(x: Double?, y: Double?, direction: String, pixels: Double)
    case drag(fromX: Double, fromY: Double, toX: Double, toY: Double)
    case wait(seconds: Double)
    case navigate(String)
    case back, forward, screenshot
    case unsupported(String)
}

/// A function call from the model plus everything needed to answer it.
public struct CUACall: Sendable, Equatable {
    public var id: String?
    public var name: String
    public var action: CUAAction
    /// The model's own description of the step ("Click the Submit button"), used for risk checks.
    public var intent: String?
    /// `safety_decision.decision == require_confirmation`.
    public var needsConfirmation: Bool
    public var safetyExplanation: String?
}

/// Maps both Gemini computer-use vocabularies onto `CUAAction`: the 2.5 preview names (`click_at`,
/// `type_text_at`, `key_combination`, `scroll_document`, ...) and the current ones (`click`, `type`, `hotkey`, `scroll`, ...).
public enum CUAParser {
    public static func action(name: String, args: JSONValue) -> CUAAction {
        func d(_ k: String) -> Double? { args[k]?.doubleValue ?? args[k]?.intValue.map(Double.init) }
        func s(_ k: String) -> String? { args[k]?.stringValue }
        func b(_ k: String) -> Bool? { args[k]?.boolValue ?? s(k).map { $0 == "true" } }
        switch name {
        case "click_at", "click", "left_click":
            guard let x = d("x"), let y = d("y") else { return .unsupported(name) }
            return .click(x: x, y: y, count: 1, right: false)
        case "double_click": return d("x").flatMap { x in d("y").map { .click(x: x, y: $0, count: 2, right: false) } } ?? .unsupported(name)
        case "triple_click": return d("x").flatMap { x in d("y").map { .click(x: x, y: $0, count: 3, right: false) } } ?? .unsupported(name)
        case "right_click": return d("x").flatMap { x in d("y").map { .click(x: x, y: $0, count: 1, right: true) } } ?? .unsupported(name)
        case "hover_at", "move": return d("x").flatMap { x in d("y").map { .move(x: x, y: $0) } } ?? .unsupported(name)
        case "type_text_at":
            // 2.5 defaults: press_enter true, clear_before_typing true.
            return .type(text: s("text") ?? "", x: d("x"), y: d("y"), enter: b("press_enter") ?? true, clear: b("clear_before_typing") ?? true)
        case "type":
            return .type(text: s("text") ?? "", x: d("x"), y: d("y"), enter: b("press_enter") ?? false, clear: false)
        case "key_combination", "press_key":
            return .key(normalizeKeys(s("keys") ?? s("key") ?? ""))
        case "hotkey":
            let keys = args["keys"]?.arrayValue?.compactMap(\.stringValue).joined(separator: "+") ?? s("keys") ?? ""
            return .key(normalizeKeys(keys))
        case "scroll_document":
            return .scroll(x: nil, y: nil, direction: s("direction") ?? "down", pixels: 600)
        case "scroll_at", "scroll":
            return .scroll(x: d("x"), y: d("y"), direction: s("direction") ?? "down",
                           pixels: d("magnitude_in_pixels") ?? d("magnitude").map { $0 * 0.8 } ?? 400)
        case "drag_and_drop":
            if let x = d("x"), let y = d("y"), let tx = d("destination_x"), let ty = d("destination_y") {
                return .drag(fromX: x, fromY: y, toX: tx, toY: ty)
            }
            if let x = d("start_x"), let y = d("start_y"), let tx = d("end_x"), let ty = d("end_y") {
                return .drag(fromX: x, fromY: y, toX: tx, toY: ty)
            }
            return .unsupported(name)
        case "wait_5_seconds": return .wait(seconds: 5)
        case "wait": return .wait(seconds: d("seconds") ?? 1)
        case "navigate": return s("url").map { .navigate($0) } ?? .unsupported(name)
        case "search": return .navigate("https://www.google.com")
        case "go_back": return .back
        case "go_forward": return .forward
        case "take_screenshot", "open_web_browser": return .screenshot
        default: return .unsupported(name)
        }
    }

    /// "Control+C" / "ctrl+a" from a Linux-trained model → macOS ("cmd+c"); key names to InputSynth names.
    public static func normalizeKeys(_ raw: String) -> String {
        let parts = raw.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        guard let key = parts.last else { return raw }
        let names: [String: String] = ["arrowdown": "down", "arrowup": "up", "arrowleft": "left", "arrowright": "right",
                                       "backspace": "delete", "delete": "forwarddelete", "esc": "escape", "pgdn": "pagedown",
                                       "pgup": "pageup", "page_down": "pagedown", "page_up": "pageup", "return": "enter", " ": "space"]
        let k = names[key] ?? key
        var mods = parts.dropLast().map { m -> String in
            switch m {
            case "control", "ctrl": return "ctrl"
            case "command", "meta", "cmd", "super": return "cmd"
            case "alt", "option": return "alt"
            default: return m
            }
        }
        // Text-editing shortcuts use Command on a Mac.
        if mods.contains("ctrl"), k.count == 1, "acvxzylftwrnkp".contains(k) { mods = mods.map { $0 == "ctrl" ? "cmd" : $0 } }
        return (mods + [k]).joined(separator: "+")
    }

    /// Function calls in a `generateContent` reply.
    public static func calls(in content: JSONValue) -> [CUACall] {
        (content["parts"]?.arrayValue ?? []).compactMap { part -> CUACall? in
            guard let call = part["functionCall"], let name = call["name"]?.stringValue else { return nil }
            let args = call["args"] ?? .object(JSONObject())
            let safety = args["safety_decision"]
            return CUACall(id: call["id"]?.stringValue, name: name, action: action(name: name, args: args),
                           intent: args["intent"]?.stringValue,
                           needsConfirmation: safety?["decision"]?.stringValue == "require_confirmation",
                           safetyExplanation: safety?["explanation"]?.stringValue)
        }
    }

    public static func text(in content: JSONValue) -> String {
        (content["parts"]?.arrayValue ?? []).compactMap { $0["thought"]?.boolValue == true ? nil : $0["text"]?.stringValue }.joined()
    }
}

/// A Gemini computer-use conversation (Step 1d). History keeps only the latest screenshots so cost stays flat.
public struct CUASession: Sendable {
    public let model: ModelID
    public let browser: Bool
    public private(set) var contents: [JSONValue] = []
    let system: String
    let keepScreenshots: Int

    public init(model: ModelID, task: String, facts: String, browser: Bool, keepScreenshots: Int = 3) {
        self.model = model
        self.browser = browser
        self.keepScreenshots = keepScreenshots
        var s = """
        You operate the owner's Mac to finish their task. The screenshot shows one app window. Be quick: act, don't explain. \
        Never type passwords, one-time codes or card numbers. Submitting, sending, posting, paying and deleting is allowed: \
        the app asks the owner first. When the task is finished (or impossible), reply with one short plain sentence and no \
        function call. Never use em or en dashes.
        """
        if !facts.isEmpty { s += "\nOwner's facts (for answers):\n" + facts }
        system = s
        _ = task
    }

    func tools() -> JSONValue {
        var cu = JSONObject()
        cu["environment"] = .string("ENVIRONMENT_BROWSER")
        if !browser {
            cu["excludedPredefinedFunctions"] = .array(["open_web_browser", "navigate", "search", "go_back", "go_forward"].map { .string($0) })
        }
        var tool = JSONObject()
        tool["computerUse"] = .object(cu)
        return .array([.object(tool)])
    }

    static func image(_ shot: Screenshot) -> JSONValue {
        var inline = JSONObject()
        inline["mimeType"] = .string(shot.mimeType)
        inline["data"] = .string(shot.data.base64EncodedString())
        var o = JSONObject()
        o["inlineData"] = .object(inline)
        return .object(o)
    }

    public mutating func start(task: String, screenshot: Screenshot) {
        var text = JSONObject()
        text["text"] = .string("Task: \(task)")
        var user = JSONObject()
        user["role"] = "user"
        user["parts"] = .array([.object(text), Self.image(screenshot)])
        contents = [.object(user)]
    }

    public func body() -> JSONValue {
        var sys = JSONObject()
        var t = JSONObject()
        t["text"] = .string(system)
        sys["parts"] = .array([.object(t)])
        var b = JSONObject()
        b["systemInstruction"] = .object(sys)
        b["contents"] = .array(contents)
        b["tools"] = tools()
        return .object(b)
    }

    public mutating func appendModel(_ content: JSONValue) { contents.append(content) }

    /// Answers every call of the last model turn with the new screenshot (on the last one) and the page URL.
    public mutating func appendResults(_ results: [(call: CUACall, error: String?, acknowledged: Bool)], url: String?, screenshot: Screenshot) {
        var parts: [JSONValue] = []
        for (i, r) in results.enumerated() {
            var response = JSONObject()
            response["url"] = .string(url ?? "")
            if let e = r.error { response["error"] = .string(e) }
            if r.acknowledged { response["safety_acknowledgement"] = "true" }
            var fr = JSONObject()
            fr["name"] = .string(r.call.name)
            if let id = r.call.id { fr["id"] = .string(id) }
            fr["response"] = .object(response)
            if i == results.count - 1 { fr["parts"] = .array([Self.image(screenshot)]) }
            var p = JSONObject()
            p["functionResponse"] = .object(fr)
            parts.append(.object(p))
        }
        var user = JSONObject()
        user["role"] = "user"
        user["parts"] = .array(parts)
        contents.append(.object(user))
        trimScreenshots()
    }

    /// Drops image data from all but the newest `keepScreenshots` user turns.
    mutating func trimScreenshots() {
        var seen = 0
        for i in contents.indices.reversed() {
            guard contents[i]["role"]?.stringValue == "user", let parts = contents[i]["parts"]?.arrayValue else { continue }
            let hasImage = parts.contains { $0["inlineData"] != nil || $0["functionResponse"]?["parts"] != nil }
            guard hasImage else { continue }
            seen += 1
            if seen <= keepScreenshots { continue }
            let stripped: [JSONValue] = parts.map { p in
                if p["inlineData"] != nil { var t = JSONObject(); t["text"] = "(older screenshot removed)"; return .object(t) }
                guard var fr = p["functionResponse"]?.objectValue else { return p }
                fr["parts"] = nil
                var o = JSONObject()
                o["functionResponse"] = .object(fr)
                return .object(o)
            }
            guard var obj = contents[i].objectValue else { continue }
            obj["parts"] = .array(stripped)
            contents[i] = .object(obj)
        }
    }

    public static func usage(_ reply: JSONValue) -> Usage {
        let m = reply["usageMetadata"]
        return Usage(inputTokens: m?["promptTokenCount"]?.intValue ?? 0, cachedTokens: m?["cachedContentTokenCount"]?.intValue ?? 0,
                     outputTokens: (m?["candidatesTokenCount"]?.intValue ?? 0) + (m?["thoughtsTokenCount"]?.intValue ?? 0))
    }
}
