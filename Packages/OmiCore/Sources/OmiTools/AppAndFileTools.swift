import AppKit
import ApplicationServices
import Foundation
import OmiFoundation

// MARK: - Apps & windows (Step 16.3)

@MainActor
public enum AppTools {
    public static func installedApps() -> [(name: String, bundleID: String, url: URL)] {
        let dirs = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path]
        var out: [(String, String, URL)] = []
        for d in dirs {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: d) else { continue }
            for item in items where item.hasSuffix(".app") {
                let url = URL(fileURLWithPath: d).appendingPathComponent(item)
                if let b = Bundle(url: url)?.bundleIdentifier { out.append((String(item.dropLast(4)), b, url)) }
            }
        }
        // Finder lives in CoreServices, outside the app folders; without it "Finder" fuzzy-matched FindMy.
        let finder = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
        if FileManager.default.fileExists(atPath: finder.path) { out.append(("Finder", "com.apple.finder", finder)) }
        return out
    }

    public static func open(bundleID: String, file: URL? = nil) async -> ToolResult {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return .fail("That app isn't installed.") }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        do {
            if let file { _ = try await NSWorkspace.shared.open([file], withApplicationAt: url, configuration: cfg) }
            else { _ = try await NSWorkspace.shared.openApplication(at: url, configuration: cfg) }
        } catch { return .fail("Couldn't open it: \(error.localizedDescription)") }
        // Verify: frontmost within ~3 s.
        for _ in 0..<30 {
            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID { return .ok("Opened.") }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return .ok("I asked it to open, but it isn't in front yet.", verified: false)
    }

    /// Quits and waits (≤ 3 s) for the app to actually exit; an app showing "save changes?" stays open → unverified.
    public static func quit(bundleID: String, force: Bool = false) async -> ToolResult {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        guard !apps.isEmpty else { return .ok("It wasn't running.", data: ["noop": true]) }
        for a in apps { _ = force ? a.forceTerminate() : a.terminate() }
        for _ in 0..<30 {
            if apps.allSatisfy(\.isTerminated) { return .ok(force ? "Force quit." : "Quit.") }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return .ok("I asked it to quit, but it's still open. It may be asking to save.", verified: false)
    }

    public static func hide(bundleID: String) async -> ToolResult {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        guard !apps.isEmpty else { return .ok("It isn't open.", data: ["noop": true]) }
        apps.forEach { $0.hide() }
        for _ in 0..<10 {
            if apps.allSatisfy(\.isHidden) { return .ok("Hidden.") }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return .ok("I asked it to hide, but its windows still show.", verified: false)
    }

    public enum Layout: String, Sendable, CaseIterable { case left, right, maximize, center, leftThird, middleThird, rightThird }

    /// Moves/resizes the focused window of an app via Accessibility.
    public static func arrange(bundleID: String?, layout: Layout) -> ToolResult {
        guard AXIsProcessTrusted() else { return .fail("Turn on Accessibility for Nument to arrange windows.") }
        let app = bundleID.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first }
            ?? NSWorkspace.shared.frontmostApplication
        guard let app else { return .fail("No app to arrange.") }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &winRef) == .success, let w = winRef else {
            return .fail("That app has no open window.")
        }
        let win = unsafeBitCast(w, to: AXUIElement.self)
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let vf = screen.visibleFrame
        let primaryH = NSScreen.screens[0].frame.height
        // Convert AppKit visible frame → AX (top-left origin).
        let top = primaryH - vf.maxY
        var r = CGRect(x: vf.minX, y: top, width: vf.width, height: vf.height)
        switch layout {
        case .left: r.size.width /= 2
        case .right: r.size.width /= 2; r.origin.x += r.width
        case .maximize: break
        case .center: r = r.insetBy(dx: vf.width * 0.15, dy: vf.height * 0.1)
        case .leftThird: r.size.width /= 3
        case .middleThird: r.size.width /= 3; r.origin.x += r.width
        case .rightThird: r.size.width /= 3; r.origin.x += r.width * 2
        }
        var origin = r.origin, size = r.size
        guard let pos = AXValueCreate(.cgPoint, &origin), let sz = AXValueCreate(.cgSize, &size) else { return .fail("Couldn't move the window.") }
        AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, pos)
        AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sz)
        // Read back: apps may refuse or clamp (minimum sizes), so only the origin has to match closely.
        var pRef: CFTypeRef?, sRef: CFTypeRef?
        var gotP = CGPoint.zero, gotS = CGSize.zero
        if AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &pRef) == .success, let pRef,
           AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sRef) == .success, let sRef {
            AXValueGetValue(unsafeDowncast(pRef, to: AXValue.self), .cgPoint, &gotP)
            AXValueGetValue(unsafeDowncast(sRef, to: AXValue.self), .cgSize, &gotS)
            if abs(gotP.x - r.minX) <= 24, abs(gotP.y - r.minY) <= 24, gotS.width >= r.width * 0.6 { return .ok("Done.") }
        }
        return .ok("I tried to move the window, but it didn't end up where I asked.", verified: false)
    }
}

