import AppKit
import ApplicationServices
import Foundation
import OmiAX
import OmiFoundation
import OmiLLM
import OmiPrivacy
import OmiTools

// Teach once by showing: between "watch me" and "done" the owner does a task once; Omi records what was done
// (apps, the element clicked, the text typed into each field, menu commands, pages and files), never raw
// keystrokes, never secure fields, never Omi's own windows. The recording becomes a reusable skill: ordered steps
// on existing tools (apps.open, web.open_or_search, files.open, shell.run, notes.create) and `computer.do`
// sub-goals with element descriptions for the rest. Text that should change each time becomes a named input.
// Everything stays on this Mac: skills are JSON files in a folder the app passes in (nil = off).

// MARK: - Recorded events

/// One thing the owner did while Omi watched.
public struct TeachEvent: Sendable, Codable, Equatable {
    public enum Kind: String, Sendable, Codable {
        /// An app came to the front.
        case app
        /// A click on a UI element (role, label, window).
        case click
        /// A menu bar command; `label` is the path, e.g. "File > Export as PDF…".
        case menu
        /// Text typed into one field; `label` is the field's label, `text` what was typed.
        case typed
        /// Return, Escape or a shortcut ("cmd+s"); `text` is the key. Ordinary typing is never stored as keys.
        case key
        /// A page opened in a browser; `text` is the URL.
        case url
        /// A document opened; `text` is the path.
        case file
    }

    public var kind: Kind
    public var at: Date
    public var app: String?
    public var bundleID: String?
    /// AX role of the element ("AXButton", "AXTextField").
    public var role: String?
    /// Element title / label / description, field label, or menu path.
    public var label: String?
    public var window: String?
    public var text: String?

    public init(kind: Kind, at: Date, app: String? = nil, bundleID: String? = nil, role: String? = nil, label: String? = nil,
                window: String? = nil, text: String? = nil) {
        self.kind = kind; self.at = at; self.app = app; self.bundleID = bundleID; self.role = role
        self.label = label; self.window = window; self.text = text
    }

    public static func appActivated(_ app: String, bundleID: String? = nil, at: Date) -> TeachEvent {
        TeachEvent(kind: .app, at: at, app: app, bundleID: bundleID)
    }
    public static func click(_ label: String, role: String = "AXButton", app: String, bundleID: String? = nil, window: String? = nil,
                             at: Date) -> TeachEvent {
        TeachEvent(kind: .click, at: at, app: app, bundleID: bundleID, role: role, label: label, window: window)
    }
    public static func menu(_ path: String, app: String, bundleID: String? = nil, at: Date) -> TeachEvent {
        TeachEvent(kind: .menu, at: at, app: app, bundleID: bundleID, role: "AXMenuItem", label: path)
    }
    public static func typed(_ text: String, field: String?, role: String = "AXTextField", app: String, bundleID: String? = nil,
                             at: Date) -> TeachEvent {
        TeachEvent(kind: .typed, at: at, app: app, bundleID: bundleID, role: role, label: field, text: text)
    }
    public static func key(_ key: String, app: String, bundleID: String? = nil, at: Date) -> TeachEvent {
        TeachEvent(kind: .key, at: at, app: app, bundleID: bundleID, text: key)
    }
    public static func url(_ url: String, app: String = "Google Chrome", bundleID: String? = "com.google.Chrome", at: Date) -> TeachEvent {
        TeachEvent(kind: .url, at: at, app: app, bundleID: bundleID, text: url)
    }
    public static func file(_ path: String, app: String? = nil, bundleID: String? = nil, at: Date) -> TeachEvent {
        TeachEvent(kind: .file, at: at, app: app, bundleID: bundleID, text: path)
    }
}

// MARK: - Skills

/// One step of a taught skill: a tool call whose string arguments may hold `{{input}}` placeholders.
public struct TaughtStep: Sendable, Codable, Equatable {
    public var tool: String
    public var args: [String: String]
    /// The step in plain words for the owner ("Open Gmail").
    public var say: String

    public init(tool: String, args: [String: String], say: String) {
        self.tool = tool; self.args = args; self.say = say
    }
}

/// Text the owner typed that changes each run ("Rahul", "flights to Goa").
public struct SkillParameter: Sendable, Codable, Equatable {
    public var name: String
    /// What the owner typed while teaching; used when a run gives no value and the input isn't required.
    public var example: String
    public var field: String?
    /// Must be given on each run (recipients, message text): never reuse the demo value.
    public var required: Bool

    public init(name: String, example: String, field: String? = nil, required: Bool = false) {
        self.name = name; self.example = example; self.field = field; self.required = required
    }
}

public struct TaughtSkill: Sendable, Codable, Equatable, Identifiable {
    /// File-name slug ("send-invoice").
    public var id: String
    public var name: String
    public var keywords: [String]
    public var steps: [TaughtStep]
    public var parameters: [SkillParameter]
    public var createdAt: Date
    public var runs: Int
    public var failures: Int

    public init(id: String, name: String, keywords: [String], steps: [TaughtStep], parameters: [SkillParameter], createdAt: Date,
                runs: Int = 0, failures: Int = 0) {
        self.id = id; self.name = name; self.keywords = keywords; self.steps = steps; self.parameters = parameters
        self.createdAt = createdAt; self.runs = runs; self.failures = failures
    }

