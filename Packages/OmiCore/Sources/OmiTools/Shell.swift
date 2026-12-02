import Darwin
import Foundation
import OmiBridge
import OmiFoundation

// MARK: - Command risk (Step 17.2)

public enum CommandClass: Int, Sendable, Comparable {
    case readOnly = 0, write, critical, refused
    public static func < (a: CommandClass, b: CommandClass) -> Bool { a.rawValue < b.rawValue }
    public var risk: RiskLevel? {
        switch self { case .readOnly: .safe; case .write: .risky; case .critical: .critical; case .refused: nil }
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
    public static func classify(_ line: String) -> CommandClass {
        let lower = line.lowercased()
        // Hard refusals first (match on the raw text).
        let refusePatterns = [#"rm\s+(-[a-z]*r[a-z]*f|-[a-z]*f[a-z]*r)[a-z]*\s+(/|~|\$home)(\s|/?$)"#, #":\(\)\s*\{\s*:\|:&\s*\}"#,
                              #"\bmkfs\b"#, #"\bdd\b[^\n]*\bof=/dev/"#, #"chmod\s+-r\s+777\s+/(\s|$)"#,
                              #"(curl|wget)[^|]*\|\s*(sudo\s+)?(sh|bash|zsh)\b"#]
        for p in refusePatterns where lower.range(of: p, options: .regularExpression) != nil { return .refused }

        var worst = CommandClass.readOnly
        for part in split(line) {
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
        if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: (cwd as NSString).expandingTildeInPath) }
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
        for verb in appleScriptWrites where lower.range(of: #"\b"# + NSRegularExpression.escapedPattern(for: verb) + #"\b"#, options: .regularExpression) != nil {
            return .write
        }
        // `set x to …` / `set the x to …` only names a local value; any other `set` (a property, volume) changes something.
        let withoutLocals = lower.replacingOccurrences(of: #"\bset\s+(the\s+)?[a-z_][a-z0-9_]*\s+to\b"#, with: "", options: .regularExpression)
        if withoutLocals.range(of: #"\bset\b"#, options: .regularExpression) != nil { return .write }
        return .readOnly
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
