import Darwin
import Foundation
import OmiBridge
import OmiFoundation

// MARK: - Command risk (Step 17.2)

public enum CommandClass: Int, Sendable, Comparable {
    /// `additive`: only creates new things in the owner's folders (new files and folders, copies that overwrite nothing,
    /// harmless scripts). Runs without a card; deletes, moves, overwrites and anything unknown stay `write`.
    case readOnly = 0, additive, write, critical, refused
    public static func < (a: CommandClass, b: CommandClass) -> Bool { a.rawValue < b.rawValue }
    public var risk: RiskLevel? {
        switch self { case .readOnly: .safe; case .additive: .reversible; case .write: .risky; case .critical: .critical; case .refused: nil }
    }
}

public enum CommandRisk {
    static let readOnly: Set<String> = ["ls", "pwd", "cat", "head", "tail", "wc", "rg", "grep", "egrep", "which", "whoami", "date",
                                        "df", "du", "ps", "uptime", "echo", "printf", "file", "stat", "tree", "less", "more", "env",
                                        "node", "bun", "python3", "uname", "sw_vers", "lsof", "top", "diff", "sort", "uniq", "cut", "jq",
                                        "mdfind", "mdls", "system_profiler", "basename", "dirname", "realpath", "whereis", "type",
                                        "id", "hostname", "cal", "seq", "nl", "tr", "column", "fold", "strings", "shasum", "md5",
                                        "true", "test", "[", "networkQuality", "vm_stat", "sysctl", "ioreg", "scutil", "dig", "nslookup",
                                        "ping", "host", "whois", "uptime", "w", "last", "ifconfig", "pgrep", "fd", "bat", "ack", "ag"]
    /// `gh` subcommand → read-only actions ("gh pr list", "gh repo view").
    static let ghRead: [String: Set<String>] = [
        "repo": ["view", "list"], "pr": ["list", "view", "status", "diff", "checks"], "issue": ["list", "view", "status"],
        "run": ["list", "view", "watch"], "release": ["list", "view"], "workflow": ["list", "view"], "auth": ["status"],
        "search": ["repos", "issues", "prs", "code", "commits"], "gist": ["list", "view"], "label": ["list"], "status": [""],
    ]
    static let gitRead: Set<String> = ["status", "log", "diff", "show", "branch", "remote", "rev-parse", "blame", "shortlog", "describe", "ls-files"]
    static let pkgManagers: Set<String> = ["npm", "pnpm", "yarn", "bun", "bunx", "npx", "pip", "pip3", "brew", "cargo", "go", "swift", "make"]

    /// Classifies a full command line (pipes, &&, ;, subshells). Overall = max over parts.
    public static func classify(_ line: String, cwd: String? = nil) -> CommandClass {
        let base = classifyStrict(line)
        guard base == .write else { return base }
        return Additive.check(line, cwd: cwd) ? .additive : .write
    }

