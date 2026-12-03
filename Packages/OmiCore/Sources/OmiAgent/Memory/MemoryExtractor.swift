import Foundation
import OmiLLM
import OmiMemory
import OmiPrivacy

/// End-of-session memory extraction (Step 14.4): one structured `.extractMemory` call over the masked session, then
/// `MemoryWriter.apply` with the write policy. Tokens in the answer are mapped back to real values / entity IDs before
/// anything is stored (memories are stored unmasked locally and masked only when sent).
public struct MemoryExtractor: Sendable {
    let llm: LLMClient
    let prompts: PromptLibrary
    let store: MemoryStore
    let writer: MemoryWriter

    public init(llm: LLMClient, prompts: PromptLibrary, store: MemoryStore, writer: MemoryWriter? = nil) {
        self.llm = llm
        self.prompts = prompts
        self.store = store
        self.writer = writer ?? MemoryWriter(store: store)
    }

    // MARK: Worth a call?

    /// Words that hint the owner said something about themselves, their people or their plans.
    static let personalCues: Set<String> = [
        "i", "i'm", "im", "i've", "ive", "i'll", "i'd", "me", "my", "mine", "myself", "we", "our", "us",
        "remember", "birthday", "anniversary", "prefer", "favourite", "favorite", "love", "hate", "usually", "always",
        "never", "wife", "husband", "mom", "mum", "dad", "papa", "maa", "sister", "brother", "friend", "boss", "girlfriend",
        "boyfriend", "deadline", "exam", "appointment", "meeting", "tomorrow", "tonight", "kal", "yaad",
        "mera", "meri", "mere", "mujhe", "main", "mai", "hum", "hamara", "hamari", "humara",
        "मेरा", "मेरी", "मेरे", "मुझे", "मैं", "हम", "हमारा", "हमारी", "याद", "कल",
    ]

    /// False for a short session of plain commands and small talk ("open FaceTime", "how are you?"): nothing to
    /// remember, so no extraction call (about a third of sessions). Anything longer, or personal, is extracted.
    public static func worthExtracting(_ turns: [MemoryTurn], explicitRemember: Bool) -> Bool {
        if explicitRemember { return true }
        let said = turns.filter { $0.role == .user }.map(\.text)
        guard !said.isEmpty else { return false }
        if said.count > 3 { return true }
        for text in said {
            let words = text.lowercased().split { !($0.isLetter || $0.isNumber || $0 == "'" || $0 == "’") }
                .map { $0.replacingOccurrences(of: "’", with: "'") }
            if words.count > 12 || words.contains(where: personalCues.contains) { return true }
        }
        return false
    }

    // MARK: Wire format (what the model returns)

    struct Wire: Codable, Sendable {
        struct EpisodeW: Codable, Sendable {
            var summary: String
            var topics: [String]
            var people: [String]
            var decisions: [String]?
            var outcome: String?
            var importance: Double
        }
        struct FactW: Codable, Sendable {
            var subject: String?
            var predicate: String
            var object: String?
            var text: String
            var type: String
            var sensitivity: String
            var confidence: Double
            var importance: Double
        }
        struct UpdateW: Codable, Sendable {
            var fact_id: Int64
            var new_text: String
            var reason: String
        }
        struct LoopW: Codable, Sendable {
            var text: String
            var owner_side: String
            var due: String?
            var counterpart: String?
        }
        var episode: EpisodeW?
        var facts: [FactW]
        var updates: [UpdateW]
        var open_loops: [LoopW]
        var closed_loops: [Int64]
    }

