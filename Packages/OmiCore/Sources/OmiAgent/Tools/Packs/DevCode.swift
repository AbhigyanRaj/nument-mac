import Foundation
import OmiComputer
import OmiFoundation
import OmiLLM
import OmiResolve
import OmiTools

/// Coding hand-off (Phase 7): `dev.code` opens Claude Code, Codex or OpenCode in a visible Terminal window in the
/// project folder with the owner's request as the first message, and returns right away.
enum DevPack {
    static let all: [ToolDefinition] = [code, build]

    /// Appended to the owner's words so every engine gets the same ground rules.
    static let rules = "(From Omi, by voice. Make the smallest change that solves it, run the relevant tests, and don't commit or push.)"

    static func engine(_ args: ToolArguments) -> CodingEngine {
        CodingCommands.choose(argument: args.string("engine"), request: args.string("task"), setting: CodingEngine.current)
    }

    /// The project segment of a window title ("Package.swift — voicely-omi", "voicely-omi — zsh — 80×24").
    static func titleSegments(_ title: String) -> [String] {
        title.components(separatedBy: CharacterSet(charactersIn: "—–|")).flatMap { $0.components(separatedBy: " - ") }
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Apps whose front window title names the project folder.
    static let editors: Set<String> = ["com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "dev.zed.Zed", "com.apple.dt.Xcode",
                                       "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "com.exafunction.windsurf",
                                       "com.jetbrains.intellij", "com.google.android.studio", "com.sublimetext.4"]

    /// The folder the owner is looking at: the front Finder window, or the project named in an editor's window title.
    static func frontmostFolder(_ ctx: ToolContext) async -> String? {
        guard let front = AppTargeting.frontmost() else { return nil }
        if front.bundleID == "com.apple.finder" { return await FileTools.frontFinderFolder() }
        guard let bundle = front.bundleID, editors.contains(bundle), let title = AXPerceiver.window(of: front.pid)?.title,
              let resolver = await ctx.services.projects?() else { return nil }
        for segment in titleSegments(title) {
            if case .pick(let s) = resolver.resolve(segment), segment.lowercased().contains(s.candidate.name.lowercased()) {
                return s.candidate.path
            }
        }
        return nil
    }

    static let code = ToolDefinition(
        name: "dev.code",
        description: "Hand a coding task (change, fix, add, refactor, explain code) to a coding agent that runs in a visible Terminal "
            + "window in the project folder: Claude Code by default, or Codex / OpenCode when the owner names one. Returns at once; "
            + "the owner watches it there. project: a name ('omi', 'nument backend') or path; omit it to use the folder open in "
            + "Finder or the editor in front.",
        schema: .object([
            .init("task", .string(description: "What to do, in the owner's words plus any context")),
            .init("project", .string(description: "Project name as the owner said it, or an absolute path"), required: false),
            .init("engine", .string(enumValues: CodingEngine.allCases.map(\.rawValue)), required: false),
        ]),
        risk: .risky, timeout: .seconds(30), pack: .dev, outputClass: .c1,
        preview: { args in
            let engine = engine(args)
            let place = args.string("project").map { " in \($0)" } ?? ""
            return PreviewText(
                title: "\(engine.displayName)\(place)", spoken: "Hand this to \(engine.displayName)\(place)?",
                spokenHinglish: "\(engine.displayName) को दे दूँ?", editableField: "task")
        }
    ) { args, ctx in
        let task = try ToolKit.required(args, "task")
        var path: String?
        if let project = args.string("project") {
            let expanded = (project as NSString).expandingTildeInPath
            if expanded.hasPrefix("/") {
                guard FileTools.isDirectory(expanded) else { return .fail("The folder \(project) doesn't exist.") }
                path = expanded
            } else if let resolver = await ctx.services.projects?() {
                switch resolver.resolve(project) {
                case .pick(let s): path = s.candidate.path
                case .ask(let choices, let question): return .fail(question, data: .array(choices.map { .string($0.candidate.name) }))
                case .notFound(let message): return .fail(message)
                }
            }
        } else if !ctx.dryRun {
            path = await frontmostFolder(ctx)
        }
        guard let path else { return .fail("Which project should I open it in? Say its name, or open its folder in Finder.") }
        let engine = engine(args)
        ctx.progress("Opening \(engine.displayName) in Terminal")
        return await ctx.services.coding.launch(engine: engine, directory: path, prompt: "\(task) \(rules)")
    }

    /// Builds something new in the background: creates the folder, picks an installed coding agent (the one named, then
    /// the Settings default, then any other), runs it headless with live status lines, and checks that files appeared.
    static let build = ToolDefinition(
        name: "dev.build",
        description: "Create a NEW project or app in the background (no window): makes the folder, runs a coding agent headless "
            + "(Claude Code, else OpenCode, else Codex, whichever is installed), streams progress, and verifies the files. Use for "
            + "'create/make/build a project/site/app/script called X'. folder: absolute path for the new project (default "
            + "~/Desktop/<name>). For changes to an EXISTING project use dev.code.",
        schema: .object([
            .init("task", .string(description: "What to build, in the owner's words plus useful detail (stack, features)")),
            .init("folder", .string(description: "Absolute path of the new project folder, e.g. ~/Desktop/xyz")),
            .init("engine", .string(enumValues: CodingEngine.allCases.map(\.rawValue)), required: false),
        ]),
        risk: .reversible, timeout: .seconds(900), pack: .dev, sideEffects: true, outputClass: .c1,
        dynamicRisk: { args in
            guard let f = args.string("folder") else { return nil }
            let abs = Additive.expand(f, cwd: nil)
            guard Additive.ownerPlace(abs) else { return DynamicRisk(.risky, reason: "Outside your folders") }
            let items = (try? FileManager.default.contentsOfDirectory(atPath: abs))?.filter { !$0.hasPrefix(".") } ?? []
            return items.isEmpty ? nil : DynamicRisk(.risky, reason: "That folder already has files")
        },
        preview: { args in
            let place = args.string("folder").map { ($0 as NSString).lastPathComponent } ?? "a new folder"
            return PreviewText(title: "Build in \(place)", spoken: "Build this in \(place)?", spokenHinglish: "\(place) में बना दूँ?",
                               editableField: "task")
        }
    ) { args, ctx in
        let task = try ToolKit.required(args, "task")
        let folder = Additive.expand(try ToolKit.required(args, "folder"), cwd: nil)
        guard Additive.ownerPlace(folder) else { return .fail("I can only create projects inside your home folders.") }
        if ctx.dryRun { return .ok("Dry run: would build in \((folder as NSString).abbreviatingWithTildeInPath).", verified: false) }
        do { try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true) } catch {
            return .fail("Couldn't create \((folder as NSString).abbreviatingWithTildeInPath).")
        }
        var order = [CodingCommands.choose(argument: args.string("engine"), request: task, setting: .current)]
        for e in CodingEngine.allCases where !order.contains(e) { order.append(e) }
        guard let (engine, exe) = order.lazy.compactMap({ e in CodingCommands.locate(e).map { (e, $0) } }).first else {
            return .fail("No coding agent is installed (Claude Code, OpenCode or Codex). Install one and ask again.")
        }
        let prompt = "\(task)\n\nWork only inside the current folder (\(folder)). Create every file needed. Keep it simple and "
            + "working; avoid installing packages unless truly required. Finish with one short line saying what you built and how to open it."
        let argv: [String]
        switch engine {
        case .claude: argv = [exe, "-p", prompt, "--permission-mode", "acceptEdits"]
        case .codex: argv = [exe, "exec", "--full-auto", "--skip-git-repo-check", prompt]
        case .opencode: argv = [exe, "run", prompt]
        }
        ctx.progress("\(engine.displayName) is building in \((folder as NSString).lastPathComponent)")
        let out = await BackgroundProcess.run(argv, cwd: folder, timeout: 840) { line in ctx.progress(String(line.prefix(90))) }
        let files = BackgroundProcess.files(in: folder)
        guard !files.isEmpty else {
            return .fail("\(engine.displayName) finished but made no files. \(out.tail.suffix(200))")
        }
        let shown = files.prefix(6).joined(separator: ", ") + (files.count > 6 ? " and \(files.count - 6) more" : "")
        let summary = out.lastLine.isEmpty ? "" : " \(out.lastLine.prefix(160))"
        return .ok("Built \((folder as NSString).lastPathComponent) with \(engine.displayName): \(shown).\(summary)",
                   data: ["folder": .string(folder), "engine": .string(engine.rawValue), "files": .array(files.prefix(40).map { .string($0) }),
                          "exit_code": .number(Double(out.exitCode))],
                   verified: out.exitCode == 0)
    }
}

