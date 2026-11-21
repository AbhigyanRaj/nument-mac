import Foundation
import GRDB
import OmiFoundation
import OmiStore
import Testing
@testable import OmiMemory

@Suite struct MemoryReliabilityTests {
    func makeStore() throws -> (MemoryStore, OmiDatabase, ManualClock) {
        let clock = ManualClock(now: Date(timeIntervalSince1970: 1_790_000_000))
        let db = try OmiDatabase.inMemory()
        return (MemoryStore(db, clock: clock), db, clock)
    }

    func facts(_ drafts: FactDraft...) -> ExtractionResult {
        ExtractionResult(episode: nil, facts: drafts, updates: [], open_loops: [], closed_loops: [])
    }

    // MARK: write policy

    @Test func multiValuedPredicatesCoexist() async throws {
        let (store, _, _) = try makeStore()
        let w = MemoryWriter(store: store)
        _ = try await w.apply(facts(FactDraft(predicate: "repo", object: "nument", text: "Works on the nument repo", type: .project)),
                              sessionID: nil, startedAt: Date(), endedAt: Date(), explicitRemember: false)
        _ = try await w.apply(facts(FactDraft(predicate: "repo", object: "Voicely", text: "Works on the Voicely repo", type: .project)),
                              sessionID: nil, startedAt: Date(), endedAt: Date(), explicitRemember: false)
        let repos = try await store.activeFacts(subject: nil, predicate: "repo").map(\.text).sorted()
        #expect(repos == ["Works on the Voicely repo", "Works on the nument repo"])
    }

    @Test func singleValuedPredicatesSupersedeAndUpdatesStillReplace() async throws {
        let (store, _, _) = try makeStore()
        let w = MemoryWriter(store: store)
        _ = try await w.apply(facts(FactDraft(predicate: "Works At", object: "TCS", text: "Works at TCS", type: .profile, importance: 0.8)),
                              sessionID: nil, startedAt: Date(), endedAt: Date(), explicitRemember: false)
        _ = try await w.apply(facts(FactDraft(predicate: "Works At", object: "Omi", text: "Works at Omi", type: .profile, importance: 0.8)),
                              sessionID: nil, startedAt: Date(), endedAt: Date(), explicitRemember: false)
        #expect(try await store.activeFacts(subject: nil, predicate: "Works At").map(\.text) == ["Works at Omi"])

        // An explicit update from the extractor replaces even a multi-valued fact.
        let likes = try await store.insertFact(FactDraft(predicate: "likes", text: "Likes lo-fi", type: .preference), tentative: false)
        let update = ExtractionResult(episode: nil, facts: [], updates: [.init(fact_id: likes, new_text: "Likes jazz now", reason: "changed")],
                                      open_loops: [], closed_loops: [])
        _ = try await w.apply(update, sessionID: nil, startedAt: Date(), endedAt: Date(), explicitRemember: false)
        #expect(try await store.activeFacts(subject: nil, predicate: "likes").map(\.text) == ["Likes jazz now"])
    }

    @Test func predicateNormalization() {
        #expect(WritePolicy.normalizePredicate("Lives In") == "lives_in")
        #expect(WritePolicy.normalizePredicate("livesIn") == "lives_in")
        #expect(WritePolicy.normalizePredicate("job-title") == "job_title")
        #expect(WritePolicy.isSingleValued("birthday"))
        #expect(!WritePolicy.isSingleValued("repo"))
        #expect(!WritePolicy.isSingleValued("friend"))
    }

    // MARK: store

    @Test func forgottenFactsAreGoneButSupersededHistoryStays() async throws {
        let (store, _, _) = try makeStore()
        let a = try await store.insertFact(FactDraft(predicate: "city", text: "Lives in Pune"), tentative: false)
        let b = try await store.supersede(a, with: FactDraft(predicate: "city", text: "Lives in Delhi"), reason: "moved", sourceEpisode: nil)
        #expect(try await store.fact(a) != nil)   // history keeps the old one
        #expect(try await store.activeFacts(ids: [a, b]).map(\.id) == [b])
        try await store.forget(b)
        #expect(try await store.fact(b) == nil)
        #expect(try await store.activeFacts(ids: [a, b]).isEmpty)
    }

