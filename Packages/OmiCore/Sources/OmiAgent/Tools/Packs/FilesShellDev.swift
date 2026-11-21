import AppKit
import Foundation
import OmiComputer
import OmiFoundation
import OmiLLM
import OmiResolve
import OmiTools
import Synchronization

/// Files (Step 16.4). `files.find` is core.
enum FilesPack {
    static let all: [ToolDefinition] = [find, move, trash, createFolder, rename, open, reveal]

    static let home = FileManager.default.homeDirectoryForCurrentUser.path

    static func outsideHome(_ path: String) -> Bool {
        let p = (path as NSString).expandingTildeInPath
        return !(p == home || p.hasPrefix(home + "/"))
    }

    static let find = ToolDefinition(
        name: "files.find",
        description: "Find files with Spotlight by name or content, optionally by kind and date. Every word must match, so use "
            + "one or two distinctive words ('invoice', 'resume'); if nothing comes back, retry with fewer words before giving up.",
        schema: .object([
            .init("query", .string(description: "Words in the file name or content")),
            .init("kind", .string(enumValues: ["pdf", "image", "document", "folder", "app", "video", "audio"]), required: false),
            .init("modified_after", .string(description: "ISO date, e.g. 2026-11-19"), required: false),
        ]),
        risk: .safe, timeout: .seconds(5), pack: .core, outputClass: .c2
    ) { args, _ in
        let query = try ToolKit.required(args, "query")
        let after = ToolKit.date(args.string("modified_after"))
        let (found, complete) = await FileTools.findDetailed(query: query, kind: args.string("kind"), after: after, limit: 15)
        let data = BridgeJSON.array(found.map { f -> BridgeJSON in
            ["name": .string(f.name), "path": .string(f.path), "last_used": ToolKit.iso(f.lastUsed)]
        })
        if found.isEmpty, !complete { return .ok("Spotlight didn't finish searching in time, so I can't say it isn't there.", data: data, verified: false) }
        return .ok(found.isEmpty ? "No files found." : "Found \(found.count) file\(found.count == 1 ? "" : "s").", data: data)
    }

    static let move = ToolDefinition(
        name: "files.move", description: "Move files or folders into a folder (created if needed). Undo moves them back.",
        schema: .object([
            .init("paths", .array(items: .string(), minItems: 1)), .init("to_folder", .string(description: "Absolute path")),
        ]),
        risk: .reversible, timeout: .seconds(30), pack: .files,
        dynamicRisk: { args in
            let paths = args.strings("paths")
            if paths.count > 5 { return DynamicRisk(.risky, reason: "Moves \(paths.count) files") }
            if (paths + [args.string("to_folder") ?? ""]).contains(where: { !$0.isEmpty && outsideHome($0) }) {
                return DynamicRisk(.risky, reason: "Outside your home folder")
            }
            return nil
        },
        preview: { args in
            let n = args.strings("paths").count
            return PreviewText(
                title: "Move \(n) file\(n == 1 ? "" : "s")", spoken: "Move \(n == 1 ? "it" : "these \(n) files")?",
                spokenHinglish: "मूव कर दूँ?")
        }
    ) { args, _ in
        let paths = args.strings("paths").map { ($0 as NSString).expandingTildeInPath }
        let folder = (try ToolKit.required(args, "to_folder") as NSString).expandingTildeInPath
        return FileTools.move(paths, to: folder)
    }

    /// "here" means the front Finder folder only when Finder is the app in front.
    static func finderFolderIfFront() async -> String? {
        guard AppTargeting.frontmost()?.bundleID == "com.apple.finder" else { return nil }
        return await FileTools.frontFinderFolder()
    }

    /// A path argument: absolute or ~ path, or a project name ("omi").
    static func path(_ args: ToolArguments, _ key: String, _ ctx: ToolContext) async throws -> String {
        let raw = try ToolKit.required(args, key)
        return await ProjectDiscovery.directory(raw, ctx) ?? (raw as NSString).expandingTildeInPath
    }

