import Foundation
import OmiFoundation
import OmiLLM
import OmiResolve
import OmiStore
import OmiTools

// Watchers and reminders (D3): "when Rahul replies on WhatsApp", "when the build in nument finishes",
// "at 6 pm remind me to call Maa". The `watch.*` tools store them; `ProactiveEngine.tick()` polls the sources.

/// What the owner's words ask to watch for. The model usually passes the structured fields; this parser fills gaps.
public struct ParsedWatch: Sendable, Equatable {
    public var kind: WatchKind
    public var target: String?
    public var fireAt: Date?
    public var note: String?
}

public enum WatchParser {
    public static func parse(_ text: String, now: Date, timeZone: TimeZone) -> ParsedWatch? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = t.lowercased()
        if let who = capture(lower, original: t, [
            #"when (.+?) (?:replies|reply|responds|messages|texts|writes|gets back)"#,
            #"jab (.+?) (?:ka |ki )?(?:reply|message|msg|jawab)"#,
            #"if (.+?) (?:replies|messages|texts)"#,
        ]), lower.contains("mail") == false {
            return ParsedWatch(kind: .whatsappReply, target: cleanName(who), fireAt: nil, note: nil)
        }
        if let who = capture(lower, original: t, [
            #"when (.+?) (?:emails|mails|sends (?:me )?(?:an |the )?(?:e-?mail|mail))"#,
            #"(?:e-?mail|mail) from (.+?)(?: comes| arrives| lands|$)"#,
            #"when (.+?) (?:replies|reply|responds) (?:on|by|to my) (?:e-?mail|mail|gmail)"#,
        ]) {
            return ParsedWatch(kind: .emailFrom, target: cleanName(who), fireAt: nil, note: nil)
        }
        if let project = capture(lower, original: t, [
            #"(?:build|tests?|compile|compilation|deploy|job|script) (?:in|for|of|on) (?:the )?(.+?) (?:finishes|finished|is done|completes|ends|passes|fails|stops|khatam)"#,
            #"when (?:the )?(.+?) (?:build|tests?) (?:finishes|is done|completes|ends|passes)"#,
            #"when (.+?) finishes building"#,
        ]) {
            return ParsedWatch(kind: .buildDone, target: project.replacingOccurrences(of: " project", with: ""), fireAt: nil, note: nil)
        }
        if let at = WatchTime.parse(lower, now: now, timeZone: timeZone) {
            return ParsedWatch(kind: .time, target: nil, fireAt: at, note: reminderNote(t))
        }
        return nil
    }

    /// "at 6 pm remind me to call Maa" → "call Maa".
    public static func reminderNote(_ text: String) -> String? {
        var s = text
        for pattern in [#"(?i)^.*?\bremind me (?:to |about |that )?"#, #"(?i)^.*?\byaad dila(?:na|do|dena)?\b"#] {
            if let r = s.range(of: pattern, options: .regularExpression) { s = String(s[r.upperBound...]); break }
        }
        for pattern in [
            #"(?i)\b(?:at|by|around) \d{1,2}(?::\d{2})?\s*(?:am|pm|a\.m\.|p\.m\.)?"#, #"(?i)\bin (?:\d+|an?|half an?) (?:minutes?|mins?|hours?|hrs?)\b"#,
            #"(?i)\b\d{1,2}(?::\d{2})?\s*(?:am|pm)\b"#, #"(?i)\b(?:tomorrow|today|tonight|kal|aaj)\b"#, #"(?i)\b(?:shaam|subah|raat|dopahar)?\s*\d{1,2} baje\b"#,
        ] {
            s = s.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: " ,.!?")).replacingOccurrences(of: "  ", with: " ")
        return s.isEmpty ? nil : s
    }

    static func capture(_ lower: String, original: String, _ patterns: [String]) -> String? {
        for p in patterns {
            guard let re = try? NSRegularExpression(pattern: p),
                  let m = re.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)), m.numberOfRanges > 1
            else { continue }
            let ns = m.range(at: 1)
            var value: String
            // Keep the owner's capitalisation ("Rahul") when lowercasing didn't change the length.
            if original.utf16.count == lower.utf16.count, let o = Range(ns, in: original) {
                value = String(original[o])
            } else if let r = Range(ns, in: lower) {
                value = String(lower[r])
            } else {
                continue
            }
            value = value.trimmingCharacters(in: .whitespaces)
            if !value.isEmpty { return value }
        }
        return nil
    }

    static func cleanName(_ s: String) -> String {
        var t = s
        for p in ["tell me ", "let me know ", "ping me ", "notify me ", "batana ", "bata dena "] where t.lowercased().hasPrefix(p) {
            t = String(t.dropFirst(p.count))
        }
        return t.trimmingCharacters(in: CharacterSet(charactersIn: " ,."))
    }
}

