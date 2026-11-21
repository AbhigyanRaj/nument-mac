import Foundation
import GRDB
import OmiFoundation
import OmiLLM
import OmiMemory
import OmiPrivacy
import OmiStore
import Testing

@testable import OmiAgent

/// Phase 1/2: memory is extracted even when the session never ended cleanly, sessions are created once, cancelled
/// steps are closed, and saved facts reach the notebook.
@Suite struct MemoryReliabilityAgentTests {
    static let extraction = """
        {"episode":{"summary":"The owner told me about their repos.","topics":["work"],"people":[],"decisions":[],
        "outcome":"chat","importance":0.6},
        "facts":[{"subject":"owner","predicate":"repo","object":"nument","text":"Works on the nument repo",
        "type":"project","sensitivity":"normal","confidence":0.95,"importance":0.8}],
        "updates":[],"open_loops":[],"closed_loops":[]}
        """

    /// A session from a "previous launch": turns in the database, no episode, never ended.
    func seedPastSession(_ stores: AgentStores, text: String = "I work on the nument repo") async throws -> String {
        let s = try await stores.sessions.start(trigger: .tap)
        try await stores.turns.append(sessionID: s.id, role: .user, text: text)
        try await stores.turns.append(sessionID: s.id, role: .assistant, text: "Nice, noted.")
        return s.id
    }

    @Test func backfillExtractsPastSessionsFromStoredTurns() async throws {
        let db = try OmiDatabase.inMemory()
        let store = MemoryStore(db)
        let stores = AgentStores(database: db)
        let pastID = try await seedPastSession(stores)
        let h = try Harness.make([.events(text(Self.extraction))], services: ToolServices(claudeCode: nil, memory: store), stores: stores)

        #expect(try await stores.sessions.extractionBacklog() == 1)
        let done = await h.runtime.extractPendingSessions(spacing: .zero)
        #expect(done == 1)
        #expect(try await store.allActiveFacts().map(\.text) == ["Works on the nument repo"])
        let session = try #require(try await stores.sessions.fetch(pastID))
        #expect(session.episodeExtracted && session.endedAt != nil)
        #expect(try await stores.sessions.extractionBacklog() == 0)
        #expect(try await store.hasEpisode(sessionID: pastID))
        // The stored turns were sent (masked) to the extractor.
        let prompt = try #require(h.provider.captured.first?.messages.last?.text)
        #expect(prompt.contains("nument repo") && prompt.contains("Nice, noted."))
        // Nothing left: a second run makes no request.
        #expect(await h.runtime.extractPendingSessions(spacing: .zero) == 0)
        #expect(h.provider.callCount == 1)
    }

    @Test func failedExtractionStaysPendingAndIsRetried() async throws {
        let db = try OmiDatabase.inMemory()
        let store = MemoryStore(db)
        let stores = AgentStores(database: db)
        _ = try await seedPastSession(stores)
        let h = try Harness.make(
            [.events(text("this is not JSON")), .events(text(Self.extraction))],
            services: ToolServices(claudeCode: nil, memory: store), stores: stores)
        #expect(await h.runtime.extractPendingSessions(spacing: .zero) == 0)
        #expect(try await stores.sessions.extractionBacklog() == 1)
        #expect(await h.runtime.extractPendingSessions(spacing: .zero) == 1)
        #expect(try await stores.sessions.extractionBacklog() == 0)
        #expect(try await store.allActiveFacts().count == 1)
    }

    @Test func alreadyExtractedSessionIsOnlyMarked() async throws {
        let db = try OmiDatabase.inMemory()
        let store = MemoryStore(db)
        let stores = AgentStores(database: db)
        let id = try await seedPastSession(stores)
        try await db.writer.write { db in
            try db.execute(sql: "INSERT INTO episode (id, session_id, started_at, ended_at, summary) VALUES ('e1', ?, 0, 0, 'done before')",
                           arguments: [id])
        }
        let h = try Harness.make([], services: ToolServices(claudeCode: nil, memory: store), stores: stores)
        _ = await h.runtime.extractPendingSessions(spacing: .zero)
        #expect(h.provider.callCount == 0)
        #expect(try await stores.sessions.extractionBacklog() == 0)
    }