    @Test func peopleGetContactAndAliasRows() async throws {
        let (store, db, clock) = try makeStore()
        let w = MemoryWriter(store: store)
        let r = ExtractionResult(
            episode: .init(summary: "We talked about Sukku's trip.", topics: ["trip"], people: ["Sukku"], outcome: "chat", importance: 0.5),
            facts: [FactDraft(subject: "Priya Sharma", predicate: "relationship", object: "sister", text: "Priya Sharma is my sister",
                              type: .relationship, importance: 0.8)],
            updates: [], open_loops: [], closed_loops: [])
        _ = try await w.apply(r, sessionID: nil, startedAt: clock.now, endedAt: clock.now, explicitRemember: false)
        let fact = try #require(try await store.allActiveFacts().first)
        #expect(fact.subject == "person:priya_sharma")
        let people = try await store.knownPeople()
        #expect(Set(people.flatMap(\.names)) == ["Sukku", "Priya Sharma"])
        #expect(Set(people.map(\.id)) == ["person:sukku", "person:priya_sharma"])
        let aliases = try await db.writer.read { db in try String.fetchSet(db, sql: "SELECT phrase_norm FROM alias") }
        #expect(aliases == ["sukku", "priya sharma", "sister"])
        // A second mention reuses the same contact.
        _ = try await store.rememberPerson(displayName: "Sukku")
        #expect(try await db.writer.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM contact") } == 2)
    }

    @Test func ownerSavedFactsAlwaysReachTheNotebook() async throws {
        let (store, _, clock) = try makeStore()
        // 30 project facts would fill every quota; an owner-saved "other" fact must still make it.
        for i in 0..<30 {
            try await store.insertFact(FactDraft(predicate: "repo", text: "Project \(i)", type: .project, importance: 0.9), tentative: false)
        }
        let saved = try await store.insertFact(
            FactDraft(predicate: Fact.ownerSavedPredicate, text: "Likes filter coffee", type: .other, importance: 0.7), tentative: false)
        let chosen = CoreNotebook.select(try await store.allActiveFacts(), now: clock.now)
        #expect(chosen.contains { $0.id == saved })
        #expect(CoreNotebook.render(chosen).contains("Likes filter coffee"))
    }

    // MARK: turns

    @Test func pastTurnsAreSearchable() async throws {
        let (store, db, clock) = try makeStore()
        let sessions = SessionRepository(db, clock: clock)
        let turns = TurnRepository(db, clock: clock)
        let s = try await sessions.start(trigger: .tap)
        try await turns.append(sessionID: s.id, role: .user, text: "I think the pitch deck needs a pricing slide")
        try await turns.append(sessionID: s.id, role: .assistant, text: "Noted, a pricing slide for the deck.")
        try await turns.append(sessionID: s.id, role: .user, text: "Play some music")
        let hits = try await store.searchTurns("what did I say about the deck", limit: 5)
        #expect(hits.count == 2)
        #expect(hits.contains { $0.0.role == "user" && $0.0.text.contains("pricing slide") })

        let recall = Recall(store: store, embedder: nil, factIndex: VectorIndex(), clock: clock)
        let items = try await recall.recall(RecallQuery(text: "what did I say about the pitch deck", includeTurns: true))
        #expect(items.contains { $0.kind == .turn && $0.text.contains("pricing slide") })
        // Context recall (no includeTurns) stays on facts and episodes.
        #expect(try await recall.recall(RecallQuery(text: "pitch deck")).allSatisfy { $0.kind != .turn })
    }

    // MARK: recall

    @Test func recallUsesPreviousTurnsAndSkipsUnrelatedFacts() async throws {
        let (store, _, clock) = try makeStore()
        try await store.insertFact(FactDraft(predicate: "birthday", text: "Rahul's birthday is on 9 May", type: .personInfo, importance: 0.9), tentative: false)
        try await store.insertFact(FactDraft(predicate: "likes", text: "Likes filter coffee", type: .preference, importance: 0.9), tentative: false)
        let recall = Recall(store: store, embedder: nil, factIndex: VectorIndex(), clock: clock)
        let items = try await recall.recall(RecallQuery(text: "and when is it?", context: ["tell me about Rahul's birthday"]))
        #expect(items.map(\.text) == ["Rahul's birthday is on 9 May"])
    }

    @Test func hindiGlossBridgesToEnglish() {
        #expect(HindiGloss.romanize("मेरी बहन का जन्मदिन कब है") == "meri bahan ka janmadin kab hai")
        let expanded = HindiGloss.expand("meri behen ka birthday kab hai")
        #expect(expanded.contains("sister") && expanded.contains("when"))
        #expect(HindiGloss.forEmbedding("मेरा बॉस कौन है").hasPrefix("my"))
    }