/// Times in reminders: "at 6 pm", "6:30", "in 20 minutes", "in an hour", "tomorrow at 9", "shaam 6 baje".
public enum WatchTime {
    public static func parse(_ lower: String, now: Date, timeZone: TimeZone) -> Date? {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        if let m = match(lower, #"\bin (\d+|an?|half an?) (minutes?|mins?|hours?|hrs?|ghante|minute)\b"#)
            ?? match(lower, #"\b(\d+|aadhe) (minute|minat|ghante|ghanta)(?: mein| me| baad)\b"#) {
            let raw = m[0]
            let n: Double = raw.hasPrefix("half") || raw == "aadhe" ? 0.5 : raw.hasPrefix("a") ? 1 : Double(raw) ?? 1
            let unit = m[1]
            let hours = unit.hasPrefix("h") || unit.hasPrefix("ghant")
            if raw.hasPrefix("half") || raw == "aadhe" { return now.addingTimeInterval(30 * 60) }
            return now.addingTimeInterval(n * (hours ? 3_600 : 60))
        }
        let tomorrow = lower.contains("tomorrow") || lower.range(of: #"\bkal\b"#, options: .regularExpression) != nil
        var hour: Int?
        var minute = 0
        var meridiem: String?
        if let m = match(lower, #"\b(\d{1,2})(?::(\d{2}))?\s*(am|pm|a\.m\.|p\.m\.)"#) {
            hour = Int(m[0]); minute = Int(m[1]) ?? 0; meridiem = m[2].hasPrefix("a") ? "am" : "pm"
        } else if let m = match(lower, #"\b(?:at|by|around) (\d{1,2})(?::(\d{2}))?\b"#) {
            hour = Int(m[0]); minute = Int(m[1]) ?? 0
        } else if let m = match(lower, #"\b(\d{1,2})(?::(\d{2}))? baje\b"#) {
            hour = Int(m[0]); minute = Int(m[1]) ?? 0
            if ["shaam", "raat", "dopahar"].contains(where: lower.contains) { meridiem = "pm" }
            if lower.contains("subah") { meridiem = "am" }
        } else if lower.contains("tonight") {
            hour = 21
        }
        if lower.contains("evening") || lower.contains("tonight") || lower.contains("afternoon") { meridiem = meridiem ?? "pm" }
        if lower.contains("morning") { meridiem = meridiem ?? "am" }
        guard var h = hour, (0...23).contains(h), (0...59).contains(minute) else { return nil }
        if meridiem == "pm", h < 12 { h += 12 }
        if meridiem == "am", h == 12 { h = 0 }
        let base = tomorrow ? (cal.date(byAdding: .day, value: 1, to: now) ?? now) : now
        func at(_ hour: Int, on day: Date) -> Date? { cal.date(bySettingHour: hour, minute: minute, second: 0, of: day) }
        guard var date = at(h, on: base) else { return nil }
        if !tomorrow, date <= now {
            // "at 6" said at 3 pm means 6 pm; at 7 pm it means 6 tomorrow morning.
            if meridiem == nil, h < 12, let pm = at(h + 12, on: base), pm > now {
                date = pm
            } else if let next = cal.date(byAdding: .day, value: 1, to: date) {
                date = next
            }
        }
        return date
    }

    static func match(_ s: String, _ pattern: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s))
        else { return nil }
        return (1..<m.numberOfRanges).map { i in Range(m.range(at: i), in: s).map { String(s[$0]) } ?? "" }
    }
}

/// Build and test processes in a project folder (`ps` + `lsof` through the shell service).
public enum BuildProbe {
    static let buildPattern =
        #"(swift-build|swift-test|swift (build|test)|xcodebuild|(^|/)make( |$)|cargo (build|test|run)|npm (run )?(build|test)|bun (run )?(build|test)|pnpm (run )?(build|test)|yarn (build|test)|gradle|tsc( |$)|go (build|test)|pytest|next build|vite build|webpack|docker build|mvn )"#

