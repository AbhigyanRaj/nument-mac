import AppKit
import Foundation
import OmiComputer
import OmiFoundation
import OmiLLM
import OmiResolve
import OmiTools

/// Files (Step 16.4). `files.find` is core.
enum FilesPack {
    static let all: [ToolDefinition] = [find, read, move, trash, createFolder, rename, open, reveal]

    static let home = FileManager.default.homeDirectoryForCurrentUser.path

    static let fileExtensions: Set<String> = ["txt", "md", "py", "js", "ts", "html", "css", "json", "csv", "swift", "sh", "rtf", "yaml", "yml"]

    static func outsideHome(_ path: String) -> Bool {
        // APFS is case-insensitive: "/Users/Abhigyan" is the same home as "/Users/abhigyan".
        let p = (path as NSString).expandingTildeInPath.lowercased(), h = home.lowercased()
        return !(p == h || p.hasPrefix(h + "/"))
    }

    static let find = ToolDefinition(
        name: "files.find",
        description: "Find files with Spotlight by name or content, optionally by kind and date. Every word must match, so use "
            + "one or two distinctive words ('invoice', 'resume'); if nothing comes back, retry with fewer words before giving up. "
            + "Ranked by last use unless sort is 'newest'. For largest or counts use shell.run (du, find).",
        schema: .object([
            .init("query", .string(description: "Words in the file name or content")),
            .init("kind", .string(enumValues: ["pdf", "image", "document", "folder", "app", "video", "audio"]), required: false),
            .init("modified_after", .string(description: "ISO date, e.g. 2026-11-19"), required: false),
            .init("sort", .string(description: "'newest' for newest / latest / most recent files (by modified date); default: last used",
                                  enumValues: ["newest", "last_used"]), required: false),
        ]),
        risk: .safe, timeout: .seconds(5), pack: .core, outputClass: .c2
    ) { args, _ in
        let query = try ToolKit.required(args, "query")
        let after = ToolKit.date(args.string("modified_after"))
        var (found, complete) = await FileTools.findDetailed(query: query, kind: args.string("kind"), after: after, limit: 40)
        func modified(_ path: String) -> Date? { (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date }
        // "Newest / latest / most recent" is about when the file changed or arrived, not when it was last opened.
        if args.string("sort") == "newest" {
            found.sort { (modified($0.path) ?? .distantPast) > (modified($1.path) ?? .distantPast) }
        }
        found = Array(found.prefix(15))
        let data = BridgeJSON.array(found.map { f -> BridgeJSON in
            ["name": .string(f.name), "path": .string(f.path), "last_used": ToolKit.iso(f.lastUsed), "modified": ToolKit.iso(modified(f.path))]
        })
        if found.isEmpty, !complete { return .ok("Spotlight didn't finish searching in time, so I can't say it isn't there.", data: data, verified: false) }
        return .ok(found.isEmpty ? "No files found." : "Found \(found.count) file\(found.count == 1 ? "" : "s").", data: data)
    }

    static let read = ToolDefinition(
        name: "files.read",
        description: "Read the text inside a file (PDF, Word, text, code, CSV; the first 6,000 characters) to answer from it: "
            + "an invoice's amount, what a resume or report says. Get the path from files.find first.",
        schema: .object([.init("path", .string(description: "Absolute path"))]),
        risk: .safe, timeout: .seconds(10), pack: .core, outputClass: .c2, untrustedOutput: true
    ) { args, _ in
        let path = try ToolKit.required(args, "path")
        let name = (path as NSString).lastPathComponent
        switch FileText.read(path: path) {
        case .success(let t):
            let head = "\(name)" + (t.pages.map { ", \($0) page\($0 == 1 ? "" : "s")" } ?? "") + (t.truncated ? " (first part)" : "") + ":\n"
            return .ok(head + t.text, data: ["path": .string(path), "truncated": .bool(t.truncated)])
        case .failure(.notFound): return .fail("I couldn't find \(name).")
        case .failure(.folder): return .fail("\(name) is a folder. Use files.find inside it.")
        case .failure(.privateFile): return .fail("I don't read keys or credential files.")
        case .failure(.binary): return .fail("\(name) has no text I can read (it's an image, media or app file).")
        case .failure(.empty): return .fail("\(name) has no readable text (it may be a scan).")
        }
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
            + "(the folder open in Finder); default: the Finder folder in front, else the Desktop. Undo moves it to the Trash. "
            + "Folders only: for a new file (todo.txt, notes.md) use shell.run with cat > path <<'EOF' (no card).",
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
        if let ext = name.split(separator: ".").last, name.contains("."), Self.fileExtensions.contains(ext.lowercased()) {
            return .fail("\(name) looks like a file, not a folder. Create it with shell.run: cat > path <<'EOF' ... EOF.")
        }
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
        // Finder is the default for folders (and resolving it by name can come back ambiguous).
        if let appName = args.string("app"), appName.lowercased() != "finder" {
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
    static let all: [ToolDefinition] = [run, script, githubRepos, githubCommits, editorOpen]

    static let editorOpen = ToolDefinition(
        name: "editor.open",
        description: "Open a project folder or code file in a code editor (Cursor, VS Code, Zed, Xcode), at a line if given. "
            + "Default editor: the first installed.",
        schema: .object([
            .init("path", .string(description: "Absolute path, or a project name")),
            .init("line", .integer(minimum: 1), required: false),
            .init("editor", .string(description: "cursor, vs code, zed or xcode"), required: false),
        ]),
        risk: .safe, timeout: .seconds(12), pack: .shell, sideEffects: true
    ) { args, ctx in
        await EditorTools.open(path: try await FilesPack.path(args, "path", ctx), line: args.int("line"), editorName: args.string("editor"))
    }

    static func github(_ ctx: ToolContext) -> GitHubTools {
        let shell = ctx.services.shell
        return GitHubTools(shell: { cmd, cwd in let o = await shell.run(cmd, cwd: cwd, timeout: .seconds(15)); return (o.exitCode, o.stdout) }, localRepos: {
            ProjectDiscovery.scan().compactMap { p in GitRemote.origin(ofRepoAt: p.path).map { (p.path, $0) } }
        })
    }

    static let githubRepos = ToolDefinition(
        name: "github.repos",
        description: "The owner's GitHub repos (most recently pushed first, with local clones). For 'my GitHub', 'my repos', "
            + "or to find a project's exact repo name.",
        schema: .object([.init("owner", .string(description: "GitHub user or org; default: the owner"), required: false)]),
        risk: .safe, timeout: .seconds(20), pack: .shell
    ) { args, ctx in
        let gh = github(ctx)
        var who = args.string("owner")
        if who == nil { who = await gh.owner() }
        guard let owner = who else { return .fail("I don't know your GitHub username yet. Tell me once.") }
        let repos = await gh.repos(owner: owner)
        guard !repos.isEmpty else { return .fail("I couldn't list GitHub repos for \(owner).") }
        let items: [BridgeJSON] = repos.prefix(30).map { r in
            ["name": .string(r.fullName), "url": .string(r.url), "pushed": r.pushedAt.map { .string($0) } ?? .null,
             "local": r.localPath.map { .string($0) } ?? .null]
        }
        return .ok("\(repos.count) repos for \(owner).", data: ["repos": .array(items)])
    }

    static let githubCommits = ToolDefinition(
        name: "github.commits",
        description: "Commits of a GitHub repo, numbered newest first (from_start: oldest first). For 'last commits', 'the 7th "
            + "commit', 'what changed in X'. repo: a name like 'nument mac' or owner/name.",
        schema: .object([
            .init("repo", .string()),
            .init("count", .integer(minimum: 1, maximum: 100), required: false),
            .init("from_start", .boolean(description: "Number from the first commit instead of the newest"), required: false),
        ]),
        risk: .safe, timeout: .seconds(25), pack: .shell, untrustedOutput: true
    ) { args, ctx in
        let gh = github(ctx)
        let wanted = try ToolKit.required(args, "repo")
        var repo: GitHubTools.Repo?
        if wanted.contains("/") { repo = GitHubTools.Repo(fullName: wanted, localPath: gh.localGitHubRepos().first { $0.fullName.lowercased() == wanted.lowercased() }?.localPath) }
        if repo == nil { repo = GitHubTools.match(wanted, in: gh.localGitHubRepos()) }
        if repo == nil, let owner = await gh.owner() { repo = GitHubTools.match(wanted, in: await gh.repos(owner: owner)) }
        guard let repo else { return .fail("I couldn't find a repo called \(wanted).") }
        let fromStart = args.bool("from_start") ?? false
        guard let commits = await gh.commits(repo, count: args.int("count") ?? 10, fromStart: fromStart), !commits.isEmpty else {
            return .fail("I couldn't read the commits of \(repo.fullName). If it's private, sign in with gh auth login or open it in Chrome.")
        }
        let lines = commits.enumerated().map { "\($0.offset + 1). \($0.element.sha) \($0.element.date) \($0.element.author): \($0.element.message)" }
        let items: [BridgeJSON] = commits.map { c in ["sha": .string(c.sha), "message": .string(c.message), "author": .string(c.author), "date": .string(c.date)] }
        return .ok("\(repo.fullName), \(fromStart ? "oldest" : "newest") first:\n" + lines.joined(separator: "\n"),
                   data: ["repo": .string(repo.fullName), "url": .string(repo.url + "/commits"), "commits": .array(items)])
    }

    /// AppleScript / JXA: the fast native layer for Mac apps (Finder, Mail, Calendar, Notes, Music, Safari…).
    static let script = ToolDefinition(
        name: "script.run",
        description: "Run AppleScript (or JavaScript for Automation) to read or control a Mac app directly: Finder selection, "
            + "Mail messages, Notes, Calendar, Music, Safari tabs, app windows. Faster and more exact than clicking. Reads run "
            + "directly; scripts that change things ask first.",
        schema: .object([
            .init("code", .string(description: "The script. Return a value to read it back.")),
            .init("language", .string(enumValues: ["applescript", "javascript"]), required: false),
        ]),
        risk: .safe, timeout: .seconds(35), pack: .shell, sideEffects: true, outputClass: .c1, untrustedOutput: true,
        dynamicRisk: { args in
            guard let code = args.string("code") else { return nil }
            switch ScriptRisk.classify(code, javascript: args.string("language") == "javascript") {
            case .readOnly: return nil
            case .additive: return DynamicRisk(.reversible, reason: "Only types into a harmless app")
            case .write: return DynamicRisk(.risky, reason: "Changes something in an app")
            case .critical: return DynamicRisk(.critical, reason: "Asks for admin rights")
            case .refused: return .refuse(OmiError.Code.shellRefused.userMessage())
            }
        },
        preview: { _ in
            PreviewText(title: "Run script", spoken: "Run this script?", spokenHinglish: "यह स्क्रिप्ट चला दूँ?", editableField: "code")
        }
    ) { args, _ in
        let code = try ToolKit.required(args, "code")
        switch await ScriptRunner.run(code, javascript: args.string("language") == "javascript") {
        case .success(let out): return .ok(out.isEmpty ? "Done." : "Result.", data: ["output": .string(out)])
        case .failure(let message): return .fail(message)
        }
    }

    static func risk(for command: String, cwd: String? = nil) -> DynamicRisk? {
        switch CommandRisk.classify(command, cwd: cwd) {
        case .readOnly: return nil
        case .additive: return DynamicRisk(.reversible, reason: "Only creates new files")
        case .write: return DynamicRisk(.risky, reason: "Changes files or settings")
        case .critical: return DynamicRisk(.critical, reason: "Needs admin rights or rewrites history")
        case .refused: return .refuse(OmiError.Code.shellRefused.userMessage())
        }
    }

    static let run = ToolDefinition(
        name: "shell.run", description: "Run a terminal command (zsh, the owner's PATH). Use for terminal work: git status, commit, "
            + "push, tests, ports, disk space, versions, processes. About a project: pass its name as cwd. Read-only commands run "
            + "directly; anything that changes things (push, force push, rm, kill) asks first, so call it directly when asked "
            + "instead of refusing. Commands that only add things also run without asking: mkdir -p, new files (> newfile, "
            + "cat > new.py <<'EOF'), cp -n (never overwrites), and running a script you just wrote. Prefer these simple forms "
            + "(e.g. ls -t ~/Desktop/Screenshot* | head -3 | xargs -I{} cp -n {} ~/dest/) over loops, which always ask. "
            + "A python/node script that opens files for writing asks; have it print and redirect instead: python3 - <<'PY' > ~/new.csv.",
        schema: .object([
            .init("command", .string()),
            .init("cwd", .string(description: "Working directory: an absolute path or one of the owner's project names, e.g. 'voicely-omi'"),
                  required: false),
            .init("timeout_seconds", .integer(minimum: 1, maximum: 600), required: false),
        ]),
        risk: .safe, timeout: .seconds(620), pack: .shell, sideEffects: true, outputClass: .c1, untrustedOutput: true,
        dynamicRisk: { args in args.string("command").flatMap { risk(for: $0, cwd: args.string("cwd")) } },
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

/// Runs `claude -p … --output-format stream-json` in the project folder and streams parsed events. Internal (headless)
/// use only: the model hands coding work to `dev.code`, which runs the agent in a visible Terminal window.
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
