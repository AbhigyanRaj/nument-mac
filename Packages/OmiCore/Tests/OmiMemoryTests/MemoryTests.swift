import Foundation
import OmiFoundation
import OmiStore
import Testing
@testable import OmiMemory

private struct FakeEmbedder: Embedder {
    let modelID = "fake"
    // Bag-of-words hashing embedder: good enough to test the plumbing.
    func embed(_ texts: [String]) async throws -> [[Float]] {
        texts.map { t in
            var v = [Float](repeating: 0, count: 64)
            for w in t.lowercased().split(whereSeparator: { !$0.isLetter }) { v[abs(w.hashValue) % 64] += 1 }
            return VectorIndex.normalize(v)
        }
    }
}

@Suite struct MemoryTests {
    func makeStore() throws -> (MemoryStore, ManualClock) {
        let clock = ManualClock(now: Date(timeIntervalSince1970: 1_790_000_000))
        return (MemoryStore(try OmiDatabase.inMemory(), clock: clock), clock)
    }

    @Test func rememberRecallAcrossDays() async throws {
        let (store, clock) = try makeStore()
        let writer = MemoryWriter(store: store)
        let r = ExtractionResult(
            episode: .init(summary: "Talked about Sukku's birthday plans", topics: ["birthday"], people: ["sukku"], outcome: "chat", importance: 0.6),
            facts: [FactDraft(subject: "person:sukku", predicate: "birthday", object: "3 March", text: "Sukku's birthday is on 3 March",
                              type: .personInfo, confidence: 0.95, importance: 0.8)],
            updates: [], open_loops: [], closed_loops: [])
        _ = try await writer.apply(r, sessionID: nil, startedAt: clock.now, endedAt: clock.now, explicitRemember: false)
        clock.advance(by: .seconds(20 * 86_400))
        let recall = Recall(store: store, embedder: nil, factIndex: VectorIndex(), clock: clock)
        let items = try await recall.recall(RecallQuery(text: "when is Sukku's birthday?", entityIDs: ["person:sukku"]))
        #expect(items.first?.text.contains("3 March") == true)
    }

    @Test func newerFactSupersedesOlder() async throws {
        let (store, _) = try makeStore()
        let w = MemoryWriter(store: store)
        func lives(_ city: String) -> ExtractionResult {
            .init(episode: nil, facts: [FactDraft(predicate: "lives_in", object: city, text: "Lives in \(city)", type: .profile, importance: 0.8)],
                  updates: [], open_loops: [], closed_loops: [])
        }
        _ = try await w.apply(lives("Gurgaon"), sessionID: nil, startedAt: Date(), endedAt: Date(), explicitRemember: false)
        _ = try await w.apply(lives("Delhi"), sessionID: nil, startedAt: Date(), endedAt: Date(), explicitRemember: false)
        let active = try await store.activeFacts(subject: nil, predicate: "lives_in")
        #expect(active.map(\.text) == ["Lives in Delhi"])
    }

    @Test func duplicatesReinforceInsteadOfInsert() async throws {
        let (store, _) = try makeStore()
        let w = MemoryWriter(store: store)
        let r = ExtractionResult(episode: nil, facts: [FactDraft(predicate: "likes", object: "lo-fi", text: "Likes lo-fi while coding", type: .preference)],
                                 updates: [], open_loops: [], closed_loops: [])
        _ = try await w.apply(r, sessionID: nil, startedAt: Date(), endedAt: Date(), explicitRemember: false)
        _ = try await w.apply(r, sessionID: nil, startedAt: Date(), endedAt: Date(), explicitRemember: false)
        let all = try await store.allActiveFacts()
        #expect(all.count == 1)
        #expect(all.first?.useCount == 1)
    }

    @Test func secretsAndUnconsentedSensitiveAreNeverStored() async throws {
        let (store, _) = try makeStore()
        let w = MemoryWriter(store: store)
        let r = ExtractionResult(episode: nil, facts: [
            FactDraft(predicate: "otp", text: "My OTP is 482913 for the bank login", importance: 0.9),
            FactDraft(predicate: "card", text: "Card number 4111 1111 1111 1111", importance: 0.9),
            FactDraft(predicate: "health", text: "Has a knee injury", sensitivity: .sensitive, importance: 0.9),
        ], updates: [], open_loops: [], closed_loops: [])
        _ = try await w.apply(r, sessionID: nil, startedAt: Date(), endedAt: Date(), explicitRemember: false)
        #expect(try await store.allActiveFacts().isEmpty)
        _ = try await w.apply(.init(episode: nil, facts: [r.facts[2]], updates: [], open_loops: [], closed_loops: []),
                              sessionID: nil, startedAt: Date(), endedAt: Date(), explicitRemember: true)
        #expect(try await store.allActiveFacts().count == 1)
    }

    @Test func openLoopsSurfaceForTheirPerson() async throws {
        let (store, clock) = try makeStore()
        try await store.addOpenLoop(text: "Send Q4 invoices to Rahul", counterpart: "person:rahul", dueAt: clock.now.addingTimeInterval(86_400))
        let recall = Recall(store: store, embedder: nil, factIndex: VectorIndex(), clock: clock)
        let items = try await recall.recall(RecallQuery(text: "message Rahul", entityIDs: ["person:rahul"]))
        #expect(items.contains { $0.kind == .openLoop && $0.text.contains("invoices") })
    }

    @Test func semanticRecallViaVectors() async throws {
        let (store, clock) = try makeStore()
        let id = try await store.insertFact(FactDraft(predicate: "trip", text: "Booked a flight to BLR on Friday", type: .plan), tentative: false)
        let emb = FakeEmbedder()
        let idx = VectorIndex()
        idx.upsert(String(id), try await emb.embed(["Booked a flight to BLR on Friday"])[0])
        let recall = Recall(store: store, embedder: emb, factIndex: idx, clock: clock)
        let items = try await recall.recall(RecallQuery(text: "flight friday"))
        #expect(items.first?.id == String(id))
    }

    @Test func workingMemoryKeepsWindowAndEntities() async {
        let wm = WorkingMemory(maxTurns: 3)
        for i in 1...5 { await wm.append(MemoryTurn(.user, "turn \(i)")) }
        #expect(await wm.turns.map(\.text) == ["turn 3", "turn 4", "turn 5"])
        #expect(await wm.summary.contains("turn 1"))
        await wm.mention(RecentEntity(ref: "person:rahul", label: "Rahul Mehta"))
        await wm.mention(RecentEntity(ref: "file:/x.pdf", label: "invoice.pdf"))
        #expect(await wm.render().contains("e1 invoice.pdf"))
    }

    @Test func coreNotebookRespectsQuotasAndPins() {
        let now = Date()
        func f(_ id: Int64, _ t: FactType, pinned: Bool = false, tentative: Bool = false) -> Fact {
            Fact(id: id, subject: nil, predicate: "p", object: nil, text: "fact \(id)", type: t, sensitivity: .normal, confidence: 0.9,
                 importance: 0.5, tentative: tentative, sourceEpisode: nil, createdAt: now, lastUsedAt: nil, useCount: 0, pinned: pinned)
        }
        let facts = (1...30).map { f(Int64($0), .project) } + [f(100, .other, pinned: true), f(101, .profile, tentative: true)]
        let chosen = CoreNotebook.select(facts, now: now)
        #expect(chosen.contains { $0.id == 100 })
        #expect(!chosen.contains { $0.id == 101 })
        #expect(chosen.filter { $0.type == .project }.count == 8)
    }
}
