import Foundation
import OmiLLM
import OmiTools

/// Apple Shortcuts through the `shortcuts` CLI (`shortcuts list`, `shortcuts run "<name>" -i <file>`).
enum ShortcutsPack {
    static let all: [ToolDefinition] = [list, run]

    static let list = ToolDefinition(
        name: "shortcuts.list", description: "The owner's Apple Shortcuts app automations (names). Not website shortcuts or Chrome's New Tab tiles: those are sites (web.open_or_search).", schema: .object([]), risk: .safe,
        timeout: .seconds(20), pack: .shortcuts
    ) { _, ctx in
        switch await ShortcutsCLI.names(ctx.services.shell) {
        case .failure(let f): return f.result
        case .success(let names):
            let shown = Array(names.prefix(100))
            return .ok(names.isEmpty ? "No shortcuts yet." : "\(names.count) shortcuts.",
                       data: .array(shown.map { .string($0) }))
        }
    }

    static let run = ToolDefinition(
        name: "shortcuts.run",
        description: "Run one of the owner's Apple Shortcuts by name (close names are matched). Optional text input; "
            + "returns the shortcut's text output.",
        schema: .object([
            .init("name", .string(description: "Shortcut name as the owner said it")),
            .init("input", .string(description: "Text passed to the shortcut as its input"), required: false),
        ]),
        risk: .safe, timeout: .seconds(90), pack: .shortcuts, sideEffects: true,
        dynamicRisk: { args in
            guard let name = args.string("name"), ShortcutsCLI.looksSensitive(name) else { return nil }
            return DynamicRisk(.risky, reason: "This shortcut may send, delete or pay")
        },
        preview: { args in
            let name = args.string("name") ?? "the shortcut"
            return PreviewText(title: "Run shortcut", spoken: "Run \(name)?", spokenHinglish: "\(name) चला दूँ?")
        },
        precheck: { args, ctx in
            guard let asked = args.string("name") else { return .fail(.fail("Which shortcut?")) }
            switch await ShortcutsCLI.names(ctx.services.shell) {
            case .failure(let f): return .fail(f.result)
            case .success(let names):
                switch ShortcutsCLI.match(asked, in: names) {
                case .exact(let name), .close(let name):
                    // A close match that turns out to send, delete or pay must come back by its real name so the risk
                    // check (and the owner's confirmation) sees it.
                    if name != asked, ShortcutsCLI.looksSensitive(name), !ShortcutsCLI.looksSensitive(asked) {
                        return .fail(.fail("The closest shortcut is \"\(name)\". Call shortcuts.run with that exact name.",
                                           data: ["match": .string(name)]))
                    }
                    var values = args.values.objectValue ?? JSONObject()
                    values["name"] = .string(name)
                    return .proceed(ToolArguments(values: .object(values), references: args.references))
                case .ambiguous(let options):
                    return .fail(.fail("Several shortcuts match. Which one?", data: .array(options.map { .string($0) })))
                case .none(let suggestions):
                    return .fail(.fail("No shortcut called \"\(asked)\".", data: .array(suggestions.map { .string($0) })))
                }
            }
        }
    ) { args, ctx in
        let name = try ToolKit.required(args, "name")
        return await ShortcutsCLI.run(name, input: args.string("input"), shell: ctx.services.shell)
    }
}

enum ShortcutsCLI {
    enum Match: Equatable {
        case exact(String)
        case close(String)
        case ambiguous([String])
        case none([String])
    }

    static func names(_ shell: any ShellExecuting) async -> Result<[String], ToolFailure> {
        let out = await shell.run("/usr/bin/shortcuts list", cwd: nil, timeout: .seconds(15))
        guard out.exitCode == 0 else {
            return .failure(ToolFailure("Couldn't list Shortcuts: \(out.stderr.prefix(160))"))
        }
        let names = out.stdout.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return .success(names)
    }

