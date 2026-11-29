import AppKit
import OmiASR
import OmiStore
import OmiTools

/// The owner's own words for the recognizers (Phase 0): people, projects/repos, connectors, Chrome profiles and
/// installed apps. Most personal first, so the 50 Qwen keeps and the 100 Apple keeps are the ones that matter.
enum Vocabulary {
    static func build(database: OmiDatabase?, connectorNames: [String]) async -> [String] {
        var words: [String] = []
        if let db = database { words += await db.vocabularyNames() }
        if let db = database { words += await autoTerms(db) }
        words += connectorNames
        words += ChromeProfiles.list().map(\.name)
        words += installedApps()
        var seen = Set<String>()
        return words.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 2 && $0.count <= 40 && !$0.contains("@") && seen.insert($0.lowercased()).inserted }
    }

    /// Terms learned without asking: names and jargon that keep appearing in the owner's window and page titles, file
    /// names and clipboard over the last 14 days but that the Mac's dictionary doesn't know ("IIIT Delhi", "Supabase").
    /// Recomputed at most every 6 hours; all on this Mac.
    @MainActor private static var cache: (at: Date, terms: [String])?

    static func autoTerms(_ db: OmiDatabase) async -> [String] {
        if let c = await MainActor.run(body: { cache }), Date().timeIntervalSince(c.at) < 6 * 3600 { return c.terms }
        let store = TimelineStore(db)
        let since = Date().addingTimeInterval(-14 * 86_400)
        let activity = (try? await store.query(text: nil, from: since, limit: 4_000)) ?? []
        let clips = (try? await store.searchClips(nil, from: Date().addingTimeInterval(-7 * 86_400), limit: 300)) ?? []
        var texts = activity.compactMap(\.title)
        texts += activity.compactMap { $0.path.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent } }
        texts += clips.compactMap(\.text).filter { $0.count <= 200 }
        let terms = await MainActor.run { () -> [String] in
            let checker = NSSpellChecker.shared
            let known: (String) -> Bool = { checker.checkSpelling(of: $0, startingAt: 0).location == NSNotFound }
            let t = AutoVocabulary.mine(texts, isDictionaryWord: known, minCount: 3, limit: 60)
            cache = (Date(), t)
            return t
        }
        return terms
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