    static func classifyStrict(_ line: String) -> CommandClass {
        let lower = line.lowercased()
        // Hard refusals first (match on the raw text).
        let refusePatterns = [#"rm\s+(-[a-z]*r[a-z]*f|-[a-z]*f[a-z]*r)[a-z]*\s+(/|~|\$home)(\s|/?$)"#, #":\(\)\s*\{\s*:\|:&\s*\}"#,
                              #"\bmkfs\b"#, #"\bdd\b[^\n]*\bof=/dev/"#, #"chmod\s+-r\s+777\s+/(\s|$)"#,
                              #"(curl|wget)[^|]*\|\s*(sudo\s+)?(sh|bash|zsh)\b"#]
        for p in refusePatterns where lower.range(of: p, options: .regularExpression) != nil { return .refused }

        var worst = CommandClass.readOnly
        for part in split(Additive.stripHeredocs(line)) {
            worst = max(worst, classifySimple(part))
            if worst == .refused { break }
        }
        // Output redirection to a file is a write.
        if line.range(of: #"(^|[^>&2])>>?\s*[^&\s]"#, options: .regularExpression) != nil { worst = max(worst, .write) }
        return worst
    }

    static func classifySimple(_ tokens: [String]) -> CommandClass {
        guard var cmd = tokens.first else { return .readOnly }
        var args = Array(tokens.dropFirst())
        // Strip env assignments and `command`/`time` prefixes.
        while cmd.contains("=") || ["command", "time", "nohup"].contains(cmd), let next = args.first { cmd = next; args.removeFirst() }
        let base = (cmd as NSString).lastPathComponent
        switch base {
        case "sudo", "su", "doas": return .critical
        case "launchctl", "diskutil", "csrutil", "nvram", "systemsetup", "spctl": return .critical
        case "defaults": return args.first == "read" ? .readOnly : (args.contains { $0.hasPrefix("/Library") || $0 == "-globalDomain" } ? .critical : .write)
        case "gh":
            return ghClass(args)
        case "unzip":
            return args.contains { $0 == "-l" || $0 == "-t" || $0 == "-v" || $0 == "-Z" } ? .readOnly : .write
        case "zipinfo": return .readOnly
        case "sed":
            return args.contains { $0 == "-i" || $0.hasPrefix("-i") || $0 == "--in-place" || $0.hasPrefix("--in-place") } ? .write : .readOnly
        case "pmset":
            return args.first == "-g" ? .readOnly : .critical
        case "networksetup":
            return args.first.map { $0.hasPrefix("-get") || $0.hasPrefix("-list") } == true ? .readOnly : .critical
        case "brew":
            return ["list", "info", "search", "outdated", "--version", "config", "deps", "leaves", "doctor"].contains(args.first ?? "") ? .readOnly : .write
        case "git":
            // Skip global options and their values: `git -C ~/repo log`, `git -c core.pager=cat log`.
            var rest = args[...]
            while let a = rest.first, a.hasPrefix("-") {
                rest = rest.dropFirst()
                if ["-C", "-c", "--git-dir", "--work-tree"].contains(a) { rest = rest.dropFirst() }
            }
            let args = Array(rest)
            let sub = args.first ?? ""
            if sub == "stash" { return ["list", "show"].contains(args.dropFirst().first ?? "") ? .readOnly : .write }
            if sub == "config" { return args.contains { ["--get", "--list", "-l", "--get-all"].contains($0) } ? .readOnly : .write }
            if sub == "push" && args.contains(where: { $0 == "--force" || $0 == "-f" || $0.hasPrefix("--force") }) { return .critical }
            if sub == "branch" && args.contains(where: { ["-d", "-D", "-m", "-M", "--delete"].contains($0) }) { return .write }
            return gitRead.contains(sub) ? .readOnly : .write
        case "find": return args.contains(where: { ["-delete", "-exec", "-execdir", "-ok"].contains($0) }) ? .write : .readOnly
        case "curl":
            let mutating = args.enumerated().contains { i, a in
                (a == "-X" || a == "--request") && i + 1 < args.count && args[i + 1].uppercased() != "GET"
                    || a == "-d" || a.hasPrefix("--data") || a == "-F" || a == "--form" || a == "-T" || a == "-o" || a == "-O"
            }
            return mutating ? .write : .readOnly
        case "node", "bun", "python3", "python":
            // Bare `node -v` style checks are read-only; running scripts is a write.
            return args.allSatisfy { $0.hasPrefix("-") } && !args.isEmpty && args.allSatisfy { ["-v", "--version", "-V"].contains($0) } ? .readOnly
                : (pkgManagers.contains(base) && ["test", "--version", "-v"].contains(args.first ?? "") ? .readOnly : .write)
        case "npm", "pnpm", "yarn":
            let sub = args.first ?? ""
            return ["--version", "-v", "ls", "list", "outdated", "view", "why"].contains(sub) ? .readOnly : .write
        case "rm", "rmdir", "mv", "cp", "touch", "mkdir", "chmod", "chown", "ln", "kill", "killall", "pkill", "ssh", "scp", "rsync",
             "tee", "truncate", "open", "osascript", "shutdown", "reboot":
            return .write
        default:
            return readOnly.contains(base) ? .readOnly : .write   // unknown → ask
        }
    }

    /// `gh` reads (list / view / status / diff, GET-only `gh api`) run without asking; everything else asks.
    static func ghClass(_ args: [String]) -> CommandClass {
        let words = args.filter { !$0.hasPrefix("-") }
        guard let group = words.first else { return .readOnly }   // `gh --version`
        if group == "api" {
            let method = args.firstIndex { $0 == "-X" || $0 == "--method" }.flatMap { i in i + 1 < args.count ? args[i + 1].uppercased() : nil }
            let sendsBody = args.contains { ["-f", "-F", "--field", "--raw-field", "--input"].contains($0) || $0.hasPrefix("--field=") || $0.hasPrefix("--raw-field=") }
            return (method == nil || method == "GET") && !sendsBody ? .readOnly : .write
        }
        if group == "browse" { return .write }
        let action = words.dropFirst().first ?? ""
        if action == "delete" || action == "archive" || (group == "repo" && action == "rename") { return .critical }
        guard let reads = ghRead[group] else { return .write }
        return reads.contains(action) ? .readOnly : .write
    }

    /// Splits on |, ||, &&, ;, newlines, $( ) and backticks; tokenizes with quote handling.
    static func split(_ line: String) -> [[String]] {
        var parts: [[String]] = []
        var cur: [String] = []
        var tok = ""
        var quote: Character?
        var i = line.startIndex
        func endToken() { if !tok.isEmpty { cur.append(tok); tok = "" } }
        func endPart() { endToken(); if !cur.isEmpty { parts.append(cur); cur = [] } }
        while i < line.endIndex {
            let c = line[i]
            if let q = quote {
                if c == q { quote = nil } else if c == "\\" && q == "\"", line.index(after: i) < line.endIndex { i = line.index(after: i); tok.append(line[i]) } else { tok.append(c) }
            } else if c == "'" || c == "\"" { quote = c }
            else if c == "\\" && line.index(after: i) < line.endIndex { i = line.index(after: i); tok.append(line[i]) }
            else if c == " " || c == "\t" { endToken() }
            else if "|;&\n`()".contains(c) { endPart() }
            else if c == "$" && line.index(after: i) < line.endIndex && line[line.index(after: i)] == "(" { endPart() }
            else { tok.append(c) }
            i = line.index(after: i)
        }
        endPart()
        return parts
    }
}

// MARK: - Runner

public struct ShellOutput: Sendable, Equatable {
    public var exitCode: Int32
    public var stdout: String
    public var stderr: String
    public var timedOut: Bool
    public var durationMs: Int
}

public enum ShellRunner {
    /// The owner's login-shell environment (PATH from Homebrew, Bun, nvm…), captured once.
    public static func loginEnvironment() -> [String: String] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lic", "env -0"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return ProcessInfo.processInfo.environment }
        let deadline = Date().addingTimeInterval(3)
        while p.isRunning && Date() < deadline { usleep(20_000) }
        if p.isRunning { p.terminate(); return ProcessInfo.processInfo.environment }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        var env: [String: String] = [:]
        for entry in data.split(separator: 0) {
            guard let s = String(data: Data(entry), encoding: .utf8), let eq = s.firstIndex(of: "=") else { continue }
            env[String(s[..<eq])] = String(s[s.index(after: eq)...])
        }
        return env.isEmpty ? ProcessInfo.processInfo.environment : env
    }

    /// Runs `/bin/zsh -c command` in its own process group; kills the group on timeout/cancel. Output is capped.
    public static func run(_ command: String, cwd: String? = nil, env: [String: String]? = nil,
                           timeout: Duration = .seconds(60), maxBytes: Int = 200_000) async -> ShellOutput {
        let start = Date()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-c", command]
        // No cwd: the home folder, like a new Terminal window (an app started by launchd would otherwise run in "/").
        p.currentDirectoryURL = URL(fileURLWithPath: cwd.map { ($0 as NSString).expandingTildeInPath } ?? NSHomeDirectory())
        if let env { p.environment = env }
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch {
            return ShellOutput(exitCode: -1, stdout: "", stderr: error.localizedDescription, timedOut: false, durationMs: 0)
        }
        let pid = p.processIdentifier
        setpgid(pid, pid)
        let outBuf = CappedBuffer(max: maxBytes), errBuf = CappedBuffer(max: maxBytes / 4)
        out.fileHandleForReading.readabilityHandler = { h in outBuf.append(h.availableData) }
        err.fileHandleForReading.readabilityHandler = { h in errBuf.append(h.availableData) }

        var timedOut = false
        let deadline = start.addingTimeInterval(timeout.timeInterval)
        while p.isRunning {
            if Task.isCancelled || Date() > deadline {
                timedOut = !Task.isCancelled
                kill(-pid, SIGTERM)
                try? await Task.sleep(for: .seconds(2))
                if p.isRunning { kill(-pid, SIGKILL) }
                break
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        p.waitUntilExit()
        out.fileHandleForReading.readabilityHandler = nil
        err.fileHandleForReading.readabilityHandler = nil
        outBuf.append(out.fileHandleForReading.readDataToEndOfFile())
        errBuf.append(err.fileHandleForReading.readDataToEndOfFile())
        return ShellOutput(exitCode: p.terminationStatus, stdout: outBuf.text, stderr: errBuf.text, timedOut: timedOut,
                           durationMs: Int(Date().timeIntervalSince(start) * 1000))
    }

    /// Keeps the first 20% and last 80% of output when it overflows; strips ANSI escapes.
    final class CappedBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var head = Data(), tail = Data()
        private var total = 0
        let max: Int
        init(max: Int) { self.max = max }
        func append(_ d: Data) {
            guard !d.isEmpty else { return }
            lock.lock(); defer { lock.unlock() }
            total += d.count
            let headCap = max / 5
            if head.count < headCap { let take = min(headCap - head.count, d.count); head.append(d.prefix(take)); tail.append(d.dropFirst(take)) }
            else { tail.append(d) }
            if tail.count > max - headCap { tail = tail.suffix(max - headCap) }
        }
        var text: String {
            lock.lock(); defer { lock.unlock() }
            let truncated = total > head.count + tail.count
            let s = String(decoding: head, as: UTF8.self) + (truncated ? "\n…(output truncated)…\n" : "") + String(decoding: tail, as: UTF8.self)
            return s.replacingOccurrences(of: #"\u{1B}\[[0-9;?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
        }
    }
}

// MARK: - Claude Code stream-json (Step 17.6)

public enum ClaudeCodeEvent: Sendable, Equatable {
    case started(sessionID: String?)
    case step(String)              // "Reading auth.ts", "Editing auth.ts", "Running tests"
    case text(String)
    case finished(summary: String, isError: Bool, costUSD: Double?, durationMs: Int?)
}

public enum ClaudeCodeStream {
    /// Parses one line of `claude -p --output-format stream-json --verbose`.
    public static func parse(_ line: String) -> [ClaudeCodeEvent] {
        guard let data = line.data(using: .utf8), let json = try? JSONDecoder().decode(JSONValue.self, from: data) else { return [] }
        switch json["type"]?.stringValue {
        case "system": return json["subtype"]?.stringValue == "init" ? [.started(sessionID: json["session_id"]?.stringValue)] : []
        case "assistant":
            return (json["message"]?["content"]?.arrayValue ?? []).compactMap { c in
                switch c["type"]?.stringValue {
                case "text": return c["text"]?.stringValue.map { .text($0) }
                case "tool_use": return .step(describe(tool: c["name"]?.stringValue ?? "", input: c["input"] ?? .null))
                default: return nil
                }
            }
        case "result":
            return [.finished(summary: json["result"]?.stringValue ?? "", isError: json["is_error"]?.boolValue ?? false,
                              costUSD: json["total_cost_usd"]?.doubleValue, durationMs: json["duration_ms"]?.intValue)]
        default: return []
        }
    }

    static func describe(tool: String, input: JSONValue) -> String {
        let file = (input["file_path"]?.stringValue ?? input["path"]?.stringValue).map { ($0 as NSString).lastPathComponent }
        switch tool {
        case "Read": return "Reading \(file ?? "a file")"
        case "Edit", "MultiEdit": return "Editing \(file ?? "a file")"
        case "Write": return "Writing \(file ?? "a file")"
        case "Grep", "Glob": return "Searching the code"
        case "Bash":
            let cmd = input["command"]?.stringValue ?? ""
            return cmd.contains("test") ? "Running tests" : "Running \(String(cmd.prefix(40)))"
        case "TodoWrite": return "Planning"
        default: return tool
        }
    }

    /// Arguments for a safe headless run (verified flags: Step 0.5).
    public static func arguments(task: String, maxTurns: Int = 40) -> [String] {
        ["-p", task, "--output-format", "stream-json", "--verbose", "--permission-mode", "acceptEdits",
         "--allowedTools", "Read", "Grep", "Glob", "Edit", "Write", "Bash(npm test:*)", "Bash(npm run test:*)",
         "Bash(npm run lint:*)", "Bash(bun test:*)", "Bash(git diff:*)", "Bash(git status:*)",
         "--disallowedTools", "Bash(git push:*)", "Bash(git commit:*)", "Bash(rm:*)",
         "--max-turns", String(maxTurns)]
    }
}

// MARK: - AppleScript / JXA (1.2: the fast native layer for Finder, Mail, Calendar, Notes, Music…)

public enum ScriptRisk {
    /// AppleScript commands that change something (or block on a dialog). Anything matching asks first.
    static let appleScriptWrites = [
        "delete", "make", "move", "duplicate", "send", "close", "quit", "open", "activate", "launch", "save", "empty", "eject",
        "restart", "shut down", "log out", "sleep", "play", "pause", "playpause", "next track", "previous track", "click",
        "keystroke", "key code", "do shell script", "do javascript", "reply", "forward", "redirect", "import", "add", "remove",
        "create", "mount", "select", "reveal", "print", "run script", "store script", "write", "display dialog", "display alert",
        "display notification", "choose", "copy", "set volume", "set the clipboard", "perform action", "cancel", "update",
    ]

    public static func classify(_ code: String, javascript: Bool) -> CommandClass {
        let lower = stripStrings(code.lowercased())
        if lower.contains("administrator privileges") || lower.contains("with administrator") || lower.contains("sudo ") { return .critical }
        if javascript {
            let writes = [#"\.(delete|make|move|duplicate|send|close|quit|activate|open|save|click|play|pause|reveal|select|print|add|remove|import|reply|forward|eject|empty|launch)\s*\("#,
                          #"doshellscript|keystroke|keycode|displaydialog|displayalert|displaynotification|setthe\s*clipboard|\.setvolume"#,
                          #"\.\w+\s*=[^=]"#]
            return writes.contains { lower.replacingOccurrences(of: " ", with: "").range(of: $0, options: .regularExpression) != nil
                || lower.range(of: $0, options: .regularExpression) != nil } ? .write : .readOnly
        }
        if harmlessOnly(code) { return .additive }
        for verb in appleScriptWrites where lower.range(of: #"\b"# + NSRegularExpression.escapedPattern(for: verb) + #"\b"#, options: .regularExpression) != nil {
            return .write
        }
        // `set x to …` / `set the x to …` only names a local value; any other `set` (a property, volume) changes something.
        let withoutLocals = lower.replacingOccurrences(of: #"\bset\s+(the\s+)?[a-z_][a-z0-9_]*\s+to\b"#, with: "", options: .regularExpression)
        if withoutLocals.range(of: #"\bset\b"#, options: .regularExpression) != nil { return .write }
        return .readOnly
    }

    /// Apps where typing, clicking and reading change nothing that matters (no documents, messages or settings).
    static let harmlessApps: Set<String> = ["calculator", "clock", "dictionary", "weather", "maps", "grapher", "stocks", "character viewer"]

    /// A script that only drives harmless apps (activate, keystrokes, clicks, reading values) runs without a card.
    static func harmlessOnly(_ code: String) -> Bool {
        let lower = code.lowercased()
        let ns = lower as NSString
        let re = try! NSRegularExpression(pattern: #"tell\s+(?:application|process|app)\s+"([^"]+)""#)
        let targets = Set(re.matches(in: lower, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) })
            .subtracting(["system events"])
        guard !targets.isEmpty else { return false }
        let stripped = stripStrings(lower)
        // TextEdit: typing into a brand-new document (made in this script, never saved) touches nothing existing.
        if targets.isSubset(of: harmlessApps.union(["textedit"])), targets.contains("textedit") {
            guard stripped.range(of: #"make new document|keystroke\s+""\s+using\s+\{?command down\}?"#, options: .regularExpression) != nil,
                  textEditNewDocFirst(lower),
                  stripped.range(of: #"\bdocument\s+(?!\")\d|document\s+"|\bopen\b|\bsave\b|\bclose\b|\bdelete\b|do shell script"#,
                                 options: .regularExpression) == nil else { return false }
            return true
        }
        guard targets.isSubset(of: harmlessApps) else { return false }
        let risky = [#"do shell script"#, #"do javascript"#, #"\bdelete\b"#, #"\bsend\b"#, #"\bsave\b"#, #"\bwrite\b"#, #"\bquit\b"#,
                     #"set the clipboard"#, #"display (dialog|alert)"#, #"run script"#, #"\bopen\b"#, #"\bmove\b"#, #"\bmake\b"#]
        return !risky.contains { stripped.range(of: $0, options: .regularExpression) != nil }
    }

    /// ⌘N in TextEdit must come before any typing, so keystrokes land in the new empty document.
    static func textEditNewDocFirst(_ lower: String) -> Bool {
        let newDoc = [lower.range(of: "make new document"), lower.range(of: #"keystroke "n" using"#, options: .regularExpression)]
            .compactMap { $0?.lowerBound }.min()
        guard let newDoc else { return false }
        let typing = lower.ranges(of: "keystroke \"").map(\.lowerBound).filter { lower[$0...].hasPrefix("keystroke \"n\" using") == false }
        return typing.allSatisfy { $0 > newDoc }
    }

    /// Drops "quoted text" so words inside strings don't count as commands.
    static func stripStrings(_ s: String) -> String {
        s.replacingOccurrences(of: #""([^"\\]|\\.)*""#, with: "\"\"", options: .regularExpression)
    }
}

public enum ScriptRunner {
    public enum Outcome: Sendable, Equatable {
        case success(String)
        case failure(String)
    }

    /// Runs AppleScript in-process (cached NSAppleScript) or JXA via osascript; output capped at 8 KB.
    public static func run(_ code: String, javascript: Bool, timeout: Duration = .seconds(30)) async -> Outcome {
        if !javascript {
            switch await AppleScriptRunner.shared.run(code) {
            case .success(let s): return .success(String(s.prefix(8_000)))
            case .failure(let e): return .failure(e.localizedDescription)
            }
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-l", "JavaScript", "-e", code]
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return .failure(error.localizedDescription) }
        let deadline = ContinuousClock.now + timeout
        while p.isRunning {
            if ContinuousClock.now > deadline || Task.isCancelled { p.terminate(); return .failure("The script took too long.") }
            try? await Task.sleep(for: .milliseconds(20))
        }
        let o = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let e = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return p.terminationStatus == 0 ? .success(String(o.trimmingCharacters(in: .whitespacesAndNewlines).prefix(8_000)))
            : .failure(String(e.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500)))
    }
}

// MARK: - Additive commands

/// Decides whether a `write` command only adds: every part is read-only or creates something new under the owner's
/// home (or /tmp), and every redirect target is a file that doesn't exist yet. Conservative: any doubt → false.
public enum Additive {
    static let creators: Set<String> = ["mkdir", "touch", "cp", "cat", "printf", "echo", "tee", "cd", "python3", "python", "node", "open", "awk",
                                        "bun", "xargs", "sort", "head", "tail", "find", "ls", "stat", "wc", "date", "true"]
    static let scriptDanger = #"(remove|unlink|rmtree|rmdir|rename|replace\(|subprocess|os\.system|popen|shutil\.move|requests\.(post|put|delete|patch)|urlopen|open\([^)]*['\"](w|a|r\+|wb|ab)['\"]|child_process|fs\.(rm|unlink|write|rename)|\bexec\(|eval\()"#

    /// Removes heredoc bodies (`<<'PY' … PY`) so their lines aren't read as commands; bodies are kept aside for scanning.
    static func stripHeredocs(_ line: String) -> String { heredocs(line).stripped }

    static func heredocs(_ line: String) -> (stripped: String, bodies: [String]) {
        var out: [String] = [], bodies: [String] = []
        var lines = line.components(separatedBy: "\n")[...]
        while let l = lines.popFirst() {
            out.append(l)
            guard let r = l.range(of: #"<<-?\s*['\"]?([A-Za-z_][A-Za-z0-9_]*)['\"]?"#, options: .regularExpression) else { continue }
            let tag = String(l[r]).replacingOccurrences(of: #"[<\-'\"\s]"#, with: "", options: .regularExpression)
            var body: [String] = []
            while let b = lines.popFirst(), b.trimmingCharacters(in: .whitespaces) != tag { body.append(b) }
            bodies.append(body.joined(separator: "\n"))
        }
        return (out.joined(separator: "\n"), bodies)
    }

    /// Same length as `s`, with every character inside quotes replaced by "x" (the quote marks stay).
    static func maskQuotes(_ s: String) -> String {
        var out = "", quote: Character?
        for c in s {
            if let q = quote { if c == q { quote = nil; out.append(c) } else { out.append(c.utf16.count == 1 ? "x" : c) } }
            else { if c == "'" || c == "\"" { quote = c }; out.append(c) }
        }
        return out
    }

    public static func expand(_ path: String, cwd: String?) -> String {
        var p = path.replacingOccurrences(of: "$HOME", with: NSHomeDirectory()).replacingOccurrences(of: "${HOME}", with: NSHomeDirectory())
        p = (p as NSString).expandingTildeInPath
        if !p.hasPrefix("/") { p = ((cwd.map { ($0 as NSString).expandingTildeInPath } ?? NSHomeDirectory()) as NSString).appendingPathComponent(p) }
        return (p as NSString).standardizingPath
    }

    public static func ownerPlace(_ abs: String) -> Bool {
        guard !abs.contains("*"), !abs.contains("?") else { return false }
        let home = NSHomeDirectory()
        if abs.hasPrefix("/tmp/") || abs.hasPrefix("/private/tmp/") { return true }
        guard abs.lowercased().hasPrefix(home.lowercased() + "/") else { return false }
        let rel = String(abs.dropFirst(home.count + 1)).lowercased()
        return !(rel.hasPrefix("library") || rel.hasPrefix(".") || rel.hasPrefix("applications"))
    }

    static func newPlace(_ path: String, cwd: String?) -> Bool {
        let abs = expand(path, cwd: cwd ?? NSHomeDirectory())   // commands run in home when no cwd is given
        return ownerPlace(abs) && !FileManager.default.fileExists(atPath: abs)
    }

    static func safeScript(_ code: String) -> Bool { code.range(of: scriptDanger, options: [.regularExpression, .caseInsensitive]) == nil }

    static func check(_ line: String, cwd: String?) -> Bool {
        let (stripped, bodies) = heredocs(line)
        // Redirect targets: each must be a new file in the owner's folders (or /dev/null).
        let ns = stripped as NSString
        let redirect = try! NSRegularExpression(pattern: #"(?:^|[^>&0-9])(>>?)\s*("[^"]+"|'[^']+'|[^\s;&|]+)"#)
        var created = Set<String>()
        // Find redirects on a copy whose quoted text is blanked (awk 'NR>1' is not a redirect), read targets from the original.
        let masked = maskQuotes(stripped)
        for m in redirect.matches(in: masked, range: NSRange(location: 0, length: (masked as NSString).length)) {
            let target = ns.substring(with: m.range(at: 2)).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if target == "/dev/null" { continue }
            guard newPlace(target, cwd: cwd) else { return false }
            created.insert(expand(target, cwd: cwd))
        }
        var dir = cwd
        for raw in CommandRisk.split(stripped) {
            var tokens = raw.filter { !$0.hasPrefix(">") && $0 != "<" }
            // Drop redirect targets glued as separate tokens after > (already checked above).
            if let i = raw.firstIndex(where: { $0 == ">" || $0 == ">>" }), i + 1 < raw.count { tokens.removeAll { $0 == raw[i + 1] } }
            // Loop scaffolding: `while IFS= read -r f; do <cmd>; done`, `for f in a b; do <cmd>; done`. The body is checked
            // like any other command; the header may only read.
            while let k = tokens.first, ["do", "then", "else", "{"].contains(k) { tokens.removeFirst() }
            if tokens.last == "}" { tokens.removeLast() }   // { printf …; cat; } > new.md
            // `count=$(…)` / `X=1 cmd`: the assignment itself writes nothing (the $( ) part is checked as its own command).
            while let k = tokens.first, k.range(of: #"^[A-Za-z_][A-Za-z0-9_]*=\S*$"#, options: .regularExpression) != nil { tokens.removeFirst() }
            guard let head = tokens.first else { continue }
            if head == "done" || head == "fi" { continue }
            if head == "while" || head == "until" {
                let rest = tokens.dropFirst().filter { !$0.hasPrefix("IFS=") }
                guard rest.first == "read" else { return false }
                continue
            }
            if head == "for" {
                guard tokens.count >= 3, tokens[2] == "in", !tokens.contains(where: { $0.contains("$(") || $0.contains("`") }) else { return false }
                continue
            }
            guard let cmd0 = tokens.first else { continue }
            let cmd = (cmd0 as NSString).lastPathComponent
            let args = Array(tokens.dropFirst())
            if CommandRisk.classifySimple(tokens) == .readOnly && !["python3", "python", "node", "bun", "echo", "printf"].contains(cmd) { continue }
            switch cmd {
            case "cd": dir = args.first.map { expand($0, cwd: dir) } ?? NSHomeDirectory()
            case "mkdir": guard args.filter({ !$0.hasPrefix("-") }).allSatisfy({ ownerPlace(expand($0, cwd: dir)) }) else { return false }
            case "touch": guard args.allSatisfy({ $0.hasPrefix("-") || newPlace($0, cwd: dir) }) else { return false }
            case "cat", "echo", "printf", "true", "date": continue   // output only goes to checked redirects
            case "open":
                // Showing a folder in Finder, a web page, or an app changes nothing; opening a file could run it, so it asks.
                var rest = args[...]
                if rest.first == "-a" || rest.first == "-R" { rest = rest.dropFirst(rest.first == "-a" ? 2 : 1) ; if rest.isEmpty { continue } }
                for a in rest where !a.hasPrefix("-") {
                    if a.hasPrefix("https://") || a.hasPrefix("http://") { continue }
                    var isDir: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: expand(a, cwd: dir), isDirectory: &isDir), isDir.boolValue,
                          !a.hasSuffix(".app") else { return false }
                }
            case "awk", "gawk":
                // Read-only unless the program runs commands or writes files itself.
                guard let prog = args.first(where: { !$0.hasPrefix("-") }),
                      prog.range(of: #"system\s*\(|\|\s*getline|print[^;}]*>|printf[^;}]*>|close\s*\("#, options: .regularExpression) == nil
                else { return false }
            case "tee": guard args.filter({ !$0.hasPrefix("-") }).allSatisfy({ newPlace($0, cwd: dir) || created.contains(expand($0, cwd: dir)) }) else { return false }
            case "cp":
                let flags = args.filter { $0.hasPrefix("-") }, paths = args.filter { !$0.hasPrefix("-") && $0 != "{}" }
                if flags.contains(where: { $0.contains("f") }) { return false }
                guard let dest = paths.last else { return false }
                // Sources from a variable ($f in a loop) aren't known: only a no-overwrite copy is safe.
                if paths.contains(where: { $0.contains("$") }), !flags.contains(where: { $0.contains("n") }) { return false }
                let d = expand(dest, cwd: dir)
                guard ownerPlace(d) else { return false }
                if flags.contains(where: { $0.contains("n") }) { continue }
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: d, isDirectory: &isDir) {
                    guard isDir.boolValue else { return false }
                    // Copying into a folder: literal sources must not collide; computed sources ({} from find) aren't known.
                    for src in paths.dropLast() where FileManager.default.fileExists(atPath: (d as NSString).appendingPathComponent((src as NSString).lastPathComponent)) { return false }
                    if raw.contains("{}") && !flags.contains(where: { $0.contains("n") }) {
                        // find … -exec cp {} dir: only when the folder is empty, so nothing can be overwritten.
                        guard ((try? FileManager.default.contentsOfDirectory(atPath: d)) ?? []).isEmpty else { return false }
                    }
                }
            case "osascript":
                // osascript -e '…' -e '…': the same rules as script.run (harmless apps, new TextEdit documents).
                var code: [String] = []
                var i = 0
                while i < args.count { if args[i] == "-e", i + 1 < args.count { code.append(args[i + 1]); i += 2 } else { i += 1 } }
                guard !code.isEmpty, code.count * 2 == args.count else { return false }
                guard ScriptRisk.harmlessOnly(code.joined(separator: "\n")) else { return false }
            case "zip":
                // zip [-rq…] new.zip src…: only the archive is written, and it must be new.
                guard let archive = args.first(where: { !$0.hasPrefix("-") }), newPlace(archive, cwd: dir),
                      !args.contains(where: { ["-m", "-d", "-u", "-f", "-FS"].contains($0) }) else { return false }
            case "ditto":
                // ditto -c -k [--keepParent] src new.zip makes an archive; plain ditto copies over files, so it asks.
                let paths = args.filter { !$0.hasPrefix("-") }
                guard args.contains(where: { $0 == "-c" || ($0.hasPrefix("-") && !$0.hasPrefix("--") && $0.contains("c")) }),
                      let dest = paths.last, paths.count >= 2, newPlace(dest, cwd: dir) else { return false }
            case "tar":
                // tar -czf new.tar.gz src: create mode only, archive must be new.
                guard let mode = args.first, mode.contains("c"), !mode.contains("x"), mode.contains("f"),
                      args.count >= 3, newPlace(args[1], cwd: dir) else { return false }
            case "python3", "python", "node", "bun":
                if let i = args.firstIndex(of: "-c") ?? args.firstIndex(of: "-e") {
                    guard i + 1 < args.count, safeScript(args[i + 1]) else { return false }
                } else if let file = args.first(where: { !$0.hasPrefix("-") }) {
                    let abs = expand(file, cwd: dir)
                    if let code = try? String(contentsOfFile: abs, encoding: .utf8) { guard ownerPlace(abs), safeScript(code) else { return false } }
                    else { guard bodies.contains(where: safeScript), created.contains(abs) || !bodies.isEmpty else { return false } }
                } else {
                    guard !bodies.isEmpty, bodies.allSatisfy(safeScript) else { return false }   // python3 <<'PY' … PY
                }
            case "find":
                // find … -exec <cmd> … ;  — the exec'd command must itself be read-only or a no-overwrite copy.
                if args.contains(where: { ["-delete", "-ok", "-okdir"].contains($0) }) { return false }
                guard let e = args.firstIndex(where: { ["-exec", "-execdir"].contains($0) }), e + 1 < args.count else { continue }
                let sub = Array(args[(e + 1)...].prefix { $0 != ";" && $0 != "+" })
                if CommandRisk.classifySimple(sub) == .readOnly { continue }
                guard sub.first == "cp", let dest = sub.last, dest != "{}", ownerPlace(expand(dest, cwd: dir)) else { return false }
                if !sub.contains(where: { $0.hasPrefix("-") && $0.contains("n") }) {
                    let d = expand(dest, cwd: dir)
                    guard ((try? FileManager.default.contentsOfDirectory(atPath: d)) ?? []).isEmpty else { return false }
                }
            case "xargs":
                let sub = Array(args.drop { $0.hasPrefix("-") || Int($0) != nil })
                if CommandRisk.classifySimple(sub) == .readOnly { continue }
                guard sub.first == "cp", let dest = sub.last, ownerPlace(expand(dest, cwd: dir)) else { return false }
                if !sub.contains(where: { $0.hasPrefix("-") && $0.contains("n") }) {
                    guard ((try? FileManager.default.contentsOfDirectory(atPath: expand(dest, cwd: dir))) ?? []).isEmpty else { return false }
                }
            default:
                return false
            }
        }
        return true
    }
}
