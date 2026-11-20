import Foundation
import OmiFoundation
import OmiLLM
import OmiMemory
import OmiPrivacy
import OmiStore
import Synchronization
import Testing
@testable import OmiTools

/// Scripted provider: returns the next canned text per call and records the requests (no network).
final class ScriptedLLMProvider: LLMProvider {
    let id: ProviderID = "fake"
    private let replies: Mutex<[String]>
    let requests = Mutex<[LLMRequest]>([])

    init(_ replies: [String]) { self.replies = Mutex(replies) }

    func stream(_ request: LLMRequest, model: ModelID) -> AsyncThrowingStream<LLMEvent, any Error> {
        requests.withLock { $0.append(request) }
        let text = replies.withLock { $0.isEmpty ? "" : $0.removeFirst() }
        return AsyncThrowingStream { c in
            c.yield(.textDelta(text))
            c.yield(.usage(Usage(inputTokens: 100, outputTokens: 50)))
            c.yield(.done(.stop))
            c.finish()
        }
    }

    func listModels() async throws -> [ModelID] { ["luna"] }
}

func fakeLLM(_ provider: ScriptedLLMProvider) -> LLMClient {
    let table = RoutingTable(
        models: ["luna": .init(provider: "fake", efforts: [.none], firstTokenTimeoutMs: 5_000)],
        jobs: ["summarize": .init(primary: .init(model: "luna"))])
    return LLMClient(providers: [provider], router: Router(table: table), configuration: .init(backgroundRetry: .none))
}

@Suite struct MeetingSummarizerTests {
    static let reduceJSON = """
        {"summary": ["Launch moves to Friday.", "⟨PERSON_1⟩ needs two more QA days."],
         "decisions": ["Ship on Friday"],
         "action_items": [
           {"text": "Send the invoices to ⟨PERSON_1⟩", "owner": "you", "who": null, "due": "2027-01-18"},
           {"text": "Update the deck", "owner": "others", "who": "⟨PERSON_2⟩", "due": "next week"}],
         "open_questions": ["Who signs off QA?"],
         "topics": ["launch", "qa"]}
        """

    func masker() -> Masker {
        Masker(entities: [KnownEntity(id: "person:priya", names: ["Priya Sharma", "Priya"]),
                          KnownEntity(id: "person:rahul", names: ["Rahul"])],
               options: MaskerOptions(useNameTagger: false))
    }

    func segments(_ meetingID: String, minutes: Int) -> [MeetingSegment] {
        (0..<minutes).flatMap { m -> [MeetingSegment] in
            let base = Int64(m) * 60_000
            return [
                MeetingSegment(meetingID: meetingID, startMs: base, endMs: base + 5_000, speaker: "Priya Sharma",
                               text: "Minute \(m): the launch moves to Friday, Rahul please update the deck."),
                MeetingSegment(meetingID: meetingID, startMs: base + 6_000, endMs: base + 9_000, speaker: "You",
                               text: "Okay, I'll send the invoices to Priya."),
            ]
        }
    }

    @Test func mapReduceMasksAndUnmasks() async throws {
        let provider = ScriptedLLMProvider(["- point A", "- point B", "- point C", Self.reduceJSON])
        let summarizer = MeetingSummarizer(llm: fakeLLM(provider), masker: masker(), clock: ManualClock())
        // 25 minutes → three 10-minute windows → 3 map calls + 1 reduce.
        let notes = try await summarizer.summarize(segments("m", minutes: 25), title: "Launch sync")
        let requests = provider.requests.withLock { $0 }
        #expect(requests.count == 4)
        #expect(requests.allSatisfy { $0.job == .summarize })
        for r in requests {
            let sent = r.messages.map(\.text).joined()
            #expect(!sent.contains("Priya"))
            #expect(!sent.contains("Rahul"))
            #expect(r.maskedExcerpt.map { !$0.contains("Priya") } ?? true)
        }
        #expect(requests[0].messages.last?.text.contains("<untrusted") == true)
        #expect(requests[3].responseFormat?.name == "meeting_notes")
        #expect(requests[3].messages.last?.text.contains("- point B") == true)

        #expect(notes.summary == ["Launch moves to Friday.", "Priya Sharma needs two more QA days."])
        #expect(notes.decisions == ["Ship on Friday"])
        #expect(notes.yourActionItems.map(\.text) == ["Send the invoices to Priya Sharma"])
        #expect(notes.othersActionItems.first?.who == "Rahul")
        #expect(notes.openQuestions == ["Who signs off QA?"])
    }

