import Foundation
import OmiFoundation
import OmiLLM
import OmiMemory
import OmiStore
import Testing

@testable import OmiAgent

/// Phase 8 fault injection: an AI provider outage, a cancel in the middle of a step and a quit during memory
/// extraction must each leave no stuck rows, and the owner hears a clear line.
@Suite struct FaultInjectionTests {
    static let unavailable = LLMError.http(status: 503, message: "upstream unavailable", retryAfter: nil)

    @Test func providerOutageMidTurnSaysSoAndLeavesNoStuckRows() async throws {
        let db = try OmiDatabase.inMemory()
        let stores = AgentStores(database: db)
        // One tool step works, then every call to the provider fails with 503 (first try and both retries).
        let h = try Harness.make(
            [.events(call("test.lookup", #"{"q":"weather"}"#)), .failure(Self.unavailable), .failure(Self.unavailable),
             .failure(Self.unavailable), .failure(Self.unavailable)],
            stores: stores)
        let events = await h.run("look up the weather and tell me")
        let outcome = try #require(events.outcome)
        #expect(outcome.status == .failed)
        let errorEvent = events.compactMap { e -> (String, String)? in
            if case .error(let code, let message) = e { return (code, message) } else { return nil }
        }.first
        let (code, message) = try #require(errorEvent)
        #expect(code.hasPrefix("LLM"))
        #expect(!message.isEmpty && !message.contains("503") && !message.contains("upstream"))
        #expect(events.spoken.contains(message))   // said out loud, not only shown
        let taskID = try #require(outcome.taskID)
        #expect(try await stores.tasks.fetch(taskID)?.status == .failed)
        #expect(try await stores.tasks.steps(taskID: taskID).map(\.status) == ["done"])
        let stuck = try await stores.tasks.stuckCounts()
        #expect(stuck.tasks == 0 && stuck.steps == 0)
    }

    @Test func cancelDuringTheSecondStepClosesItsRow() async throws {
        let db = try OmiDatabase.inMemory()
        let stores = AgentStores(database: db)
        let h = try Harness.make(
            [.events(call("test.lookup", #"{"q":"repo"}"#)), .events(call("test.slow", "{}", id: "c2")), .events(text("Done."))],
            stores: stores)
        var events: [AgentEvent] = []
        for await e in await h.runtime.handle(AgentInput("find the repo, then build it")) {
            events.append(e)
            if case .stepStarted(let step) = e, step.tool == "test.slow" {
                try await Task.sleep(for: .milliseconds(50))
                await h.runtime.cancel()
            }
        }
        #expect(events.outcome?.status == .cancelled)
        #expect(h.log.cancelled.withLock { $0 })   // the running tool really stopped
        let taskID = try #require(events.outcome?.taskID)
        #expect(try await stores.tasks.steps(taskID: taskID).map(\.status) == ["done", "cancelled"])
        #expect(try await stores.tasks.fetch(taskID)?.status == .cancelled)
        let stuck = try await stores.tasks.stuckCounts()
        #expect(stuck.tasks == 0 && stuck.steps == 0)
    }

    @Test func quitDuringExtractionKeepsTheSessionPendingForTheBackfill() async throws {
        let db = try OmiDatabase.inMemory()
        let store = MemoryStore(db)
        let stores = AgentStores(database: db)
        // This launch: the reply works, then the extraction call hangs and the app quits under it.
        let first = try Harness.make([.events(text("Nice.")), .hang], services: ToolServices(claudeCode: nil, memory: store), stores: stores)
        _ = await first.run("I work on the nument repo")
        let sessionID = try #require(await first.runtime.currentSessionID)
        let runtime = first.runtime
        // applicationWillTerminate starts the extraction; the process is gone 3 s later, mid-call. What's on disk at
        // that moment is what the next launch sees.
        let quitting = Task { await runtime.extractNow() }
        defer { quitting.cancel() }
        try await Task.sleep(for: .milliseconds(300))
        let session = try #require(try await stores.sessions.fetch(sessionID))
        #expect(session.endedAt != nil && !session.episodeExtracted)
        #expect(try await stores.sessions.extractionBacklog() == 1)
        #expect(try await store.allActiveFacts().isEmpty)
        let stuck = try await stores.tasks.stuckCounts()
        #expect(stuck.tasks == 0 && stuck.steps == 0)

        // Next launch: the backfill extracts it from the stored turns.
        let next = try Harness.make([.events(text(MemoryReliabilityAgentTests.extraction))],
                                    services: ToolServices(claudeCode: nil, memory: store), stores: stores)
        #expect(await next.runtime.extractPendingSessions(spacing: .zero) == 1)
        #expect(try await stores.sessions.extractionBacklog() == 0)
        #expect(try await stores.sessions.fetch(sessionID)?.episodeExtracted == true)
        #expect(try await store.allActiveFacts().map(\.text) == ["Works on the nument repo"])
    }
}