    static let schema: JSONSchema = .object([
        .init(
            "episode",
            .nullable(
                .object([
                    .init("summary", .string()), .init("topics", .array(items: .string())),
                    .init("people", .array(items: .string())), .init("decisions", .array(items: .string())),
                    .init("outcome", .string(enumValues: ["done", "partial", "failed", "chat"])),
                    .init("importance", .number(minimum: 0, maximum: 1)),
                ]))),
        .init(
            "facts",
            .array(
                items: .object([
                    .init("subject", .nullable(.string())), .init("predicate", .string()), .init("object", .nullable(.string())),
                    .init("text", .string()), .init("type", .string(enumValues: FactType.allCases.map(\.rawValue))),
                    .init("sensitivity", .string(enumValues: ["normal", "personal", "sensitive"])),
                    .init("confidence", .number(minimum: 0, maximum: 1)), .init("importance", .number(minimum: 0, maximum: 1)),
                ]))),
        .init(
            "updates",
            .array(items: .object([.init("fact_id", .integer()), .init("new_text", .string()), .init("reason", .string())]))),
        .init(
            "open_loops",
            .array(
                items: .object([
                    .init("text", .string()), .init("owner_side", .string(enumValues: ["me", "them"])),
                    .init("due", .nullable(.string(description: "YYYY-MM-DD"))), .init("counterpart", .nullable(.string())),
                ]))),
        .init("closed_loops", .array(items: .integer())),
    ])

    /// Runs extraction and writes the result. Returns the fact IDs written.
    @discardableResult
    public func extract(
        turns: [MemoryTurn], masker: Masker, ownerName: String, sessionID: String?, startedAt: Date, endedAt: Date,
        explicitRemember: Bool, today: Date, taskID: String? = nil
    ) async throws -> [Int64] {
        let spoken = turns.filter { $0.role != .tool || !$0.text.isEmpty }
        guard spoken.contains(where: { $0.role == .user }) else { return [] }
        let conversation = spoken.map { t -> String in
            let who = t.role == .user ? ownerName : t.role == .assistant ? "Omi" : "Tool"
            return "\(who): " + masker.mask(t.text, dataClass: .c2, sensitiveAllowed: true).text
        }.joined(separator: "\n")
        let userText = turns.filter { $0.role == .user }.map(\.text).joined(separator: " ")
        let related = (try? await store.searchFacts(userText, limit: 15)) ?? []
        let known = related.isEmpty
            ? "(nothing yet)"
            : related.map { "- [id \($0.0.id)] " + masker.mask($0.0.text, dataClass: .c2, sensitiveAllowed: true).text }
                .joined(separator: "\n")
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = TimeZone(identifier: "Asia/Kolkata")
        let prompt = try prompts.render(
            .memoryExtract, ["owner_name": ownerName, "related_facts": known, "date": f.string(from: today), "turns": conversation])
        let wire = try await llm.generate(
            Wire.self, schema: Self.schema, job: .extractMemory, messages: [.user(prompt)], name: "memory_extraction",
            maxOutputTokens: 1_500, taskID: taskID, maskedExcerpt: Minimizer.truncate(conversation, max: 400))
        let result = try Self.unmasked(wire, session: masker.session)
        return try await writer.apply(
            result, sessionID: sessionID, startedAt: startedAt, endedAt: endedAt, explicitRemember: explicitRemember)
    }

    /// Maps tokens back: text → real values; subject/counterpart tokens → entity IDs where known.
    static func unmasked(_ w: Wire, session: MaskSession) throws -> ExtractionResult {
        func ref(_ s: String?) -> String? {
            guard let s = s?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
            if s.lowercased() == "owner" { return nil }
            if let r = try? session.resolveReference(s) { return r.entityID ?? r.value }
            return session.unmask(s)
        }
        var mirror = w
        mirror.episode = w.episode.map { e in
            var e = e
            e.summary = session.unmask(e.summary)
            e.people = e.people.map(session.unmask)
            e.topics = e.topics.map(session.unmask)
            return e
        }
        mirror.facts = w.facts.compactMap { f in
            guard FactType(rawValue: f.type) != nil, FactSensitivity(rawValue: f.sensitivity) != nil else { return nil }
            var f = f
            f.subject = ref(f.subject)
            f.object = f.object.map(session.unmask)
            f.text = session.unmask(f.text)
            return f
        }
        mirror.updates = w.updates.map { u in
            var u = u
            u.new_text = session.unmask(u.new_text)
            return u
        }
        mirror.open_loops = w.open_loops.map { l in
            var l = l
            l.text = session.unmask(l.text)
            l.counterpart = ref(l.counterpart)
            return l
        }
        // ExtractionResult's memberwise init is internal to OmiMemory; it is Codable with the same field names.
        return try JSONDecoder().decode(ExtractionResult.self, from: JSONEncoder().encode(mirror))
    }
}