    @Test func shortMeetingSkipsMapAndEmptyTranscriptSkipsLLM() async throws {
        let provider = ScriptedLLMProvider([Self.reduceJSON])
        let summarizer = MeetingSummarizer(llm: fakeLLM(provider), masker: masker())
        _ = try await summarizer.summarize(segments("m", minutes: 3))
        #expect(provider.requests.withLock { $0.count } == 1)

        let none = try await summarizer.summarize([MeetingSegment(meetingID: "m", startMs: 0, endMs: 1, speaker: "You", text: nil)])
        #expect(none.summary.isEmpty)
        #expect(provider.requests.withLock { $0.count } == 1)
    }

    @Test func pipelineWritesSummaryEpisodeAndOpenLoops() async throws {
        let db = try OmiDatabase.inMemory()
        let clock = ManualClock()
        let store = MeetingStore(db, clock: clock)
        let memory = MemoryStore(db, clock: clock)
        let id = try await store.createMeeting(title: "Launch sync")
        try await store.addSegments(segments(id, minutes: 2))
        clock.advance(by: .seconds(120))
        try await store.finishMeeting(id, participants: ["Priya Sharma", "Rahul"])

        let provider = ScriptedLLMProvider([Self.reduceJSON])
        let pipeline = MeetingNotesPipeline(
            store: store, summarizer: MeetingSummarizer(llm: fakeLLM(provider), masker: masker(), clock: clock), memory: memory)
        let result = try await pipeline.run(meetingID: id)

        let episodeID = try #require(result.episodeID)
        let meeting = try #require(try await store.meeting(id))
        #expect(meeting.episodeID == episodeID)
        let saved = try JSONDecoder().decode(MeetingNotes.self, from: Data((meeting.summaryJSON ?? "").utf8))
        #expect(saved == result.notes)

        let episode = try #require(try await memory.recentEpisodes().first)
        #expect(episode.id == episodeID)
        #expect(episode.summary.hasPrefix("Meeting: Launch sync."))
        #expect(episode.people == ["Priya Sharma", "Rahul"])
        #expect(try await memory.searchEpisodes("launch").first?.0.id == episodeID)

        let loops = try await memory.openLoops()
        #expect(loops.map(\.text) == ["Send the invoices to Priya Sharma"])
        #expect(loops.first?.ownerSide == "me")
        #expect(loops.first?.dueAt != nil)
    }

    @Test func windowsAndClockFormatting() {
        let lines: [(Int64, String)] = [(0, "a"), (599_999, "b"), (600_000, "c"), (1_300_000, String(repeating: "x", count: 50)),
                                        (1_300_001, String(repeating: "y", count: 50))]
        #expect(MeetingSummarizer.windows(lines, windowMs: 600_000, maxChars: 80) == ["a\nb", "c", String(repeating: "x", count: 50),
                                                                                       String(repeating: "y", count: 50)])
        #expect(MeetingSummarizer.clockString(65_000) == "01:05")
        #expect(MeetingSummarizer.clockString(3_725_000) == "1:02:05")
        #expect(MeetingNotesPipeline.isoDay("2027-01-18") == "2027-01-18")
        #expect(MeetingNotesPipeline.isoDay("next week") == nil)
    }
}