    /// Numbered steps for the owner to confirm.
    public var summary: String {
        var lines = steps.enumerated().map {
            "\($0.offset + 1). " + $0.element.say.replacingOccurrences(of: "{{", with: "[").replacingOccurrences(of: "}}", with: "]")
        }
        if !parameters.isEmpty {
            lines.append("Inputs: " + parameters.map { "\($0.name) (\($0.required ? "asked each time" : "default \"\($0.example)\""))" }
                .joined(separator: ", "))
        }
        return lines.joined(separator: "\n")
    }

    /// Context block for the planner when the request matches this skill.
    public var asPlannerHint: String {
        let inputs = parameters.isEmpty ? "" : " with params " + parameters.map(\.name).joined(separator: ", ")
        let body = steps.enumerated().map { "  \($0.offset + 1). \($0.element.say)" }.joined(separator: "\n")
        return "The owner taught you a skill \"\(name)\" by showing it once. To do it, call skill.run(name: \"\(name)\")\(inputs) "
            + "instead of planning the steps yourself:\n" + body
    }
}

// MARK: - Recording → skill

public enum SkillBuilder {
    static let browserBundles: Set<String> = ["com.google.Chrome", "com.google.Chrome.canary", "com.apple.Safari", "company.thebrowser.Browser",
                                              "com.brave.Browser", "org.mozilla.firefox", "com.microsoft.edgemac", "com.vivaldi.Vivaldi"]
    static let browserNames = ["chrome", "safari", "arc", "brave", "firefox", "edge", "vivaldi"]
    static let terminalBundles: Set<String> = ["com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable"]
    static let terminalNames = ["terminal", "iterm", "ghostty", "warp"]
    static let notesBundle = "com.apple.Notes"
    static let maxGoalsPerStep = 8

    static func isBrowser(_ bundle: String?, _ app: String?) -> Bool {
        if let bundle, browserBundles.contains(bundle) { return true }
        let a = app?.lowercased() ?? ""
        return browserNames.contains { a.contains($0) }
    }
    static func isTerminal(_ bundle: String?, _ app: String?) -> Bool {
        if let bundle, terminalBundles.contains(bundle) { return true }
        let a = app?.lowercased() ?? ""
        return terminalNames.contains { a.contains($0) }
    }
    static func isAddressBar(_ label: String?) -> Bool {
        let l = label?.lowercased() ?? ""
        return ["address", "url", "location", "search or type", "search or enter", "search google or type"].contains { l.contains($0) }
    }
    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

    /// Builds a skill from a recording. `vary` holds words the owner said change each time ("Rahul, November").
    public static func build(name: String, events: [TeachEvent], vary: [String] = [], now: Date) -> TaughtSkill {
        let events = clean(events)
        let parameters = detectParameters(events, vary: vary)
        let built = steps(events, parameters: parameters)
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return TaughtSkill(id: slug(trimmed), name: trimmed, keywords: IntentKeywords.of(trimmed), steps: built,
                           parameters: parameters.filter { p in built.contains { $0.args.values.contains { $0.contains("{{\(p.name)}}") } } },
                           createdAt: now)
    }

    /// Drops what must never be in a skill (Omi itself, password managers, banking or login pages, secrets) and noise
    /// (an app shown for under 1.5 s on the way to another, repeats).
    static func clean(_ events: [TeachEvent]) -> [TeachEvent] {
        let policy = TimelinePolicy()
        var out: [TeachEvent] = []
        for e in events {
            guard policy.allowsApp(e.bundleID) else { continue }
            if e.kind == .url, let u = e.text, !policy.allowsURL(u) { continue }
            if e.kind == .typed {
                guard let t = e.text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty, !SecretScanner.containsSecret(t),
                      e.role != "AXSecureTextField" else { continue }
            }
            if e.kind == .app {
                if let last = out.last, last.kind == .app, e.at.timeIntervalSince(last.at) < 1.5 { out.removeLast() }
                if let last = out.last, last.kind == .app, last.app == e.app { continue }
            }
            out.append(e)
        }
        // An app that was only passed through (switching via the terminal, Omi's panel) did nothing: drop its "open" step
        // when the next real action happens in another app.
        return out.enumerated().filter { i, e in
            guard e.kind == .app else { return true }
            guard let next = out[(i + 1)...].first(where: { $0.kind != .app }) else { return i == out.count - 1 }
            return next.app == e.app
        }.map(\.element)
    }

    // MARK: Parameters

    struct ParamRule { let words: [String]; let name: String; let required: Bool }
    static let rules: [ParamRule] = [
        ParamRule(words: ["search", "find", "query", "look up", "lookup"], name: "query", required: false),
        ParamRule(words: ["to", "recipient", "recipients", "send to", "contact", "phone", "email address", "mobile"], name: "recipient", required: true),
        ParamRule(words: ["subject"], name: "subject", required: false),
        ParamRule(words: ["message", "body", "reply", "comment", "compose", "write a message", "type a message"], name: "message", required: true),
        ParamRule(words: ["full name", "first name", "last name", "name"], name: "name", required: false),
        ParamRule(words: ["title"], name: "title", required: false),
        ParamRule(words: ["amount", "price"], name: "amount", required: true),
        ParamRule(words: ["date", "when"], name: "date", required: false),
        ParamRule(words: ["city", "destination", "location", "where"], name: "place", required: false),
    ]

