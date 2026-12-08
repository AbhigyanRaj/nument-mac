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
    /// Polished level: a full rewrite in a chosen tone (Prompts/polish-pro.md).
    let proTemplate: String
    /// Past this, the local cleanup is inserted instead.
    var deadline: Duration = .milliseconds(2_500)

    init?(llm: LLMClient?, resources: URL) {
        guard let llm, let t = try? String(contentsOf: resources.appendingPathComponent("Prompts/polish.md"), encoding: .utf8) else { return nil }
        self.llm = llm
        // Drop the version comment line.
        let strip = { (x: String) in x.split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.hasPrefix("<!--") }.joined(separator: "\n") }
        template = strip(t)
        proTemplate = (try? String(contentsOf: resources.appendingPathComponent("Prompts/polish-pro.md"), encoding: .utf8)).map(strip) ?? strip(t)
    }

    /// Code isn't polished; a single word has nothing to fix.
    /// Everything with 2+ words, except a shell command in a terminal or IDE (prose to a coding agent is polished).
    static func worthPolishing(_ text: String, style: DictationStyle, level: DictationLevel = .polished) -> Bool {
        guard text.split(separator: " ").count >= 2 else { return false }
        if level == .balanced, style != .code, DictationCleanup.alreadyClean(text) { return false }   // nothing left to fix
        return style != .code || !DictationCleanup.looksLikeCommand(text)
    }

    /// Opens the connection to the AI proxy while the owner is still talking (saves the TLS setup on stop).
    func prewarm() async { await llm.prewarm(for: .polish) }

    /// Long text is split at sentence ends into ~40-word chunks polished in parallel, so a 150-word dictation takes about
    /// as long as a short one. A chunk that fails keeps its local text; nil only when every chunk failed.
    func polish(_ text: String, style: DictationStyle, appName: String, script: HindiScript, vocabulary: [String] = [],
                level: DictationLevel = .balanced, tone: DictationTone = .auto) async -> String? {
        // Polished rewrites the whole text at once (restructuring needs all of it); balanced splits long text.
        if level == .polished { return await polishOne(text, style: style, appName: appName, script: script, vocabulary: vocabulary, level: .polished, tone: tone) }
        let chunks = Self.chunks(text)
        if chunks.count <= 1 { return await polishOne(text, style: style, appName: appName, script: script, vocabulary: vocabulary) }
        let results = await withTaskGroup(of: (Int, String?).self) { group -> [Int: String?] in
            for (i, c) in chunks.enumerated() {
                group.addTask { (i, await self.polishOne(c, style: style, appName: appName, script: script, vocabulary: vocabulary)) }
            }
            var out: [Int: String?] = [:]
            for await (i, r) in group { out[i] = r }
            return out
        }
        guard results.values.contains(where: { $0 != nil }) else { return nil }
        // Lists and paragraphs inside a chunk keep their line breaks; chunks join as one flowing text.
        return chunks.indices.map { (results[$0] ?? nil) ?? chunks[$0] }.joined(separator: " ")
    }

    /// Sentence-aligned chunks of about 40 words (one chunk up to 60 words).
    static func chunks(_ text: String, target: Int = 40, single: Int = 60) -> [String] {
        let words = text.split(whereSeparator: { $0.isWhitespace })
        guard words.count > single else { return [text] }
        var sentences: [String] = [], cur: [Substring] = []
        for w in words {
            cur.append(w)
            if let last = w.last, ".?!।".contains(last) { sentences.append(cur.joined(separator: " ")); cur = [] }
        }
        if !cur.isEmpty { sentences.append(cur.joined(separator: " ")) }
        // Only split between sentences: a cut mid-sentence breaks capitals and self-corrections.
        guard sentences.count >= 3 else { return [text] }
        var out: [String] = [], acc = ""
        for sentence in sentences {
            let n = acc.split(separator: " ").count
            if n > 0 && n + sentence.split(separator: " ").count > target + 10 { out.append(acc); acc = sentence }
            else { acc = acc.isEmpty ? sentence : acc + " " + sentence }
        }
        if !acc.isEmpty {
            if let last = out.last, acc.split(separator: " ").count < 12 { out[out.count - 1] = last + " " + acc } else { out.append(acc) }
        }
        return out
    }

    static func toneLine(_ tone: DictationTone, style: DictationStyle) -> String {
        switch tone {
        case .auto: style.promptStyle.isEmpty ? "clear and natural" : style.promptStyle
        case .casual: "casual and friendly, like a message to a colleague"
        case .professional: "clear, confident, professional business writing"
        case .formal: "formal and polished, complete sentences, no contractions"
        case .concise: "as short as possible while keeping every point"
        }
    }

    func polishOne(_ text: String, style: DictationStyle, appName: String, script: HindiScript, vocabulary: [String],
                   level: DictationLevel = .balanced, tone: DictationTone = .auto) async -> String? {
        let masker = Masker(entities: [])
        let masked = masker.mask(text, dataClass: .c2).text
        let polished = level == .polished
        let prompt = (polished ? proTemplate : template)
            .replacingOccurrences(of: "{{tone}}", with: Self.toneLine(tone, style: style))
            .replacingOccurrences(of: "{{app_name}}", with: appName)
            .replacingOccurrences(of: "{{style}}", with: style.promptStyle)
            .replacingOccurrences(of: "{{hindi_script}}", with: script == .devanagari ? "Devanagari" : "Roman letters (Hinglish)")
            .replacingOccurrences(of: "{{vocabulary}}", with: Self.vocabularyLine(vocabulary))
            .replacingOccurrences(of: "{{text}}", with: masked)
        if ProcessInfo.processInfo.environment["OMI_POLISH_DEBUG"] == "1" { print("POLISH-PROMPT level=\(level) \(prompt.prefix(90).replacingOccurrences(of: "\n", with: " "))"); fflush(stdout) }
        let request = LLMRequest(job: .polish, messages: [.user(prompt)], maxOutputTokens: polished ? 1_000 : 600, maskedExcerpt: String(masked.prefix(2_000)))
        // Race the call against the deadline without waiting for the loser (a buffered stream ignores cancel).
        let llm = self.llm, deadline = polished ? .milliseconds(4_500) : self.deadline
        let result: String? = await withCheckedContinuation { cont in
            let once = Once()
            let call = Task { let r = try? await llm.complete(request).text; if once.claim() { cont.resume(returning: r) } }
            Task { try? await Task.sleep(for: deadline); if once.claim() { call.cancel(); cont.resume(returning: nil) } }
        }
        guard var out = result?.trimmingCharacters(in: .whitespacesAndNewlines), !out.isEmpty else { return nil }
        out = masker.session.unmask(out)
        // Guard against the model answering instead of cleaning: reject big length swings.
        let ratio = Double(out.count) / Double(max(text.count, 1))
        guard ratio > (polished ? 0.25 : 0.4), ratio < (polished ? 1.9 : 1.6) else { return nil }
        if style == .searchBox, out.hasSuffix(".") { out.removeLast() }
        return out
    }
}

extension DictationPolisher {
    /// Voice edit: rewrites `selection` as the owner asked (masked; nil on timeout or an implausible answer).
    func edit(selection: String, instruction: String, appName: String) async -> String? {
        let masker = Masker(entities: [])
        let sel = masker.mask(selection, dataClass: .c2).text
        let ask = masker.mask(instruction, dataClass: .c2).text
        let prompt = VoiceEdit.prompt(selection: sel, instruction: ask, appName: appName)
        let request = LLMRequest(job: .polish, messages: [.user(prompt)], maxOutputTokens: min(2_000, 200 + selection.count / 2),
                                 maskedExcerpt: String(sel.prefix(1_000)))
        let llm = self.llm
        guard let raw = await withDeadline(.milliseconds(6_000), { try? await llm.complete(request).text }) else { return nil }
        let out = VoiceEdit.clean(masker.session.unmask(raw))
        return VoiceEdit.plausible(out, selection: selection, instruction: instruction) ? out : nil
    }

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
