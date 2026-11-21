import AppKit
import Foundation
import OmiFoundation

/// Hands a coding task to Claude Code, Codex or OpenCode running interactively in a visible Terminal window, so the
/// owner watches and steers it (no hidden harness). The pure parts (engine choice, binary lookup, quoting, the shell
/// command and the AppleScript) are unit-tested.
public enum CodingCommands {
    /// Binary name on disk.
    public static func binary(_ engine: CodingEngine) -> String {
        switch engine {
        case .claude: "claude"
        case .codex: "codex"
        case .opencode: "opencode"
        }
    }

    /// Where each CLI usually lives, best first: its own installer's folder, then PATH, then Homebrew.
    public static func candidates(_ engine: CodingEngine, home: String, path: String) -> [String] {
        let name = binary(engine)
        var dirs: [String] = []
        switch engine {
        case .claude: dirs += ["\(home)/.local/bin", "\(home)/.claude/local"]
        case .codex: dirs += ["\(home)/.local/bin", "\(home)/.codex/bin"]
        case .opencode: dirs += ["\(home)/.opencode/bin", "\(home)/.local/bin"]
        }
        dirs += path.split(separator: ":").map(String.init)
        dirs += ["/opt/homebrew/bin", "/usr/local/bin"]
        var seen = Set<String>()
        return dirs.filter { !$0.isEmpty && seen.insert($0).inserted }.map { ($0 as NSString).appendingPathComponent(name) }
    }

    public static func locate(_ engine: CodingEngine, home: String = FileManager.default.homeDirectoryForCurrentUser.path,
                              path: String = ProcessInfo.processInfo.environment["PATH"] ?? "",
                              isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> String? {
        candidates(engine, home: home, path: path).first(where: isExecutable)
    }

    /// An engine named in the request ("ask Codex…", "use OpenCode", "cloud code" as heard). nil = none named.
    public static func engine(mentionedIn text: String) -> CodingEngine? {
        let lower = " " + text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ") + " "
        if lower.contains(" codex ") || lower.contains(" code x ") { return .codex }
        if lower.contains(" opencode ") || lower.contains(" open code ") { return .opencode }
        if lower.contains(" claude ") || lower.contains(" cloud code ") || lower.contains(" clod code ") || lower.contains(" claud ") { return .claude }
        return nil
    }

    /// Explicit argument → a name in the request → the Settings default.
    public static func choose(argument: String?, request: String?, setting: CodingEngine) -> CodingEngine {
        if let a = argument?.lowercased(), let e = CodingEngine(rawValue: a) ?? engine(mentionedIn: a) { return e }
        if let r = request, let e = engine(mentionedIn: r) { return e }
        return setting
    }

    /// POSIX single-quoting: `it's` → `'it'\''s'`.
    public static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The prompt on one line (a newline would be typed into Terminal as Enter).
    public static func oneLine(_ s: String) -> String {
        s.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// `cd <dir> && <cli> <prompt>`: each CLI starts its interactive session with the prompt as the first message
    /// (`claude "…"`, `codex "…"`, `opencode --prompt "…"`, per their `--help`).
    public static func command(engine: CodingEngine, executable: String, directory: String, prompt: String) -> String {
        let p = shellQuote(oneLine(prompt))
        let run = switch engine {
        case .claude, .codex: "\(shellQuote(executable)) \(p)"
        case .opencode: "\(shellQuote(executable)) --prompt \(p)"
        }
        return "cd \(shellQuote(directory)) && \(run)"
    }

    /// AppleScript that opens a new Terminal window running `command` and brings Terminal forward.
    public static func appleScript(for command: String) -> String {
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return """
            tell application "Terminal"
                activate
                set t to do script "\(escaped)"
                return "ok"
            end tell
            """
    }
}

/// Starts a coding agent somewhere the owner can see it.
public protocol CodingHandoff: Sendable {
    func launch(engine: CodingEngine, directory: String, prompt: String) async -> ToolResult
}

/// The real hand-off: Terminal via AppleScript (Automation permission for Terminal).
public struct TerminalCodingHandoff: CodingHandoff {
    public init() {}

    public func launch(engine: CodingEngine, directory: String, prompt: String) async -> ToolResult {
        guard let exe = CodingCommands.locate(engine) else {
            return .fail("\(engine.displayName) isn't installed on this Mac (no `\(CodingCommands.binary(engine))` found).")
        }
        guard FileTools.isDirectory(directory) else { return .fail("The folder \((directory as NSString).abbreviatingWithTildeInPath) doesn't exist.") }
        let command = CodingCommands.command(engine: engine, executable: exe, directory: directory, prompt: prompt)
        switch await AppleScriptRunner.shared.run(CodingCommands.appleScript(for: command)) {
        case .success:
            return .ok("Handed to \(engine.displayName) in Terminal, in \((directory as NSString).lastPathComponent).",
                       data: ["engine": .string(engine.rawValue), "directory": .string(directory)], verified: false)
        case .failure(let e): return .fail("Couldn't open Terminal: \(e.localizedDescription)")
        }
    }
}