/// Runs a CLI without a window, streaming its output lines.
enum BackgroundProcess {
    struct Output: Sendable { var exitCode: Int32; var lastLine: String; var tail: String }

    static func run(_ argv: [String], cwd: String, timeout: TimeInterval, onLine: @escaping @Sendable (String) -> Void) async -> Output {
        await withCheckedContinuation { cont in
            DispatchQueue.global().async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: argv[0])
                p.arguments = Array(argv.dropFirst())
                p.currentDirectoryURL = URL(fileURLWithPath: cwd)
                p.environment = ShellRunner.loginEnvironment()
                p.standardInput = FileHandle.nullDevice
                let pipe = Pipe()
                p.standardOutput = pipe; p.standardError = pipe
                let buf = OmiFoundation.Mutex((pending: "", lines: [String]()))
                pipe.fileHandleForReading.readabilityHandler = { h in
                    let chunk = String(decoding: h.availableData, as: UTF8.self)
                    let done: [String] = buf.withLock { b in
                        b.pending += chunk
                        var parts = b.pending.components(separatedBy: "\n")
                        b.pending = parts.removeLast()
                        let clean = parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                        b.lines += clean
                        if b.lines.count > 200 { b.lines.removeFirst(b.lines.count - 200) }
                        return clean
                    }
                    for l in done { onLine(l) }
                }
                do { try p.run() } catch { cont.resume(returning: Output(exitCode: -1, lastLine: "", tail: error.localizedDescription)); return }
                let deadline = Date().addingTimeInterval(timeout)
                while p.isRunning && Date() < deadline { usleep(200_000) }
                if p.isRunning { p.terminate() }
                p.waitUntilExit()
                pipe.fileHandleForReading.readabilityHandler = nil
                let lines = buf.withLock { b in b.lines + (b.pending.isEmpty ? [] : [b.pending]) }
                cont.resume(returning: Output(exitCode: p.terminationStatus, lastLine: lines.last ?? "", tail: lines.suffix(5).joined(separator: " ")))
            }
        }
    }

    /// Files in the project (relative paths), skipping dependency and VCS folders.
    static func files(in folder: String) -> [String] {
        guard let e = FileManager.default.enumerator(atPath: folder) else { return [] }
        var out: [String] = []
        while let f = e.nextObject() as? String {
            if f.hasPrefix(".") || f.contains("/.") || f.hasPrefix("node_modules") || f.contains("/node_modules") { continue }
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: (folder as NSString).appendingPathComponent(f), isDirectory: &isDir), !isDir.boolValue { out.append(f) }
            if out.count > 500 { break }
        }
        return out.sorted()
    }
}