    static let createFolder = ToolDefinition(
        name: "files.create_folder",
        description: "Create a new folder (no screen needed). location: 'desktop', 'documents', 'downloads', a path, or 'here' "
            + "(the folder open in Finder); default: the Finder folder in front, else the Desktop. Undo moves it to the Trash.",
        schema: .object([
            .init("name", .string(description: "Folder name as the owner said it, e.g. 'Invoices 2026'")),
            .init("location", .string(description: "Where: 'desktop', 'documents', 'downloads', 'here', or a path"), required: false),
        ]),
        risk: .reversible, timeout: .seconds(10), pack: .files,
        dynamicRisk: { args in
            let loc = args.string("location") ?? ""
            return loc.hasPrefix("/") && outsideHome(loc) ? DynamicRisk(.risky, reason: "Outside your home folder") : nil
        },
        preview: { args in
            PreviewText(title: "Create folder \(args.string("name") ?? "")", spoken: "Create this folder?", spokenHinglish: "फ़ोल्डर बना दूँ?")
        }
    ) { args, _ in
        guard let name = FileTools.sanitizeName(try ToolKit.required(args, "name")) else { return .fail("That name can't be used for a folder.") }
        let location = args.string("location")
        let finder = await finderFolderIfFront()
        guard let parent = FileTools.resolveFolder(location, home: home, finderFolder: finder) else {
            return .fail("I don't know where \(location ?? "that") is. Desktop, Documents, Downloads, or a path?")
        }
        return FileTools.createFolder((parent as NSString).appendingPathComponent(name))
    }

    static let rename = ToolDefinition(
        name: "files.rename",
        description: "Rename a file or folder (find it with files.find first). Keeps the extension if the new name has none. Undo renames it back.",
        schema: .object([
            .init("path", .string(description: "Absolute path of the file or folder")),
            .init("new_name", .string(description: "Just the new name, not a path")),
        ]),
        risk: .reversible, timeout: .seconds(10), pack: .files,
        dynamicRisk: { args in
            (args.string("path")).map { outsideHome($0) ? DynamicRisk(.risky, reason: "Outside your home folder") : nil } ?? nil
        },
        preview: { args in
            PreviewText(title: "Rename to \(args.string("new_name") ?? "")", spoken: "Rename it?", spokenHinglish: "नाम बदल दूँ?")
        }
    ) { args, ctx in
        FileTools.rename(try await path(args, "path", ctx), to: try ToolKit.required(args, "new_name"))
    }

    static let open = ToolDefinition(
        name: "files.open",
        description: "Open a file or folder with its default app, or with a named app (find it with files.find first).",
        schema: .object([
            .init("path", .string(description: "Absolute path, or a project name")),
            .init("app", .string(description: "App to open it with, if not the default"), required: false),
        ]),
        risk: .safe, timeout: .seconds(10), pack: .files, sideEffects: true
    ) { args, ctx in
        let target = try await path(args, "path", ctx)
        var appURL: URL?
        if let appName = args.string("app") {
            switch await ToolKit.bundleID(for: appName, ctx) {
            case .failure(let f): return f.result
            case .success(let app): appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.id)
            }
        }
        return await FileTools.open(target, appURL: appURL)
    }

    static let reveal = ToolDefinition(
        name: "files.reveal", description: "Show a file or folder in Finder (selected in its folder).",
        schema: .object([.init("path", .string(description: "Absolute path, or a project name"))]),
        risk: .safe, timeout: .seconds(10), pack: .files, sideEffects: true
    ) { args, ctx in
        await FileTools.reveal(try await path(args, "path", ctx))
    }

    static let trash = ToolDefinition(
        name: "files.trash", description: "Move files or folders to the Trash (asks first; can be put back).",
        schema: .object([.init("paths", .array(items: .string(), minItems: 1))]), risk: .risky, timeout: .seconds(30),
        pack: .files,
        dynamicRisk: { args in
            let n = args.strings("paths").count
            return n > 5 ? DynamicRisk(.critical, reason: "Deletes \(n) files") : nil
        },
        preview: { args in
            let n = args.strings("paths").count
            return PreviewText(
                title: "Move \(n) item\(n == 1 ? "" : "s") to Trash", spoken: "Move \(n == 1 ? "it" : "these \(n)") to the Trash?",
                spokenHinglish: "ट्रैश में डाल दूँ?")
        }
    ) { args, _ in
        FileTools.trash(args.strings("paths").map { ($0 as NSString).expandingTildeInPath })
    }
}

/// `shell.run` (Step 17.2): risk comes from the command classifier.
enum ShellPack {
    static let all: [ToolDefinition] = [run]

    static func risk(for command: String) -> DynamicRisk? {
        switch CommandRisk.classify(command) {
        case .readOnly: return nil
        case .write: return DynamicRisk(.risky, reason: "Changes files or settings")
        case .critical: return DynamicRisk(.critical, reason: "Needs admin rights or rewrites history")
        case .refused: return .refuse(OmiError.Code.shellRefused.userMessage())
        }
    }

