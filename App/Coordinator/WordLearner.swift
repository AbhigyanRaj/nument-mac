import AppKit
import ApplicationServices
import OmiASR
import OmiAX
import OmiFoundation
import OmiInput

/// Learns words the owner fixes right after a dictation: reads the focused text field (Accessibility) for up to
/// 30 s after the paste, compares it with what Nument typed, and stores spelling/name fixes ("super base" →
/// "Supabase") so the next dictation gets them right. Everything stays on this Mac; secure fields are never read.
@MainActor
final class WordLearner {
    let store: LearnedWordStore
    var enabled: () -> Bool = { true }
    private var watch: Task<Void, Never>?

    init(store: LearnedWordStore) { self.store = store }

    static func live() -> WordLearner {
        WordLearner(store: LearnedWordStore(url: AppPaths.standard.root.appendingPathComponent("learned-words.json")))
    }

    /// Call right after Nument inserted `text` into the app with `bundleID`.
    func watch(inserted text: String, bundleID: String?) {
        watch?.cancel()
        guard enabled(), text.split(separator: " ").count >= 2, let field = Self.focusedField(), !Self.isSecure(field) else { return }
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        watch = Task { [weak self] in
            var last: String?
            // Read at 2 s, then every 3 s; stop when the owner leaves the app/field or after 30 s.
            for delay in [2, 3, 3, 3, 3, 3, 3, 3, 3, 4] {
                try? await Task.sleep(for: .seconds(delay))
                if Task.isCancelled { return }
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                      let now = Self.focusedField(), CFEqual(now.element, field.element) else { break }
                if let v = field.value, v.count <= 50_000 { last = v }
            }
            guard let self, let edited = last else { return }
            let pairs = CorrectionDiff.pairs(inserted: text, edited: edited)
            for p in pairs.prefix(5) { self.store.learn(p.original, p.corrected) }
            if !pairs.isEmpty { Log.event(.asr, "words_learned", ["count": .int(Int64(pairs.count))]) }
        }
    }

    static func focusedField() -> AXNode? {
        guard let e: AXUIElement = AXNode.systemWide.attr(kAXFocusedUIElementAttribute as String) else { return nil }
        return AXNode(e)
    }

    static func isSecure(_ node: AXNode) -> Bool {
        node.subrole == (kAXSecureTextFieldSubrole as String) || node.role == "AXSecureTextField" || TextInserter.isSecureInputOn
    }

    /// The front window's title (refines the dictation style in browsers: Gmail, Slack web…).
    static func frontWindowTitle() -> String? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        let app = AXNode.app(pid: pid)
        guard let w: AXUIElement = app.attr(kAXFocusedWindowAttribute as String) else { return nil }
        return AXNode(w).title
    }
}