    @Test func extractNowEndsAndExtractsTheOpenSession() async throws {
        let db = try OmiDatabase.inMemory()
        let store = MemoryStore(db)
        let stores = AgentStores(database: db)
        let h = try Harness.make([.events(text("Nice.")), .events(text(Self.extraction))],
                                 services: ToolServices(claudeCode: nil, memory: store), stores: stores)
        _ = await h.run("I work on the nument repo")
        let id = try #require(await h.runtime.currentSessionID)
        #expect(await h.runtime.extractNow() == 1)
        #expect(try await stores.sessions.fetch(id)?.endedAt != nil)
        #expect(try await stores.sessions.fetch(id)?.episodeExtracted == true)
        #expect(await h.runtime.currentSessionID == nil)
    }

    @Test func emptySessionIsNotKept() async throws {
        let db = try OmiDatabase.inMemory()
        let stores = AgentStores(database: db)
        let h = try Harness.make([], stores: stores)
        let id = await h.runtime.startSession()
        #expect(!id.isEmpty)
        _ = await h.runtime.endSession()
        #expect(try await stores.sessions.fetch(id) == nil)
    }

    @Test func concurrentSessionStartsCreateOneSession() async throws {
        let db = try OmiDatabase.inMemory()
        let stores = AgentStores(database: db)
        let h = try Harness.make([.events(text("Hi."))], stores: stores)
        let runtime = h.runtime
        let ids = await withTaskGroup(of: String.self) { group in
            for _ in 0..<8 { group.addTask { await runtime.startSession(trigger: .tap) } }
            var out: [String] = []
            for await id in group { out.append(id) }
            return out
        }
        _ = await h.run("hello there")
        #expect(Set(ids).count == 1)
        #expect(try await stores.sessions.recent().count == 1)
        let turns = try await stores.turns.turns(sessionID: try #require(ids.first))
        #expect(turns.map(\.role) == [.user, .assistant])
    }

    @Test func cancelledStepIsClosedInTheDatabase() async throws {
        let db = try OmiDatabase.inMemory()
        let stores = AgentStores(database: db)
        let h = try Harness.make([.events(call("test.slow", "{}")), .events(text("Done."))], stores: stores)
        var events: [AgentEvent] = []
        for await e in await h.runtime.handle(AgentInput("do the slow thing")) {
            events.append(e)
            if case .stepStarted = e {
                try await Task.sleep(for: .milliseconds(50))
                await h.runtime.cancel()
            }
        }
        #expect(events.outcome?.status == .cancelled)
        #expect(events.finishedSteps.map(\.status) == [.cancelled])
        let taskID = try #require(events.outcome?.taskID)
        #expect(try await stores.tasks.steps(taskID: taskID).map(\.status) == ["cancelled"])
        #expect(try await stores.tasks.fetch(taskID)?.status == .cancelled)
        let stuck = try await stores.tasks.stuckCounts()
        #expect(stuck.tasks == 0 && stuck.steps == 0)
    }

    @Test func savedFactIsTypedAndShowsInTheNextNotebook() async throws {
        let db = try OmiDatabase.inMemory()
        let store = MemoryStore(db)
        let h = try Harness.make(
            [
                .events(text("Hi.")),
                .events(call("memory.save", #"{"text":"Likes filter coffee in the morning"}"#)),
                .events(text("Got it.")),
                .events(text("Filter coffee.")),
            ],
            services: ToolServices(claudeCode: nil, memory: store), stores: AgentStores(database: db))
        _ = await h.run("hi")   // fills the notebook cache before the save
        _ = await h.run("remember that I like filter coffee in the morning")
        let saved = try #require(try await store.allActiveFacts().first)
        #expect(saved.type == .preference && saved.isOwnerSaved)
        _ = await h.run("what do I drink in the morning?")
        let last = try #require(h.provider.captured.last)
        let about = last.messages.first { $0.text.hasPrefix("## About") }?.text ?? ""
        #expect(about.contains("Likes filter coffee"))
    }

    @Test func memoryRecallBudgetAndChatMemories() {
        #expect(AgentConfiguration(ownerName: "A").recallBudget == .milliseconds(250))
        #expect(ContextBudgets.chat.memories >= 400)
        #expect(CoreTools.savedFactType("Priya is my sister") == .personInfo)
        #expect(CoreTools.savedFactType("I like window seats") == .preference)
    }
}