    static func matches(_ label: String, _ words: [String]) -> Bool {
        let lower = label.lowercased()
        let tokens = Set(lower.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        return words.contains { $0.contains(" ") ? lower.contains($0) : tokens.contains($0) }
    }

    /// URLs, domains, paths and emails-in-commands are kept as typed.
    static func looksFixed(_ value: String) -> Bool {
        let v = value.trimmingCharacters(in: .whitespaces)
        if v.contains("://") || v.hasPrefix("/") || v.hasPrefix("~") { return true }
        if !v.contains(" "), !v.contains("@"), v.range(of: #"^[\w-]+(\.[\w-]+)+(/\S*)?$"#, options: .regularExpression) != nil { return true }
        return false
    }

    static func looksLikePersonName(_ value: String) -> Bool {
        let words = value.split(separator: " ")
        guard (1...3).contains(words.count) else { return false }
        return words.allSatisfy { w in
            guard let f = w.first, f.isUppercase, w.count >= 2 else { return false }
            return w.allSatisfy { $0.isLetter || $0 == "." || $0 == "'" || $0 == "-" }
        }
    }

    /// The inputs of a recording: typed text that should change each time, named after its field.
    public static func detectParameters(_ events: [TeachEvent], vary: [String] = []) -> [SkillParameter] {
        let varyWords = vary.flatMap { $0.split(separator: ",") }.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
        var out: [SkillParameter] = []
        var byValue: [String: String] = [:]
        func add(_ base: String, _ value: String, field: String?, required: Bool) {
            let key = value.lowercased()
            guard byValue[key] == nil else { return }
            var name = base, n = 2
            while out.contains(where: { $0.name == name }) { name = "\(base)\(n)"; n += 1 }
            byValue[key] = name
            out.append(SkillParameter(name: name, example: value, field: field, required: required))
        }
        for e in events {
            switch e.kind {
            case .typed:
                guard let value = e.text?.trimmingCharacters(in: .whitespacesAndNewlines), value.count >= 2,
                      !isTerminal(e.bundleID, e.app) else { continue }
                let label = e.label ?? ""
                let owner = varyWords.contains { value.lowercased() == $0 || value.lowercased().contains($0) || label.lowercased() == $0 }
                if looksFixed(value), !owner { continue }
                if let rule = rules.first(where: { matches(label, $0.words) }) {
                    add(rule.name, value, field: e.label, required: rule.required)
                } else if isBrowser(e.bundleID, e.app), isAddressBar(label) {
                    add("query", value, field: e.label, required: false)
                } else if owner {
                    add(slugWord(label) ?? "text", value, field: e.label, required: false)
                } else if looksLikePersonName(value) {
                    add("name", value, field: e.label, required: false)
                }
            case .url:
                guard let u = e.text, let q = searchQuery(u) else { continue }
                if byValue[q.lowercased()] == nil { add("query", q, field: nil, required: false) }
            default: continue
            }
        }
        return out
    }

    static func slugWord(_ label: String) -> String? {
        let w = label.lowercased().split { !$0.isLetter && !$0.isNumber }.prefix(2).joined(separator: "_")
        return w.isEmpty ? nil : w
    }

    /// "https://www.google.com/search?q=flights+to+goa" → "flights to goa".
    static func searchQuery(_ url: String) -> String? {
        guard let c = URLComponents(string: url), let host = c.host?.lowercased() else { return nil }
        let engines = ["google.", "bing.com", "duckduckgo.com", "youtube.com", "search.yahoo."]
        guard engines.contains(where: { host.contains($0) }) else { return nil }
        let key = host.contains("youtube") ? "search_query" : "q"
        let q = c.queryItems?.first(where: { $0.name == key })?.value?.replacingOccurrences(of: "+", with: " ")
            .trimmingCharacters(in: .whitespaces)
        return (q?.isEmpty ?? true) ? nil : q
    }

    // MARK: Steps

    static func steps(_ events: [TeachEvent], parameters: [SkillParameter]) -> [TaughtStep] {
        var steps: [TaughtStep] = []
        var goals: [String] = []
        var goalApp: String?
        var goalWindow: String?
        var currentApp: String?
        var lastWebQuery: Date?
        var skipReturn = false

        func placeholders(_ text: String) -> String {
            replaceValues(text, parameters)
        }
        func flush() {
            defer { goals = []; goalApp = nil; goalWindow = nil }
            guard !goals.isEmpty else { return }
            var start = 0
            while start < goals.count {
                let chunk = goals[start..<min(goals.count, start + maxGoalsPerStep)]
                start += maxGoalsPerStep
                let joined = chunk.joined(separator: ", then ")
                var args: [String: String] = [:]
                var task = joined
                if let app = goalApp {
                    args["app"] = app
                    let window = goalWindow.map { " (window \"\(placeholders($0))\")" } ?? ""
                    task = "In \(app)\(window): \(joined)"
                }
                args["task"] = task
                steps.append(TaughtStep(tool: "computer.do", args: args, say: task))
            }
        }
        func dropTrailingOpen(where match: (String) -> Bool) {
            if let last = steps.last, last.tool == "apps.open", let app = last.args["app"], match(app) { steps.removeLast() }
        }
        func goal(_ e: TeachEvent, _ text: String) {
            let app = e.app ?? currentApp
            if !goals.isEmpty, goalApp != app { flush() }
            if goals.isEmpty {
                goalApp = app
                goalWindow = e.window.flatMap { $0.isEmpty ? nil : String($0.prefix(60)) }
                // computer.do brings the app forward itself.
                if let app { dropTrailingOpen { $0 == app } }
            }
            goals.append(text)
        }

        for (i, e) in events.enumerated() {
            let next = i + 1 < events.count ? events[i + 1] : nil
            switch e.kind {
            case .app:
                guard let name = e.app ?? e.bundleID else { continue }
                flush()
                currentApp = name
                if isBrowser(e.bundleID, e.app), next?.kind == .url { continue }
                if steps.last?.tool == "apps.open", steps.last?.args["app"] == name { continue }
                steps.append(TaughtStep(tool: "apps.open", args: ["app": name], say: "Open \(name)"))

            case .url:
                guard let raw = e.text else { continue }
                if let at = lastWebQuery, e.at.timeIntervalSince(at) < 8 { lastWebQuery = nil; continue }
                flush()
                let search = searchQuery(raw)
                let query = search.map(placeholders) ?? placeholders(raw)
                if steps.last?.tool == "web.open_or_search", steps.last?.args["query"] == query { continue }
                dropTrailingOpen { isBrowser(nil, $0) }
                let host = URLComponents(string: raw)?.host.map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 } ?? raw
                steps.append(TaughtStep(tool: "web.open_or_search", args: ["query": query],
                                       say: search != nil ? "Search the web for \(query)" : "Open \(host)"))

            case .file:
                guard let path = e.text, !path.isEmpty else { continue }
                flush()
                var args = ["path": path]
                if let last = steps.last, last.tool == "apps.open", let app = last.args["app"], app == (e.app ?? currentApp) {
                    steps.removeLast()
                    args["app"] = app
                }
                steps.append(TaughtStep(tool: "files.open", args: args, say: "Open \((path as NSString).lastPathComponent)"))

            case .typed:
                guard let text = e.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { continue }
                let value = placeholders(text)
                if isTerminal(e.bundleID, e.app) {
                    flush()
                    dropTrailingOpen { isTerminal(nil, $0) }
                    steps.append(TaughtStep(tool: "shell.run", args: ["command": text], say: "Run \(text)"))
                    skipReturn = next?.kind == .key && next?.text == "return"
                    continue
                }
                if isBrowser(e.bundleID, e.app), isAddressBar(e.label) {
                    flush()
                    dropTrailingOpen { isBrowser(nil, $0) }
                    steps.append(TaughtStep(tool: "web.open_or_search", args: ["query": value],
                                           say: looksFixed(text) ? "Open \(value)" : "Search the web for \(value)"))
                    lastWebQuery = e.at
                    skipReturn = next?.kind == .key && next?.text == "return"
                    continue
                }
                if e.bundleID == notesBundle, e.role == "AXTextArea" {
                    // A note typed in Notes: one notes.create instead of clicking through the app.
                    if goalApp == e.app { goals = []; goalApp = nil }
                    flush()
                    dropTrailingOpen { $0 == e.app }
                    let lines = value.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                    let title = lines.first ?? value
                    let body = lines.count > 1 ? lines[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
                    steps.append(TaughtStep(tool: "notes.create", args: ["title": title, "body": body], say: "Create a note \"\(title)\""))
                    continue
                }
                let field = (e.label?.isEmpty == false) ? "the \"\(e.label ?? "")\" field" : "the focused text field"
                goal(e, "type \"\(value)\" in \(field)")

            case .click:
                guard let label = e.label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty else { continue }
                if let role = e.role, textRoles.contains(role), next?.kind == .typed, next?.app == e.app { continue }
                goal(e, "click the \(roleWord(e.role)) \"\(placeholders(String(label.prefix(80))))\"")

            case .menu:
                guard let path = e.label, !path.isEmpty else { continue }
                goal(e, "choose \(path) from the menu bar")

            case .key:
                guard let key = e.text else { continue }
                if skipReturn, key == "return" { skipReturn = false; continue }
                skipReturn = false
                goal(e, "press \(keyName(key))")
            }
        }
        flush()
        return steps
    }

    /// Puts `{{name}}` where an input's example appears as whole words (longest first; "Hi" never matches "This").
    static func replaceValues(_ text: String, _ parameters: [SkillParameter]) -> String {
        var t = text
        for p in parameters.sorted(by: { $0.example.count > $1.example.count }) {
            let pattern = #"(?<![\p{L}\p{N}])"# + NSRegularExpression.escapedPattern(for: p.example) + #"(?![\p{L}\p{N}])"#
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let template = NSRegularExpression.escapedTemplate(for: "{{\(p.name)}}")
            t = re.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: template)
        }
        return t
    }

    static func roleWord(_ role: String?) -> String {
        switch role {
        case "AXButton", "AXPopUpButton", "AXMenuButton": return "button"
        case "AXLink": return "link"
        case "AXCheckBox": return "checkbox"
        case "AXRadioButton": return "option"
        case "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox": return "field"
        case "AXTab", "AXTabGroup": return "tab"
        case "AXRow", "AXCell", "AXOutlineRow": return "row"
        case "AXMenuItem": return "menu item"
        case "AXImage": return "icon"
        default: return "item"
        }
    }

    /// "cmd+shift+s" → "Command+Shift+S", "return" → "Return".
    static func keyName(_ key: String) -> String {
        key.split(separator: "+").map { part -> String in
            switch part.lowercased() {
            case "cmd": return "Command"
            case "ctrl": return "Control"
            case "alt", "opt": return "Option"
            case "shift": return "Shift"
            default: return part.count == 1 ? part.uppercased() : part.capitalized
            }
        }.joined(separator: "+")
    }

    /// Short, content-derived file name: "Send invoice to Rahul!" → "send-invoice-to-rahul".
    public static func slug(_ name: String) -> String {
        let s = name.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: "-")
        return s.isEmpty ? "skill" : String(s.prefix(40)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    /// The text typed into a field between two reads of its value.
    public static func typedText(before: String, after: String) -> String {
        guard after != before else { return "" }
        let typed = after.hasPrefix(before) ? String(after.dropFirst(before.count)) : after
        return typed.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Running a skill (pure part)

public enum SkillRunner {
    public struct Call: Sendable, Equatable {
        public var tool: String
        public var args: [String: String]
        public var say: String
    }

    /// Steps with inputs filled in, or the names of required inputs that are missing.
    public static func resolve(_ skill: TaughtSkill, values: [String: String]) -> Result<[Call], MissingInputs> {
        var filled: [String: String] = [:]
        var missing: [String] = []
        let given = Dictionary(values.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { a, _ in a })
        for p in skill.parameters {
            if let v = given[p.name.lowercased()]?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { filled[p.name] = v }
            else if p.required { missing.append(p.name) }
            else { filled[p.name] = p.example }
        }
        guard missing.isEmpty else { return .failure(MissingInputs(names: missing)) }
        let calls = skill.steps.map { step in
            Call(tool: step.tool, args: step.args.mapValues { fill($0, filled) }, say: fill(step.say, filled))
        }
        return .success(calls)
    }

    public struct MissingInputs: Error, Sendable, Equatable { public var names: [String] }

    /// Replaces `{{name}}`; inside a URL the value is percent-encoded.
    static func fill(_ text: String, _ values: [String: String]) -> String {
        guard text.contains("{{") else { return text }
        let isURL = text.contains("://")
        var t = text
        for (k, v) in values {
            let value = isURL ? (v.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? v) : v
            t = t.replacingOccurrences(of: "{{\(k)}}", with: value)
        }
        return t
    }

    /// Params as the model sends them: a JSON object, a JSON object in a string, "a: x; b: y", or one bare value
    /// when the skill has a single input.
    public static func parseParams(_ raw: OmiLLM.JSONValue?, for skill: TaughtSkill) -> [String: String] {
        guard let raw else { return [:] }
        func fromObject(_ o: OmiLLM.JSONObject) -> [String: String] {
            var out: [String: String] = [:]
            for (k, v) in o {
                if let s = v.stringValue { out[k] = s }
                else if !v.isNull { out[k] = v.serialized() }
            }
            return out
        }
        if let o = raw.objectValue { return fromObject(o) }
        guard let s = raw.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return [:] }
        if s.hasPrefix("{"), let o = (try? OmiLLM.JSONValue.parse(s))?.objectValue { return fromObject(o) }
        var out: [String: String] = [:]
        if s.contains(":") || s.contains("=") {
            for part in s.split(whereSeparator: { $0 == ";" || $0 == "\n" }) {
                guard let sep = part.firstIndex(where: { $0 == ":" || $0 == "=" }) else { continue }
                let k = part[..<sep].trimmingCharacters(in: .whitespaces)
                let v = part[part.index(after: sep)...].trimmingCharacters(in: .whitespaces)
                if !k.isEmpty { out[k] = v }
            }
            if !out.isEmpty, out.keys.contains(where: { k in skill.parameters.contains { $0.name.lowercased() == k.lowercased() } }) {
                return out
            }
        }
        if skill.parameters.count == 1, let only = skill.parameters.first { return [only.name: s] }
        return out
    }
}

// MARK: - Matching

public enum SkillMatcher {
    /// The skill a request asks for: its name said as a phrase, or all of its name's keywords. nil when unsure.
    public static func match(_ text: String, in skills: [TaughtSkill]) -> TaughtSkill? {
        let t = " " + FeedbackClassifier.normalize(text) + " "
        let q = Set(IntentKeywords.of(text))
        var best: (TaughtSkill, Double)?
        for s in skills {
            let n = FeedbackClassifier.normalize(s.name)
            var score = 0.0
            if !n.isEmpty, t.contains(" \(n) ") {
                score = 1 + Double(n.count) / 1000
            } else {
                let k = Set(s.keywords)
                guard !k.isEmpty else { continue }
                let shared = q.intersection(k).count
                if shared == k.count { score = 0.8 + Double(shared) / 100 }
                else if shared >= 2 {
                    let jaccard = Double(shared) / Double(q.union(k).count)
                    if jaccard >= 0.5 { score = jaccard * 0.7 }
                }
            }
            if s.failures > s.runs, s.failures >= 3 { score *= 0.5 }
            if score >= 0.35, score > (best?.1 ?? 0) { best = (s, score) }
        }
        return best?.0
    }
}

// MARK: - Storage

/// Taught skills as JSON files, one per skill ("<slug>.json"), in a folder the app passes in. nil = teaching is off.
public actor SkillBook {
    public nonisolated let folder: URL?
    private var skills: [String: TaughtSkill]

    public init(folder: URL?) {
        self.folder = folder
        self.skills = Self.load(folder)
    }

    static func load(_ folder: URL?) -> [String: TaughtSkill] {
        guard let folder else { return [:] }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var loaded: [String: TaughtSkill] = [:]
        for f in files where f.pathExtension == "json" {
            if let data = try? Data(contentsOf: f), let s = try? decoder.decode(TaughtSkill.self, from: data) { loaded[s.id] = s }
        }
        return loaded
    }

    public nonisolated var isEnabled: Bool { folder != nil }

    public func all() -> [TaughtSkill] { skills.values.sorted { $0.name.lowercased() < $1.name.lowercased() } }

    public func skill(named name: String) -> TaughtSkill? {
        skills[SkillBuilder.slug(name)] ?? skills.values.first { $0.name.lowercased() == name.lowercased() }
    }

    public func match(_ text: String) -> TaughtSkill? { SkillMatcher.match(text, in: Array(skills.values)) }

    /// The planner hint for a request, or "" when no skill fits.
    public func plannerHint(for text: String) -> String { match(text)?.asPlannerHint ?? "" }

    /// Saves (replacing a skill of the same name). Returns the file, or nil when teaching is off.
    @discardableResult
    public func save(_ skill: TaughtSkill) throws -> URL? {
        guard let folder else { return nil }
        skills[skill.id] = skill
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let url = folder.appendingPathComponent("\(skill.id).json")
        try encoder.encode(skill).write(to: url, options: .atomic)
        return url
    }

    public func recordRun(_ id: String, ok: Bool) {
        guard var s = skills[id] else { return }
        if ok { s.runs += 1 } else { s.failures += 1 }
        try? save(s)
    }
}

// MARK: - Live recorder

public enum TeachStartResult: Sendable, Equatable {
    /// `keyboard` false: no Input Monitoring, so Return and shortcuts aren't seen (typed text still is, from fields).
    case started(keyboard: Bool)
    case alreadyRecording
    /// The permission to turn on, by its System Settings name.
    case needsPermission(String)
}

/// What the teach tools need from a recorder (the app's `TeachRecorder`; tests inject a fake).
public protocol TeachRecording: Sendable {
    func begin() async -> TeachStartResult
    /// Stops and returns the recording; nil when it wasn't recording.
    func end() async -> [TeachEvent]?
    /// Stops and throws the recording away.
    func discard() async
    func isActive() async -> Bool
}

/// Records the owner's actions semantically: a listen-only CGEventTap (never modifies or blocks events) tells it
/// when a click or key happens; the Accessibility API says what was clicked and what each field now holds.
/// Never reads secure text fields, never stores ordinary keystrokes, ignores Omi's own windows and excluded apps.
/// Stops by itself after `maxDuration`.
@MainActor
public final class TeachRecorder: TeachRecording {
    public private(set) var recording = false
    public var maxDuration: Duration = .seconds(900)
    public var maxEvents = 400

    private var events: [TeachEvent] = []
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var observer: NSObjectProtocol?
    private var autoStop: Task<Void, Never>?
    private var field: FieldSnapshot?
    private var lastDocument: String?
    private var lastURL: String?
    private let policy = TimelinePolicy()
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    private struct FieldSnapshot {
        let node: AXNode
        let value: String
        let label: String?
        let role: String?
        let app: String?
        let bundle: String?
    }

    public init() {}

    public func isActive() async -> Bool { recording }

    public func begin() async -> TeachStartResult {
        if recording { return .alreadyRecording }
        guard AXIsProcessTrusted() else { return .needsPermission("Accessibility") }
        // Keyboard events only with Input Monitoring already granted: never trigger the system prompt from here.
        let keyboard = CGPreflightListenEventAccess()
        var types: [CGEventType] = [.leftMouseDown, .rightMouseDown]
        if keyboard { types.append(.keyDown) }
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                          eventsOfInterest: mask, callback: teachTapCallback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            return .needsPermission("Accessibility")
        }
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.source = src
        events = []
        field = nil
        lastDocument = nil
        lastURL = nil
        recording = true

        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let name = app?.localizedName, bundle = app?.bundleIdentifier, pid = app?.processIdentifier
            MainActor.assumeIsolated { self?.appActivated(name: name, bundle: bundle, pid: pid) }
        }
        if let front = NSWorkspace.shared.frontmostApplication {
            appActivated(name: front.localizedName, bundle: front.bundleIdentifier, pid: front.processIdentifier)
        }
        let limit = maxDuration
        autoStop = Task { [weak self] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled else { return }
            self?.teardown()
        }
        return .started(keyboard: keyboard)
    }

    public func end() async -> [TeachEvent]? {
        guard recording || !events.isEmpty else { return nil }
        flushField()
        teardown()
        let out = events
        events = []
        return out
    }

    public func discard() async {
        teardown()
        events = []
    }

    /// The Chrome bridge reports page loads here (Chrome's web content isn't always in the AX tree).
    public func noteURL(_ url: String) {
        guard recording, url != lastURL, policy.allowsURL(url) else { return }
        lastURL = url
        append(TeachEvent(kind: .url, at: Date(), app: "Google Chrome", bundleID: "com.google.Chrome", text: url))
    }

    private func teardown() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        tap = nil; source = nil; observer = nil
        autoStop?.cancel(); autoStop = nil
        recording = false
    }