    /// PIDs of build-like processes whose working directory is inside `path`.
    public static func buildPIDs(in path: String, shell: any ShellExecuting) async -> [Int32] {
        let ps = await shell.run("ps -axo pid=,command=", cwd: nil, timeout: .seconds(5))
        let me = ProcessInfo.processInfo.processIdentifier
        var candidates: [Int32] = []
        for line in ps.stdout.split(separator: "\n") {
            let parts = line.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1)
            guard parts.count == 2, let pid = Int32(parts[0]), pid != me else { continue }
            let command = String(parts[1])
            guard !command.hasPrefix("ps "), command.range(of: buildPattern, options: .regularExpression) != nil else { continue }
            candidates.append(pid)
        }
        guard !candidates.isEmpty else { return [] }
        let lsof = await shell.run(
            "lsof -a -d cwd -p \(candidates.prefix(40).map(String.init).joined(separator: ",")) -Fpn", cwd: nil, timeout: .seconds(5))
        var out: [Int32] = []
        var current: Int32?
        let root = (path as NSString).standardizingPath
        for line in lsof.stdout.split(separator: "\n") {
            if line.hasPrefix("p") { current = Int32(line.dropFirst()) }
            if line.hasPrefix("n"), let pid = current, String(line.dropFirst()).hasPrefix(root) { out.append(pid) }
        }
        return out
    }

    /// The PIDs from `pids` that are still running.
    public static func alive(_ pids: [Int32], shell: any ShellExecuting) async -> [Int32] {
        guard !pids.isEmpty else { return [] }
        let ps = await shell.run("ps -o pid= -p \(pids.map(String.init).joined(separator: ","))", cwd: nil, timeout: .seconds(5))
        let running = Set(ps.stdout.split(whereSeparator: \.isNewline).compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) })
        return pids.filter(running.contains)
    }
}

/// Baselines stored with a watcher (JSON in `watcher.baseline`).
struct WatchBaseline: Codable, Sendable, Equatable {
    var preview: String?
    var unread: Int?
    var ids: [String]?
    var pids: [Int32]?

    var json: String { (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}" }
    static func parse(_ s: String?) -> WatchBaseline? {
        guard let s, let d = s.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(WatchBaseline.self, from: d)
    }
}

/// `watch.add`, `watch.list`, `watch.cancel`.
enum WatchPack {
    static let all: [ToolDefinition] = [add, list, cancel]
    static let notReady = "Reminders aren't available right now."

    static let add = ToolDefinition(
        name: "watch.add",
        description: "Remind the owner at a time, or tell them when something happens: a WhatsApp reply, an email from someone, "
            + "a build or tests finishing in a project. Omi shows a card then. Use it for 'remind me', 'tell me when', "
            + "'let me know when'. Not for alarms or timers.",
        schema: .object([
            .init("condition", .string(description: "The owner's words, e.g. 'when Rahul replies on WhatsApp'")),
            .init("kind", .string(enumValues: WatchKind.allCases.map(\.rawValue)), required: false),
            .init("who", .string(description: "Chat name or email sender, for whatsapp_reply / email_from"), required: false),
            .init("project", .string(description: "Project name, for build_done"), required: false),
            .init("at", .string(description: "Local time yyyy-MM-ddTHH:mm, for time"), required: false),
            .init("note", .string(description: "What to remind them, e.g. 'call Maa'"), required: false),
        ]),
        risk: .reversible, timeout: .seconds(15), pack: .watch, sideEffects: true, outputClass: .c2
    ) { args, ctx in
        guard let store = ctx.services.watchers else { return .fail(notReady) }
        let condition = try ToolKit.required(args, "condition")
        let now = ctx.clock.now
        let tz = TimeZone(identifier: "Asia/Kolkata") ?? .current
        let parsed = WatchParser.parse(condition, now: now, timeZone: tz)
        guard let kind = args.string("kind").flatMap(WatchKind.init(rawValue:)) ?? parsed?.kind else {
            return .fail("I couldn't tell what to watch for. Say who, which project, or a time.")
        }
        var record = WatcherRecord(id: OmiID.make(at: now), kind: kind, condition: condition, createdAt: now)
        let reply: String
        switch kind {
        case .time:
            guard let at = ToolKit.date(args.string("at"), timeZone: tz) ?? parsed?.fireAt else {
                return .fail("What time should I remind you?")
            }
            guard at > now.addingTimeInterval(-60) else { return .fail("That time has already passed today.") }
            record.fireAt = at
            record.note = args.string("note") ?? parsed?.note ?? WatchParser.reminderNote(condition)
            record.expiresAt = at.addingTimeInterval(86_400)
            reply = "Okay, I'll remind you at \(Self.clock(at, now: now, tz: tz))."
        case .whatsappReply:
            guard var who = args.string("who") ?? parsed?.target else { return .fail("Whose reply should I watch for?") }
            if let wa = await ctx.services.whatsapp?(), let chats = try? await wa.chats() {
                // Relationship-aware match first ("maa" → "Mom ❤️"); else the one chat whose name contains the words.
                let containing = chats.filter { $0.name.lowercased().contains(who.lowercased()) }
                switch WhatsAppPack.resolve(who, in: chats, lexicon: ctx.services.lexicon) {
                case .success(let name): who = name
                case .failure(let e):
                    guard containing.count == 1 else { return .fail(AgentRuntime.describe(e)) }
                    who = containing[0].name
                }
                let row = chats.first { $0.name == who }
                record.baseline = WatchBaseline(preview: row?.preview, unread: row?.unread ?? 0).json
            }
            record.target = who
            record.expiresAt = now.addingTimeInterval(2 * 86_400)
            reply = "Okay, I'll tell you when \(who) replies on WhatsApp."
        case .emailFrom:
            guard let who = args.string("who") ?? parsed?.target else { return .fail("Whose email should I watch for?") }
            guard let mail = await ctx.services.gmail?() else { return .fail("Gmail isn't connected. Settings → Google.") }
            let existing = (try? await mail.inbox(query: EmailWatch.query(who), max: 10)) ?? []
            record.target = who
            record.baseline = WatchBaseline(ids: existing.map(\.id)).json
            record.expiresAt = now.addingTimeInterval(2 * 86_400)
            reply = "Okay, I'll tell you when \(who) emails you."
        case .buildDone:
            let name = args.string("project") ?? parsed?.target ?? ""
            guard !name.isEmpty else { return .fail("Which project's build?") }
            guard let resolver = await ctx.services.projects?() else { return .fail("I can't look up projects right now.") }
            let project: ProjectCandidate
            switch resolver.resolve(name) {
            case .pick(let s): project = s.candidate
            case .ask(let choices, _):
                return .fail("Which one: " + choices.map(\.candidate.name).joined(separator: " or ") + "?")
            case .notFound(let message): return .fail(message)
            }
            let pids = await BuildProbe.buildPIDs(in: project.path, shell: ctx.services.shell)
            record.target = project.path
            record.note = project.name
            record.baseline = WatchBaseline(pids: pids).json
            record.expiresAt = now.addingTimeInterval(4 * 3_600)
            reply = pids.isEmpty
                ? "Nothing is building in \(project.name) yet. I'll tell you when a build there starts and finishes."
                : "Okay, I'll tell you when the build in \(project.name) finishes."
        }
        try await store.add(record)
        let saved = try await store.watcher(record.id) != nil
        return ToolResult.result(
            ok: true, summary: reply,
            data: ["id": .string(record.id), "kind": .string(kind.rawValue), "target": record.target.map(BridgeJSON.string) ?? .null,
                   "at": ToolKit.iso(record.fireAt)],
            verification: saved ? .verified : .unverified("not found after saving"), undo: nil)
    }