    static let run = ToolDefinition(
        name: "shell.run", description: "Run a terminal command (zsh, the owner's PATH). Use for terminal work: git status, commit, "
            + "push, tests, ports, disk space, versions, processes. About a project: pass its name as cwd. Read-only commands run "
            + "directly; anything that changes things (push, force push, rm, kill) asks first, so call it directly when asked "
            + "instead of refusing.",
        schema: .object([
            .init("command", .string()),
            .init("cwd", .string(description: "Working directory: an absolute path or one of the owner's project names, e.g. 'voicely-omi'"),
                  required: false),
            .init("timeout_seconds", .integer(minimum: 1, maximum: 600), required: false),
        ]),
        risk: .safe, timeout: .seconds(620), pack: .shell, sideEffects: true, outputClass: .c1, untrustedOutput: true,
        dynamicRisk: { args in args.string("command").flatMap(risk(for:)) },
        preview: { args in
            PreviewText(title: "Run command", spoken: "Run this command?", spokenHinglish: "यह कमांड चला दूँ?",
                        editableField: "command")
        }
    ) { args, ctx in
        let command = try ToolKit.required(args, "command")
        if CommandRisk.classify(command) == .refused { return .fail(OmiError.Code.shellRefused.userMessage()) }
        let seconds = args.int("timeout_seconds") ?? 60
        let cwd = await ProjectDiscovery.directory(args.string("cwd"), ctx)
        let out = await ctx.services.shell.run(command, cwd: cwd, timeout: .seconds(seconds))
        let data: BridgeJSON = [
            "exit_code": .number(Double(out.exitCode)), "stdout": .string(String(out.stdout.suffix(4_000))),
            "stderr": .string(String(out.stderr.suffix(1_000))), "timed_out": .bool(out.timedOut),
        ]
        if out.timedOut { return ToolResult.result(ok: false, summary: OmiError.Code.shellTimeout.userMessage(), data: data,
                                            verification: .failed("timed out"), undo: nil) }
        if out.exitCode == 0 { return .ok("Exit code 0.", data: data) }
        return ToolResult.result(ok: false, summary: "Exit code \(out.exitCode).", data: data,
                          verification: .failed("exit \(out.exitCode)"), undo: nil)
    }
}

/// Claude Code hand-off (Step 17.6).
/// The owner's code projects: folders with a repo or package manifest under the usual roots (Desktop, Developer, …).
public enum ProjectDiscovery {
    static let roots = ["Desktop", "Developer", "Projects", "projects", "code", "Code", "src", "dev", "repos", "GitHub",
                        "Documents/GitHub", "Documents/Projects"]
    static let markers = [".git", "Package.swift", "package.json", "pyproject.toml", "Cargo.toml", "go.mod"]

    public static func scan(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [ProjectCandidate] {
        let fm = FileManager.default
        var out: [ProjectCandidate] = []
        for root in roots {
            let dir = home.appendingPathComponent(root)
            let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
            for item in items where (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                if markers.contains(where: { fm.fileExists(atPath: item.appendingPathComponent($0).path) }) {
                    out.append(ProjectCandidate(id: item.path, name: item.lastPathComponent, path: item.path))
                }
            }
        }
        return out
    }

    private static let cache = Mutex<(at: Date, resolver: ProjectResolver)?>(nil)

    /// Scanned lazily on first use, rescanned after 10 minutes (the default `ToolServices.projects`).
    public static let cached: @Sendable () async -> ProjectResolver? = {
        if let hit = cache.withLock({ $0 }), Date().timeIntervalSince(hit.at) < 600 { return hit.resolver }
        let resolver = ProjectResolver(projects: scan())
        cache.withLock { $0 = (Date(), resolver) }
        return resolver
    }

    /// An absolute path stays; a project name ("omi", "nument backend") becomes its folder.
    static func directory(_ raw: String?, _ ctx: ToolContext) async -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        let expanded = (raw as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return expanded }
        if let resolver = await ctx.services.projects?(), case .pick(let s) = resolver.resolve(raw) { return s.candidate.path }
        return raw
    }
}

enum DevPack {
    static let all: [ToolDefinition] = [claudeCode]

