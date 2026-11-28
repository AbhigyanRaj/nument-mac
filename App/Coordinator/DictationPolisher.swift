import Foundation
import OmiASR
import OmiFoundation
import OmiLLM
import OmiPrivacy

/// LLM polish for dictation (implementation.md Step 23.3): grammar, fillers, self-corrections; masked, with a hard
/// deadline so a slow network never holds the text back. Falls back to the local cleanup.
struct DictationPolisher: Sendable {
    let llm: LLMClient
    let template: String
    /// Past this, the local cleanup is inserted instead.
    var deadline: Duration = .milliseconds(1_800)

    init?(llm: LLMClient?, resources: URL) {
        guard let llm, let t = try? String(contentsOf: resources.appendingPathComponent("Prompts/polish.md"), encoding: .utf8) else { return nil }
        self.llm = llm
        // Drop the version comment line.
        template = t.split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.hasPrefix("<!--") }.joined(separator: "\n")
    }

    /// Code isn't polished; a single word has nothing to fix.
    static func worthPolishing(_ text: String, style: DictationStyle) -> Bool {
        style != .code && text.split(separator: " ").count >= 2
    }

    func polish(_ text: String, style: DictationStyle, appName: String, script: HindiScript, vocabulary: [String] = []) async -> String? {
        let masker = Masker(entities: [])
        let masked = masker.mask(text, dataClass: .c2).text
        let prompt = template
            .replacingOccurrences(of: "{{app_name}}", with: appName)
            .replacingOccurrences(of: "{{style}}", with: style.promptStyle)
            .replacingOccurrences(of: "{{hindi_script}}", with: script == .devanagari ? "Devanagari" : "Roman letters (Hinglish)")
            .replacingOccurrences(of: "{{vocabulary}}", with: Self.vocabularyLine(vocabulary))
            .replacingOccurrences(of: "{{text}}", with: masked)
        let request = LLMRequest(job: .polish, messages: [.user(prompt)], maxOutputTokens: 600, maskedExcerpt: String(masked.prefix(2_000)))
        // Race the call against the deadline without waiting for the loser (a buffered stream ignores cancel).
        let llm = self.llm, deadline = self.deadline
        let result: String? = await withCheckedContinuation { cont in
            let once = Once()
            let call = Task { let r = try? await llm.complete(request).text; if once.claim() { cont.resume(returning: r) } }
            Task { try? await Task.sleep(for: deadline); if once.claim() { call.cancel(); cont.resume(returning: nil) } }
        }
        guard var out = result?.trimmingCharacters(in: .whitespacesAndNewlines), !out.isEmpty else { return nil }
        out = masker.session.unmask(out)
        // Guard against the model answering instead of cleaning: reject big length swings.
        let ratio = Double(out.count) / Double(max(text.count, 1))
        guard ratio > 0.4, ratio < 1.6 else { return nil }
        if style == .searchBox, out.hasSuffix(".") { out.removeLast() }
        return out
    }
}

extension DictationPolisher {
    /// Up to 40 known words (learned corrections first), comma-separated; "none" when empty.
    static func vocabularyLine(_ words: [String]) -> String {
        var seen = Set<String>(), out: [String] = []
        for w in words {
            let t = w.trimmingCharacters(in: .whitespacesAndNewlines)
            guard t.count >= 2, t.count <= 40, seen.insert(t.lowercased()).inserted else { continue }
            out.append(t)
            if out.count == 40 { break }
        }
        return out.isEmpty ? "none" : out.joined(separator: ", ")
    }
}

final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
}

/// Runs `op` but returns nil at `deadline` without waiting for it (the loser keeps running, result dropped).
func withDeadline<T: Sendable>(_ deadline: Duration, _ op: @escaping @Sendable () async -> T?) async -> T? {
    await withCheckedContinuation { (cont: CheckedContinuation<T?, Never>) in
        let once = Once()
        let work = Task { let r = await op(); if once.claim() { cont.resume(returning: r) } }
        Task { try? await Task.sleep(for: deadline); if once.claim() { work.cancel(); cont.resume(returning: nil) } }
    }
}