// MARK: - Files (Step 16.4)

public enum FileTools {
    public struct Found: Sendable, Equatable { public var path: String; public var name: String; public var lastUsed: Date? }

    /// Spotlight search. `kinds`: "pdf", "image", "document", "folder", "app"… `from` filters "where from" (mail/WhatsApp/Chrome).
    @MainActor
    public static func find(query: String, kind: String? = nil, after: Date? = nil, before: Date? = nil,
                            limit: Int = 20, timeout: Duration = .seconds(2)) async -> [Found] {
        await findDetailed(query: query, kind: kind, after: after, before: before, limit: limit, timeout: timeout).found
    }

    /// Like `find`, plus whether Spotlight finished gathering (false = timed out, so an empty list proves nothing).
    @MainActor
    public static func findDetailed(query: String, kind: String? = nil, after: Date? = nil, before: Date? = nil,
                                    limit: Int = 20, timeout: Duration = .seconds(2)) async -> (found: [Found], complete: Bool) {
        var preds: [NSPredicate] = []
        let words = query.split(separator: " ").map(String.init).filter { !$0.isEmpty }
        for w in words { preds.append(NSPredicate(format: "(kMDItemDisplayName CONTAINS[cd] %@) OR (kMDItemTextContent CONTAINS[cd] %@)", w, w)) }
        if let kind {
            let uti: String? = switch kind.lowercased() {
            case "pdf": "com.adobe.pdf"; case "image", "photo": "public.image"; case "document", "doc": "public.content"
            case "folder": "public.folder"; case "app": "com.apple.application-bundle"; case "video": "public.movie"
            case "audio", "music": "public.audio"; default: nil
            }
            if let uti { preds.append(NSPredicate(format: "kMDItemContentTypeTree == %@", uti)) }
        }
        if let after { preds.append(NSPredicate(format: "kMDItemLastUsedDate >= %@ OR kMDItemContentModificationDate >= %@", after as NSDate, after as NSDate)) }
        if let before { preds.append(NSPredicate(format: "kMDItemContentModificationDate <= %@", before as NSDate)) }
        guard !preds.isEmpty else { return ([], true) }

        let q = NSMetadataQuery()
        q.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: preds)
        q.searchScopes = [NSMetadataQueryUserHomeScope]
        q.sortDescriptors = [NSSortDescriptor(key: "kMDItemLastUsedDate", ascending: false)]
        return await withCheckedContinuation { cont in
            var token: NSObjectProtocol?
            var finished = false
            let finish: @MainActor (Bool) -> Void = { complete in
                guard !finished else { return }
                finished = true
                q.stop()
                if let token { NotificationCenter.default.removeObserver(token) }
                let results = (0..<min(q.resultCount, limit)).compactMap { i -> Found? in
                    guard let item = q.result(at: i) as? NSMetadataItem, let path = item.value(forAttribute: NSMetadataItemPathKey) as? String else { return nil }
                    return Found(path: path, name: (path as NSString).lastPathComponent,
                                 lastUsed: item.value(forAttribute: "kMDItemLastUsedDate") as? Date)
                }
                cont.resume(returning: (results, complete))
            }
            token = NotificationCenter.default.addObserver(forName: .NSMetadataQueryDidFinishGathering, object: q, queue: .main) { _ in
                MainActor.assumeIsolated { finish(true) }
            }
            q.start()
            Task { @MainActor in try? await Task.sleep(for: timeout); finish(false) }   // timed out: results may be partial
        }
    }

    public static func move(_ paths: [String], to folder: String) -> ToolResult {
        let fm = FileManager.default
        var moved: [[String]] = []
        do {
            try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
            for p in paths {
                var dest = (folder as NSString).appendingPathComponent((p as NSString).lastPathComponent)
                var n = 2
                while fm.fileExists(atPath: dest) {
                    let base = ((p as NSString).lastPathComponent as NSString).deletingPathExtension
                    let ext = (p as NSString).pathExtension
                    dest = (folder as NSString).appendingPathComponent("\(base) (\(n))" + (ext.isEmpty ? "" : ".\(ext)"))
                    n += 1
                }
                try fm.moveItem(atPath: p, toPath: dest)
                moved.append([dest, p])
            }
        } catch {
            return ToolResult(ok: false, summary: "Moved \(moved.count) of \(paths.count): \(error.localizedDescription)",
                              data: .null, verification: .failed("partial"), undo: moved.isEmpty ? nil : .moveFiles(moved))
        }
        let ok = moved.allSatisfy { fm.fileExists(atPath: $0[0]) }
        return ToolResult(ok: true, summary: "Moved \(moved.count) file\(moved.count == 1 ? "" : "s").", data: .null,
                          verification: ok ? .verified : .failed("missing after move"), undo: .moveFiles(moved))
    }

    public static func trash(_ paths: [String]) -> ToolResult {
        var pairs: [[String]] = []
        for p in paths {
            var result: NSURL?
            do {
                try FileManager.default.trashItem(at: URL(fileURLWithPath: p), resultingItemURL: &result)
                if let r = result?.path { pairs.append([r, p]) }
            } catch { return .fail("Couldn't move \((p as NSString).lastPathComponent) to Trash.") }
        }
        return ToolResult(ok: true, summary: "Moved \(pairs.count) item\(pairs.count == 1 ? "" : "s") to Trash.", data: .null,
                          verification: .verified, undo: .putBackFromTrash(pairs))
    }

    // MARK: Folders by name ("on my Desktop", "in Downloads", "here")

    /// Folders the owner names out loud → path under home.
    static let knownFolders: [(words: [String], path: String)] = [
        (["desktop", "dekstop"], "Desktop"), (["documents", "document", "docs"], "Documents"),
        (["downloads", "download"], "Downloads"), (["pictures", "photos", "pics"], "Pictures"), (["music"], "Music"),
        (["movies", "videos"], "Movies"), (["home", "home folder"], ""), (["applications", "apps"], "/Applications"),
    ]

    static let hereWords: Set<String> = ["here", "this folder", "current folder", "this", "finder", "the finder", "open folder",
                                         "current finder folder", "yahan", "isme", "is folder"]

    /// Resolves a spoken location to a folder path. nil/empty or "here" → the front Finder folder when there is one,
    /// else the Desktop. Known names (desktop, documents, downloads…), absolute and ~ paths, and "Desktop/projects"
    /// style paths resolve directly; a bare folder name is looked up under home, Desktop and Documents. nil = unknown.
    public static func resolveFolder(_ spoken: String?, home: String, finderFolder: String?,
                                     exists: (String) -> Bool = { FileTools.isDirectory($0) }) -> String? {
        var raw = (spoken ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["on my ", "in my ", "on the ", "in the ", "on ", "in ", "my ", "the "] where raw.lowercased().hasPrefix(prefix) {
            raw = String(raw.dropFirst(prefix.count))
            break
        }
        for suffix in [" folder", " directory"] where raw.lowercased().hasSuffix(suffix) && raw.count > suffix.count {
            raw = String(raw.dropLast(suffix.count))
        }
        let lower = raw.lowercased()
        if lower.isEmpty || hereWords.contains(lower) { return finderFolder ?? (home as NSString).appendingPathComponent("Desktop") }
        if raw.hasPrefix("/") { return raw }
        if raw.hasPrefix("~") { return home + raw.dropFirst() }
        let parts = raw.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let first = parts.first else { return nil }
        func known(_ word: String) -> String? {
            knownFolders.first { $0.words.contains(word.lowercased()) }.map { $0.path.hasPrefix("/") ? $0.path : (home as NSString).appendingPathComponent($0.path) }
        }
        if let base = known(first) ?? (parts.count == 1 ? known(lower) : nil) {
            return parts.dropFirst().reduce(base) { ($0 as NSString).appendingPathComponent($1) }
        }
        for root in ["", "Desktop", "Documents", "Downloads"] {
            let candidate = ((home as NSString).appendingPathComponent(root) as NSString).appendingPathComponent(raw)
            if exists(candidate) { return candidate }
        }
        return nil
    }

    public static func isDirectory(_ path: String) -> Bool {
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &dir) && dir.boolValue
    }

    /// A folder name the owner gave, made safe: no slashes at the ends, no "..", trimmed. nil = unusable.
    public static func sanitizeName(_ name: String) -> String? {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .replacingOccurrences(of: ":", with: "-")
        guard !t.isEmpty, !t.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }) else { return nil }
        return t
    }

    /// The folder of the front Finder window (nil when Finder has no window). Uses Automation for Finder.
    public static func frontFinderFolder() async -> String? {
        let r = await AppleScriptRunner.shared.run("""
            tell application "Finder"
                if (count of Finder windows) is 0 then return ""
                try
                    return POSIX path of (target of front Finder window as alias)
                on error
                    return ""
                end try
            end tell
            """)
        guard case .success(let path) = r, !path.isEmpty else { return nil }
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    /// Creates a folder (and missing parents). Already there → ok, nothing to undo. Undo moves it to the Trash.
    public static func createFolder(_ path: String) -> ToolResult {
        let fm = FileManager.default
        let name = (path as NSString).lastPathComponent
        let parent = (path as NSString).deletingLastPathComponent
        let shown = (parent as NSString).abbreviatingWithTildeInPath
        if isDirectory(path) { return .ok("\(name) already exists in \(shown).", data: ["path": .string(path), "noop": true]) }
        if fm.fileExists(atPath: path) { return .fail("There's already a file called \(name) in \(shown).") }
        do { try fm.createDirectory(atPath: path, withIntermediateDirectories: true) } catch {
            return .fail("Couldn't create \(name): \(error.localizedDescription)")
        }
        let ok = isDirectory(path)
        return ToolResult(ok: ok, summary: ok ? "Created the folder \(name) in \(shown)." : "I tried to create \(name), but it isn't there.",
                          data: ["path": .string(path)], verification: ok ? .verified : .failed("missing after create"),
                          undo: ok ? .deletePaths([path]) : nil)
    }

    /// The new full path for a rename: keeps the old extension when the new name has none ("report" → "report.pdf").
    public static func renamedPath(_ path: String, to newName: String) -> String? {
        guard let clean = sanitizeName(newName), !clean.contains("/") else { return nil }
        let ext = (path as NSString).pathExtension
        let finalName = (clean as NSString).pathExtension.isEmpty && !ext.isEmpty && !isDirectory(path) ? "\(clean).\(ext)" : clean
        return ((path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(finalName)
    }

    public static func rename(_ path: String, to newName: String) -> ToolResult {
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else { return .fail("I can't find \((path as NSString).lastPathComponent).") }
        guard let dest = renamedPath(path, to: newName) else { return .fail("That name can't be used for a file.") }
        if dest == path { return .ok("It's already called that.", data: ["path": .string(path), "noop": true]) }
        if fm.fileExists(atPath: dest) { return .fail("Something called \((dest as NSString).lastPathComponent) is already there.") }
        do { try fm.moveItem(atPath: path, toPath: dest) } catch { return .fail("Couldn't rename it: \(error.localizedDescription)") }
        let ok = fm.fileExists(atPath: dest) && !fm.fileExists(atPath: path)
        return ToolResult(ok: ok, summary: "Renamed to \((dest as NSString).lastPathComponent).", data: ["path": .string(dest)],
                          verification: ok ? .verified : .failed("missing after rename"), undo: .moveFiles([[dest, path]]))
    }

    /// Opens a file or folder with its default app (or `appURL`).
    @MainActor
    public static func open(_ path: String, appURL: URL? = nil) async -> ToolResult {
        guard FileManager.default.fileExists(atPath: path) else { return .fail("I can't find \((path as NSString).lastPathComponent).") }
        let url = URL(fileURLWithPath: path)
        if let appURL {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            do { _ = try await NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: cfg) } catch {
                return .fail("Couldn't open it: \(error.localizedDescription)")
            }
            return .ok("Opened \(url.lastPathComponent).", data: ["path": .string(path)], verified: false)
        }
        return NSWorkspace.shared.open(url) ? .ok("Opened \(url.lastPathComponent).", data: ["path": .string(path)], verified: false)
            : .fail("Couldn't open \(url.lastPathComponent).")
    }

    /// Shows a file or folder selected in a Finder window.
    @MainActor
    public static func reveal(_ path: String) -> ToolResult {
        guard FileManager.default.fileExists(atPath: path) else { return .fail("I can't find \((path as NSString).lastPathComponent).") }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        return .ok("Showing \((path as NSString).lastPathComponent) in Finder.", data: ["path": .string(path)], verified: false)
    }

    public static func undo(_ recipe: UndoRecipe) -> Bool {
        let fm = FileManager.default
        switch recipe {
        case .moveFiles(let pairs), .putBackFromTrash(let pairs):
            return pairs.allSatisfy { (try? fm.moveItem(atPath: $0[0], toPath: $0[1])) != nil }
        case .deletePaths(let paths):
            return paths.allSatisfy { (try? fm.trashItem(at: URL(fileURLWithPath: $0), resultingItemURL: nil)) != nil }
        case .setVolume(let v):
            return SystemTools.setVolume(v).ok
        default:
            return false
        }
    }
}
