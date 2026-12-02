import AppKit
import Foundation
import OmiFoundation

/// Code editors: open a project folder or a file, at a line when asked ("open AgentRuntime in Cursor at line 500").
/// Uses the editor's own command-line launcher inside its app bundle, so nothing needs to be on PATH.
public enum EditorTools {
    public enum Style: Sendable { case vscode, zed, xcode }

    public struct Editor: Sendable, Equatable {
        public var name: String
        public var bundleID: String
        /// Launcher inside the app bundle (nil: use `/usr/bin/xed` for Xcode).
        public var launcher: String?
        public var style: Style
        public var aliases: [String]
    }

    /// Preference order when the owner doesn't name one.
    public static let known: [Editor] = [
        Editor(name: "Cursor", bundleID: "com.todesktop.230313mzl4w4u92", launcher: "Contents/Resources/app/bin/cursor", style: .vscode,
               aliases: ["cursor"]),
        Editor(name: "Visual Studio Code", bundleID: "com.microsoft.VSCode", launcher: "Contents/Resources/app/bin/code", style: .vscode,
               aliases: ["vs code", "vscode", "visual studio code", "code"]),
        Editor(name: "Windsurf", bundleID: "com.exafunction.windsurf", launcher: "Contents/Resources/app/bin/windsurf", style: .vscode,
               aliases: ["windsurf"]),
        Editor(name: "Zed", bundleID: "dev.zed.Zed", launcher: "Contents/MacOS/cli", style: .zed, aliases: ["zed"]),
        Editor(name: "Xcode", bundleID: "com.apple.dt.Xcode", launcher: nil, style: .xcode, aliases: ["xcode"]),
    ]

    /// The named editor, or the first installed one. `installed` maps bundle id → app URL.
    public static func pick(_ name: String?, installed: [String: URL]) -> Editor? {
        if let name = name?.lowercased().trimmingCharacters(in: .whitespaces), !name.isEmpty {
            return known.first { e in e.aliases.contains(name) || e.name.lowercased() == name || name.contains(e.aliases[0]) }
        }
        return known.first { installed[$0.bundleID] != nil }
    }

    /// The launcher and its arguments for `path` (at `line`, if any).
    public static func command(_ editor: Editor, appURL: URL, path: String, line: Int?) -> (executable: String, arguments: [String]) {
        switch editor.style {
        case .vscode:
            let exe = appURL.appendingPathComponent(editor.launcher ?? "").path
            if let line { return (exe, ["-g", "\(path):\(line)"]) }
            return (exe, [path])
        case .zed:
            let exe = appURL.appendingPathComponent(editor.launcher ?? "").path
            return (exe, [line.map { "\(path):\($0)" } ?? path])
        case .xcode:
            if let line { return ("/usr/bin/xed", ["-l", "\(line)", path]) }
            return ("/usr/bin/xed", [path])
        }
    }

    @MainActor static func installedEditors() -> [String: URL] {
        var out: [String: URL] = [:]
        for e in known { if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: e.bundleID) { out[e.bundleID] = url } }
        return out
    }

    /// Opens `path` in `editorName` (or the first installed editor) at `line`.
    public static func open(path: String, line: Int?, editorName: String?) async -> ToolResult {
        guard FileManager.default.fileExists(atPath: path) else { return .fail("I couldn't find \(path).") }
        let installed = await MainActor.run { installedEditors() }
        guard let editor = pick(editorName, installed: installed) else {
            return .fail(editorName.map { "I don't know the editor \($0)." } ?? "No code editor is installed (Cursor, VS Code, Zed or Xcode).")
        }
        guard let appURL = installed[editor.bundleID] else { return .fail("\(editor.name) isn't installed.") }
        let file = (path as NSString).lastPathComponent
        let at = line.map { " at line \($0)" } ?? ""
        let (exe, arguments) = command(editor, appURL: appURL, path: path, line: line)
        if FileManager.default.isExecutableFile(atPath: exe), await run(exe, arguments) {
            return .ok("Opened \(file) in \(editor.name)\(at).", data: ["editor": .string(editor.name), "path": .string(path)])
        }
        // No launcher: open the app with the file (no line).
        let config = NSWorkspace.OpenConfiguration()
        do {
            _ = try await NSWorkspace.shared.open([URL(fileURLWithPath: path)], withApplicationAt: appURL, configuration: config)
            return .ok("Opened \(file) in \(editor.name).", data: ["editor": .string(editor.name), "path": .string(path)],
                       verified: line == nil)
        } catch {
            return .fail("\(editor.name) couldn't open \(file).")
        }
    }

    private static func run(_ exe: String, _ arguments: [String]) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = arguments
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            let once = OnceFlag()
            p.terminationHandler = { proc in if once.set() { cont.resume(returning: proc.terminationStatus == 0) } }
            do { try p.run() } catch { if once.set() { cont.resume(returning: false) }; return }
            // Launchers hand off to the running editor and exit; never wait long.
            DispatchQueue.global().asyncAfter(deadline: .now() + 6) { if once.set() { cont.resume(returning: true) } }
        }
    }
}

/// True the first time `set()` is called.
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func set() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