    fileprivate func reenable() {
        if let tap, recording { CGEvent.tapEnable(tap: tap, enable: true) }
    }

    private func append(_ e: TeachEvent) {
        guard recording, events.count < maxEvents else { return }
        events.append(e)
    }

    private func allowed(pid: pid_t) -> NSRunningApplication? {
        guard pid != ownPID, let app = NSRunningApplication(processIdentifier: pid), policy.allowsApp(app.bundleIdentifier) else { return nil }
        return app
    }

    // MARK: Events

    private func appActivated(name: String?, bundle: String?, pid: pid_t?) {
        guard recording else { return }
        flushField()
        guard let pid, allowed(pid: pid) != nil, let name else { return }
        append(.appActivated(name, bundleID: bundle, at: Date()))
        scheduleLook()
    }

    fileprivate func mouseDown(at point: CGPoint) {
        guard recording else { return }
        flushField()   // the field's value before this click changes focus
        defer { scheduleLook() }
        var raw: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &raw) == .success,
              let raw else { return }
        var pid: pid_t = 0
        AXUIElementGetPid(raw, &pid)
        guard let app = allowed(pid: pid) else { return }
        let node = Self.labelled(AXNode(raw))
        let role = node.role
        if role == "AXMenuBarItem" { return }   // opening a menu: the item chosen is what counts
        if role == "AXMenuItem" {
            append(.menu(Self.menuPath(node), app: app.localizedName ?? "", bundleID: app.bundleIdentifier, at: Date()))
            return
        }
        if node.subrole == "AXSecureTextField" { return }
        guard let label = Self.label(of: node) else { return }
        append(TeachEvent(kind: .click, at: Date(), app: app.localizedName, bundleID: app.bundleIdentifier, role: role,
                          label: String(label.prefix(120)), window: Self.windowTitle(of: node)))
    }

    fileprivate func keyDown(code: Int64, flags: CGEventFlags, chars: String) {
        guard recording else { return }
        let command = flags.contains(.maskCommand), control = flags.contains(.maskControl)
        let named: String? = switch code {
        case 36, 76: "return"
        case 48: "tab"
        case 53: "escape"
        default: nil
        }
        let front = NSWorkspace.shared.frontmostApplication
        let frontAllowed = front.flatMap { allowed(pid: $0.processIdentifier) } != nil
        if let named, !command, !control {
            flushField()   // read before the app handles the key
            if named != "tab", frontAllowed, let front {
                append(.key(named, app: front.localizedName ?? "", bundleID: front.bundleIdentifier, at: Date()))
            }
            scheduleLook()
            return
        }
        if command || control {
            let c = chars.lowercased()
            // Copy, paste, cut, select all, undo: the field's new value already says what happened.
            if command, !control, ["c", "v", "x", "a", "z"].contains(c) { return }
            guard !c.isEmpty, frontAllowed, let front else { return }
            flushField()
            var parts: [String] = []
            if control { parts.append("ctrl") }
            if flags.contains(.maskAlternate) { parts.append("alt") }
            if flags.contains(.maskShift) { parts.append("shift") }
            if command { parts.append("cmd") }
            parts.append(named ?? c)
            append(.key(parts.joined(separator: "+"), app: front.localizedName ?? "", bundleID: front.bundleIdentifier, at: Date()))
            scheduleLook()
            return
        }
        // Ordinary typing: nothing is stored per key. The first key into a field snapshots its value before it.
        if field == nil { snapshotFocused() }
    }

    // MARK: Fields

    private func snapshotFocused() {
        let sys = AXNode.systemWide
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sys.element, kAXFocusedUIElementAttribute as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXUIElementGetTypeID() else { field = nil; return }
        let node = AXNode(unsafeDowncast(v, to: AXUIElement.self))
        if let f = field, CFEqual(f.node.element, node.element) { return }
        var pid: pid_t = 0
        AXUIElementGetPid(node.element, &pid)
        guard let app = allowed(pid: pid) else { field = nil; return }
        let role = node.role
        guard let role, SkillBuilder.textRoles.contains(role) || node.subrole == "AXSearchField" else { field = nil; return }
        // Secure fields: never even read their value.
        guard node.subrole != "AXSecureTextField", role != "AXSecureTextField" else { field = nil; return }
        field = FieldSnapshot(node: node, value: node.value ?? "", label: Self.fieldLabel(node), role: role,
                              app: app.localizedName, bundle: app.bundleIdentifier)
    }

    private func flushField() {
        guard let snap = field else { return }
        field = nil
        guard let now = snap.node.value else { return }
        let typed = SkillBuilder.typedText(before: snap.value, after: now)
        guard !typed.isEmpty, typed.count <= 4_000, !SecretScanner.containsSecret(typed) else { return }
        append(TeachEvent(kind: .typed, at: Date(), app: snap.app, bundleID: snap.bundle, role: snap.role, label: snap.label, text: typed))
    }

    /// After the app has handled a click or key: snapshot the newly focused field, note documents and pages.
    private func scheduleLook() {
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            self?.lookAround()
            try? await Task.sleep(for: .milliseconds(1_300))
            self?.lookForPage()
        }
    }

    private func lookAround() {
        guard recording else { return }
        snapshotFocused()
        guard let front = NSWorkspace.shared.frontmostApplication, let app = allowed(pid: front.processIdentifier) else { return }
        let window: AXNode? = AXNode.app(pid: app.processIdentifier).attr(kAXFocusedWindowAttribute as String).map { (w: AXUIElement) in AXNode(w) }
        if let doc: String = window?.attr(kAXDocumentAttribute as String), doc != lastDocument {
            lastDocument = doc
            if let url = URL(string: doc), url.isFileURL {
                append(.file(url.path, app: app.localizedName, bundleID: app.bundleIdentifier, at: Date()))
            }
        }
        lookForPage()
    }

    private func lookForPage() {
        guard recording, let front = NSWorkspace.shared.frontmostApplication, let app = allowed(pid: front.processIdentifier),
              SkillBuilder.isBrowser(app.bundleIdentifier, app.localizedName) else { return }
        guard let window: AXUIElement = AXNode.app(pid: app.processIdentifier).attr(kAXFocusedWindowAttribute as String) else { return }
        guard let web = AXNode(window).find(maxNodes: 400, where: { $0.role == "AXWebArea" }) else { return }
        let url: String? = (web.attr("AXURL") as URL?)?.absoluteString ?? web.attr("AXURL")
        guard let url, url != lastURL, policy.allowsURL(url) else { return }
        lastURL = url
        append(.url(url, app: app.localizedName ?? "Browser", bundleID: app.bundleIdentifier, at: Date()))
    }

    // MARK: AX helpers

    /// A click often lands on a text or image inside the button: walk up to the nearest element with a label.
    static func labelled(_ node: AXNode) -> AXNode {
        var cur = node
        for _ in 0..<3 {
            let role = cur.role ?? ""
            if ["AXButton", "AXLink", "AXMenuItem", "AXCheckBox", "AXRadioButton", "AXTab", "AXPopUpButton", "AXTextField",
                "AXTextArea", "AXComboBox", "AXRow", "AXCell", "AXMenuBarItem"].contains(role) { return cur }
            guard let parent: AXUIElement = cur.attr(kAXParentAttribute as String) else { return cur }
            let p = AXNode(parent)
            if label(of: cur) != nil, !["AXButton", "AXLink", "AXMenuItem", "AXRow", "AXCell"].contains(p.role ?? "") { return cur }
            cur = p
        }
        return node
    }

    static func label(of node: AXNode) -> String? {
        if SkillBuilder.textRoles.contains(node.role ?? "") { return fieldLabel(node) }
        let candidates: [String?] = [node.title, node.desc, node.attr(kAXHelpAttribute as String),
                                     node.role == "AXStaticText" || node.role == "AXLink" ? node.value : nil]
        return candidates.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty && $0.count <= 120 }
    }

    static func fieldLabel(_ node: AXNode) -> String? {
        var candidates: [String?] = [node.title, node.desc, node.attr("AXPlaceholderValue")]
        if let titleElement: AXUIElement = node.attr("AXTitleUIElement") {
            let t = AXNode(titleElement)
            candidates.append(t.value ?? t.title)
        }
        candidates.append(node.attr(kAXHelpAttribute as String))
        return candidates.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty && $0.count <= 80 }
    }

    static func windowTitle(of node: AXNode) -> String? {
        guard let w: AXUIElement = node.attr(kAXWindowAttribute as String) else { return nil }
        return AXNode(w).title.map { String($0.prefix(80)) }
    }

    /// "File > Export as PDF…" from a menu item up through its menus to the menu bar item.
    static func menuPath(_ item: AXNode) -> String {
        var parts = [item.title ?? ""]
        var cur = item
        for _ in 0..<6 {
            guard let parent: AXUIElement = cur.attr(kAXParentAttribute as String) else { break }
            let p = AXNode(parent)
            if p.role == "AXMenuItem" || p.role == "AXMenuBarItem", let t = p.title, !t.isEmpty { parts.insert(t, at: 0) }
            if p.role == "AXMenuBarItem" || p.role == "AXMenuBar" { break }
            cur = p
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " > ")
    }
}

/// Listen-only tap callback (main run loop). Returns the event untouched; reads only position, key code and flags,
/// plus the character of ⌘/⌃ shortcuts.
private func teachTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, info: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let info, Thread.isMainThread else { return Unmanaged.passUnretained(event) }
    let recorder = Unmanaged<TeachRecorder>.fromOpaque(info).takeUnretainedValue()
    let location = event.location
    let code = event.getIntegerValueField(.keyboardEventKeycode)
    let flags = event.flags
    var chars = ""
    if type == .keyDown, !flags.intersection([.maskCommand, .maskControl]).isEmpty {
        var length = 0
        var buffer = [UniChar](repeating: 0, count: 4)
        event.keyboardGetUnicodeString(maxStringLength: 4, actualStringLength: &length, unicodeString: &buffer)
        chars = String(utf16CodeUnits: buffer, count: min(length, 4))
    }
    MainActor.assumeIsolated {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput: recorder.reenable()
        case .leftMouseDown, .rightMouseDown: recorder.mouseDown(at: location)
        case .keyDown: recorder.keyDown(code: code, flags: flags, chars: chars)
        default: break
        }
    }
    return Unmanaged.passUnretained(event)
}