    static func run(_ name: String, input: String?, shell: any ShellExecuting) async -> ToolResult {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("omi-shortcuts", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let id = UUID().uuidString
        let output = dir.appendingPathComponent("\(id)-out.txt")
        var command = "/usr/bin/shortcuts run \(quote(name))"
        var inputFile: URL?
        if let input, !input.isEmpty {
            let f = dir.appendingPathComponent("\(id)-in.txt")
            do { try Data(input.utf8).write(to: f) } catch { return .fail("Couldn't prepare the input.") }
            inputFile = f
            command += " -i \(quote(f.path))"
        }
        command += " -o \(quote(output.path)) --output-type public.plain-text"
        let out = await shell.run(command, cwd: nil, timeout: .seconds(85))
        defer {
            try? FileManager.default.removeItem(at: output)
            if let inputFile { try? FileManager.default.removeItem(at: inputFile) }
        }
        if out.timedOut { return .fail("\(name) is still running after 85 s.") }
        guard out.exitCode == 0 else {
            let reason = out.stderr.split(whereSeparator: \.isNewline).first.map(String.init) ?? "exit code \(out.exitCode)"
            return .fail("\(name) didn't finish: \(reason.prefix(160))")
        }
        var text = (try? String(contentsOf: output, encoding: .utf8)) ?? out.stdout
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count > 4_000 { text = String(text.prefix(4_000)) + "…" }
        return .ok(text.isEmpty ? "Ran \(name)." : "Ran \(name).", data: text.isEmpty ? .null : ["output": .string(text)])
    }

    /// Names that suggest sending, deleting or paying.
    static func looksSensitive(_ name: String) -> Bool {
        let words = tokens(name)
        let risky: Set<String> = [
            "send", "sends", "message", "messages", "text", "email", "mail", "tweet", "post", "share", "reply", "call",
            "delete", "remove", "erase", "trash", "clear", "wipe", "pay", "payment", "transfer", "upi", "buy", "purchase",
            "order", "donate", "tip", "bhejo", "bhej",
        ]
        return words.contains { risky.contains($0) }
    }

    /// Fuzzy match: exact (case/spacing-insensitive) → contains → word overlap → edit distance.
    static func match(_ query: String, in names: [String]) -> Match {
        let q = normalized(query)
        guard !q.isEmpty, !names.isEmpty else { return .none(Array(names.prefix(8))) }
        if let exact = names.first(where: { normalized($0) == q }) { return .exact(exact) }
        let scored = names.map { ($0, score(q, normalized($0))) }.sorted { $0.1 > $1.1 }
        guard let best = scored.first, best.1 >= 0.55 else {
            return .none(scored.prefix(5).filter { $0.1 > 0.2 }.map(\.0))
        }
        let close = scored.filter { best.1 - $0.1 < 0.05 }
        if close.count > 1 { return .ambiguous(close.prefix(5).map(\.0)) }
        return .close(best.0)
    }

    static func score(_ q: String, _ n: String) -> Double {
        if n.isEmpty { return 0 }
        let qt = Set(q.split(separator: " ")), nt = Set(n.split(separator: " "))
        var s = 0.0
        if n.contains(q) || q.contains(n) {
            s = max(s, 0.7 + 0.3 * Double(min(q.count, n.count)) / Double(max(q.count, n.count)))
        }
        if !qt.isEmpty {
            let overlap = Double(qt.intersection(nt).count)
            s = max(s, 0.85 * overlap / Double(max(qt.count, nt.count)) + 0.1 * overlap / Double(qt.count))
        }
        let d = Double(levenshtein(Array(q), Array(n)))
        s = max(s, 1 - d / Double(max(q.count, n.count)) - 0.05)
        return s
    }

    static func normalized(_ s: String) -> String {
        let filler: Set<String> = ["my", "the", "shortcut", "shortcuts", "run", "a", "wala", "waala"]
        let t = tokens(s).filter { !filler.contains($0) }
        return (t.isEmpty ? tokens(s) : t).joined(separator: " ")
    }

    static func tokens(_ s: String) -> [String] {
        s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    static func levenshtein(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var cur = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }

    /// Single-quoted for zsh.
    static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