    static let claudeCode = ToolDefinition(
        name: "dev.claude_code",
        description: "Hand a coding task (change, fix, add, refactor code) in one of the owner's projects, known by name ('omi', "
            + "'nument backend'), to Claude Code (edits files; never commits).",
        schema: .object([
            .init("project", .string(description: "Project name as the owner said it, or an absolute path")),
            .init("task", .string(description: "What to change, in the owner's words plus any context")),
        ]),
        risk: .risky, timeout: .seconds(1_800), pack: .dev, outputClass: .c1, untrustedOutput: true,
        preview: { args in
            PreviewText(
                title: "Claude Code in \(args.string("project") ?? "project")",
                spoken: "Hand this to Claude Code in \(args.string("project") ?? "the project")?",
                spokenHinglish: "क्लॉड कोड को दे दूँ?", editableField: "task")
        }
    ) { args, ctx in
        let project = try ToolKit.required(args, "project")
        let task = try ToolKit.required(args, "task")
        var path: String?
        let expanded = (project as NSString).expandingTildeInPath
        if expanded.hasPrefix("/"), FileManager.default.fileExists(atPath: expanded) {
            path = expanded
        } else if let resolver = await ctx.services.projects?() {
            switch resolver.resolve(project) {
            case .pick(let s): path = s.candidate.path
            case .ask(let choices, let question):
                return .fail(question, data: .array(choices.map { .string($0.candidate.name) }))
            case .notFound(let message): return .fail(message)
            }
        }
        guard let path else { return .fail("I don't know where \(project) is. Which folder?") }
        guard let runner = ctx.services.claudeCode else { return .fail(OmiError.Code.claudeCodeNotReady.userMessage()) }
        let branchOut = await ctx.services.shell.run("git rev-parse --abbrev-ref HEAD", cwd: path, timeout: .seconds(5))
        let branch = branchOut.exitCode == 0 ? branchOut.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : "unknown"
        let values = ["owner_name": ctx.ownerName, "request": task, "path": path, "branch": branch, "context": "none given"]
        let prompt = (try? ctx.prompts?.render(.claudeTask, values))
            ?? "Task: \(task)\nRepository: \(path)\nMake the smallest change. Do not commit or push."
        var steps: [String] = []
        for try await event in runner.run(prompt: prompt, directory: path) {
            switch event {
            case .step(let s):
                steps.append(s)
                ctx.progress(s)
            case .finished(let summary, let isError, let cost, _):
                let data: BridgeJSON = [
                    "summary": .string(String(summary.suffix(2_000))), "steps": .array(steps.suffix(20).map { .string($0) }),
                    "cost_usd": cost.map { .number($0) } ?? .null, "branch": .string(branch),
                ]
                return isError
                    ? ToolResult.result(ok: false, summary: "Claude Code stopped with an error.", data: data,
                                 verification: .failed("claude error"), undo: nil)
                    : .ok("Claude Code finished.", data: data, verified: false)
            case .started, .text: continue
            }
        }
        return ToolResult.result(ok: false, summary: "Claude Code ended without a result.", data: .null,
                          verification: .failed("no result"), undo: nil)
    }
}

/// Runs `claude -p … --output-format stream-json` in the project folder and streams parsed events.
public struct ProcessClaudeCodeRunner: ClaudeCodeRunner {
    let executable: String?

    public init(executable: String? = nil) {
        self.executable = executable
    }

    final class ProcessBox: @unchecked Sendable {
        let process = Process()
    }

    final class LineBuffer: Sendable {
        private let pending = Mutex(Data())
        func append(_ data: Data) -> [String] {
            pending.withLock { buf in
                buf.append(data)
                var lines: [String] = []
                while let nl = buf.firstIndex(of: 0x0A) {
                    lines.append(String(decoding: buf[buf.startIndex..<nl], as: UTF8.self))
                    buf.removeSubrange(buf.startIndex...nl)
                }
                return lines
            }
        }
        func flush() -> [String] {
            pending.withLock { buf in
                defer { buf.removeAll() }
                return buf.isEmpty ? [] : [String(decoding: buf, as: UTF8.self)]
            }
        }
    }

    static func locate(_ env: [String: String]) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let dirs = (env["PATH"] ?? "").split(separator: ":").map(String.init)
            + ["\(home)/.local/bin", "\(home)/.claude/local", "/opt/homebrew/bin", "/usr/local/bin"]
        return dirs.map { ($0 as NSString).appendingPathComponent("claude") }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public func run(prompt: String, directory: String) -> AsyncThrowingStream<ClaudeCodeEvent, any Error> {
        let executable = executable
        return AsyncThrowingStream { continuation in
            let env = LoginEnvironment.shared.value
            guard let exe = executable ?? Self.locate(env) else {
                continuation.finish(throwing: ToolError.notFound("claude"))
                return
            }
            let box = ProcessBox()
            let p = box.process
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = ClaudeCodeStream.arguments(task: prompt)
            p.currentDirectoryURL = URL(fileURLWithPath: directory)
            p.environment = env
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            p.standardInput = FileHandle.nullDevice
            let lines = LineBuffer()
            out.fileHandleForReading.readabilityHandler = { handle in
                for line in lines.append(handle.availableData) {
                    for event in ClaudeCodeStream.parse(line) { continuation.yield(event) }
                }
            }
            p.terminationHandler = { _ in
                out.fileHandleForReading.readabilityHandler = nil
                let rest = out.fileHandleForReading.readDataToEndOfFile()
                for line in lines.append(rest) + lines.flush() {
                    for event in ClaudeCodeStream.parse(line) { continuation.yield(event) }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                if box.process.isRunning { box.process.terminate() }
            }
            do {
                try p.run()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }
}