    static let list = ToolDefinition(
        name: "watch.list", description: "List the reminders and watches Omi is keeping.", schema: .object([]), risk: .safe,
        pack: .watch, outputClass: .c2
    ) { _, ctx in
        guard let store = ctx.services.watchers else { return .fail(notReady) }
        let active = try await store.active()
        let data = BridgeJSON.array(active.map { w -> BridgeJSON in
            ["id": .string(w.id), "kind": .string(w.kind.rawValue), "condition": .string(w.condition),
             "note": w.note.map(BridgeJSON.string) ?? .null, "at": ToolKit.iso(w.fireAt)]
        })
        return .ok(active.isEmpty ? "No reminders or watches." : "\(active.count) active.", data: data)
    }

    static let cancel = ToolDefinition(
        name: "watch.cancel", description: "Cancel a reminder or watch: its id from watch.list, or describe it.",
        schema: .object([.init("query", .string(description: "Id or words from it"))]), risk: .reversible, pack: .watch,
        sideEffects: true
    ) { args, ctx in
        guard let store = ctx.services.watchers else { return .fail(notReady) }
        let query = try ToolKit.required(args, "query").lowercased()
        let active = try await store.active()
        let words = query.split(separator: " ").map(String.init).filter { $0.count > 2 }
        guard let target = active.first(where: { $0.id.lowercased() == query })
            ?? active.first(where: { w in
                let hay = (w.condition + " " + (w.note ?? "") + " " + (w.target ?? "")).lowercased()
                return !words.isEmpty && words.allSatisfy { hay.contains($0) }
            })
            ?? active.first(where: { w in words.contains { (w.condition + " " + (w.note ?? "")).lowercased().contains($0) } })
        else { return .fail("I couldn't find that reminder.") }
        try await store.setStatus(target.id, .cancelled)
        return .ok("Cancelled.", data: ["id": .string(target.id), "condition": .string(target.condition)])
    }

    /// "6:00 PM", "6:00 PM tomorrow".
    static func clock(_ date: Date, now: Date, tz: TimeZone) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = tz
        f.dateFormat = "h:mm a"
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        if cal.isDate(date, inSameDayAs: now) { return f.string(from: date) }
        if let t = cal.date(byAdding: .day, value: 1, to: now), cal.isDate(date, inSameDayAs: t) { return f.string(from: date) + " tomorrow" }
        f.dateFormat = "h:mm a, d MMM"
        return f.string(from: date)
    }
}

enum EmailWatch {
    /// Gmail query for "an unread email from X" (name or address).
    static func query(_ who: String) -> String {
        let w = who.contains("@") ? who : "\"\(who.replacingOccurrences(of: "\"", with: ""))\""
        return "in:inbox is:unread newer_than:2d from:\(w)"
    }
}