    @Test func hindiQueryFindsEnglishFactByFullTextGloss() async throws {
        let (store, _, clock) = try makeStore()
        try await store.insertFact(FactDraft(predicate: "birthday", text: "My sister's birthday is on 12 March", type: .personInfo), tentative: false)
        try await store.insertFact(FactDraft(predicate: "likes", text: "Likes filter coffee", type: .preference), tentative: false)
        let recall = Recall(store: store, embedder: nil, factIndex: VectorIndex(), clock: clock)
        let items = try await recall.recall(RecallQuery(text: "मेरी बहन का जन्मदिन कब है"))
        #expect(items.first?.text == "My sister's birthday is on 12 March")
    }

    /// Real on-device embeddings: a Hindi or Hinglish question finds the English memory with no shared words.
    /// Skipped on Macs without Apple's sentence embedding model.
    @Test(.enabled(if: AppleEmbedder.make() != nil, "no on-device embedding model on this Mac"))
    func hindiQueryFindsEnglishFactByMeaning() async throws {
        let (store, _, clock) = try makeStore()
        let embedder = try #require(AppleEmbedder.make())
        let texts = [
            "Rahul is my manager", "I like filter coffee", "Meeting with the design team every Monday",
            "I work on the nument repo", "The owner prefers short answers",
        ]
        var ids: [String: Int64] = [:]
        for t in texts { ids[t] = try await store.insertFact(FactDraft(predicate: "note", text: t, type: .preference), tentative: false) }
        let indexer = MemoryIndexer(store: store, embedder: embedder, pause: .zero)
        await indexer.start()
        #expect(indexer.facts.count == texts.count)
        let recall = Recall(store: store, indexer: indexer, clock: clock)

        // "boss" never appears in the facts: only the vectors can connect it to "manager".
        let hindi = try await recall.recall(RecallQuery(text: "मेरा बॉस कौन है"))
        #expect(hindi.first?.id == ids["Rahul is my manager"].map(String.init))
        let hinglish = try await recall.recall(RecallQuery(text: "mujhe kaunsi coffee pasand hai"))
        #expect(hinglish.first?.id == ids["I like filter coffee"].map(String.init))
        let english = try await recall.recall(RecallQuery(text: "who is my boss"))
        #expect(english.first?.id == ids["Rahul is my manager"].map(String.init))

        // Vectors are stored, so a new launch doesn't embed again.
        let again = MemoryIndexer(store: store, embedder: embedder, pause: .zero)
        #expect(await again.catchUp() == 0)
        #expect(again.facts.count == texts.count)
    }

    @Test func indexerEmbedsNewAndDropsForgottenFacts() async throws {
        let (store, _, clock) = try makeStore()
        let indexer = MemoryIndexer(store: store, embedder: HashEmbedder(), pause: .zero)
        await indexer.start()
        let id = try await store.insertFact(FactDraft(predicate: "trip", text: "Booked a flight to BLR on Friday", type: .plan), tentative: false)
        #expect(await indexer.catchUp() == 1)
        let recall = Recall(store: store, indexer: indexer, clock: clock)
        #expect(try await recall.recall(RecallQuery(text: "flight friday")).first?.id == String(id))
        try await store.forget(id)
        _ = await indexer.catchUp()
        #expect(indexer.facts.count == 0)
        #expect(try await recall.recall(RecallQuery(text: "flight friday")).isEmpty)
    }

    @Test func editedFactIsReEmbedded() async throws {
        let (store, _, _) = try makeStore()
        let indexer = MemoryIndexer(store: store, embedder: HashEmbedder(), pause: .zero)
        let id = try await store.insertFact(FactDraft(predicate: "x", text: "Old words", type: .plan), tentative: false)
        #expect(await indexer.catchUp() == 1)
        try await store.editText(id, "New words entirely")
        #expect(try await store.fact(id)?.text == "New words entirely")
        #expect(await indexer.catchUp() == 1)
    }
}

/// Bag-of-words hashing embedder for plumbing tests.
struct HashEmbedder: Embedder {
    let modelID = "hash"
    func embed(_ texts: [String]) async throws -> [[Float]] {
        texts.map { t in
            var v = [Float](repeating: 0, count: 64)
            for w in t.lowercased().split(whereSeparator: { !$0.isLetter }) { v[abs(w.hashValue) % 64] += 1 }
            return VectorIndex.normalize(v)
        }
    }
}
