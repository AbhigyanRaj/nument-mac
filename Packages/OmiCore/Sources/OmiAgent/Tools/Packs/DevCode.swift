import Foundation
import OmiComputer
import OmiFoundation
import OmiLLM
import OmiResolve
import OmiTools

/// Coding hand-off (Phase 7): `dev.code` opens Claude Code, Codex or OpenCode in a visible Terminal window in the
/// project folder with the owner's request as the first message, and returns right away.
enum DevPack {
    static let all: [ToolDefinition] = [code]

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
}
