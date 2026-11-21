import AppKit
import OmiStore
import OmiTools

/// The owner's own words for the recognizers (Phase 0): people, projects/repos, connectors, Chrome profiles and
/// installed apps. Most personal first, so the 50 Qwen keeps and the 100 Apple keeps are the ones that matter.
enum Vocabulary {
    static func build(database: OmiDatabase?, connectorNames: [String]) async -> [String] {
        var words: [String] = []
        if let db = database { words += await db.vocabularyNames() }
        words += connectorNames
        words += ChromeProfiles.list().map(\.name)
        words += installedApps()
        var seen = Set<String>()
        return words.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 2 && $0.count <= 40 && !$0.contains("@") && seen.insert($0.lowercased()).inserted }
    }

    /// Apps the owner installed (not every system utility): running apps first, then /Applications.
    static func installedApps() -> [String] {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.localizedName)
        let dirs = ["/Applications", FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path]
        let installed = dirs.flatMap { (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? [] }
            .filter { $0.hasSuffix(".app") }.map { String($0.dropLast(4)) }
        return running + installed.sorted()
    }
}
