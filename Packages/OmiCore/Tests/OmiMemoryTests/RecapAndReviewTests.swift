import Foundation
import OmiFoundation
import OmiStore
import Testing
@testable import OmiMemory

/// B3: "what did we talk about…" brings recent episodes; the weekly review lists what was learned.
@Suite struct RecapAndReviewTests {
    let tz = TimeZone(identifier: "Asia/Kolkata")!

    func makeStore(_ now: Date) throws -> (MemoryStore, ManualClock) {
        let clock = ManualClock(now: now)
        return (MemoryStore(try OmiDatabase.inMemory(), clock: clock), clock)
    }

    func episode(_ id: String, _ summary: String, at: Date) -> Episode {
        Episode(id: id, sessionID: nil, startedAt: at, endedAt: at.addingTimeInterval(300), summary: summary, topics: [], people: [],
                importance: 0.4)
    }

    @Test func detectsRecapQuestionsAndTheirPeriod() {
        let now = Date(timeIntervalSince1970: 1_795_000_000)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        let today = cal.startOfDay(for: now)
        let yesterday = ConversationRecap.range(for: "What did we talk about yesterday?", now: now, timeZone: tz)
        #expect(yesterday?.start == cal.date(byAdding: .day, value: -1, to: today))
        #expect(yesterday?.end == today)
        #expect(ConversationRecap.range(for: "humne kal kya baat ki thi?", now: now, timeZone: tz)?.end == today)
        #expect(ConversationRecap.range(for: "what were we discussing earlier", now: now, timeZone: tz)?.start == today)
        let week = ConversationRecap.range(for: "what did we discuss last week", now: now, timeZone: tz)
        #expect(week?.start == cal.date(byAdding: .day, value: -7, to: today))
        #expect(ConversationRecap.range(for: "what's the weather today", now: now, timeZone: tz) == nil)
        #expect(ConversationRecap.range(for: "remind me what we decided", now: now, timeZone: tz) != nil)
    }

    @Test func recapRecallBringsThatDaysEpisodesWithoutMatchingWords() async throws {
        let now = Date(timeIntervalSince1970: 1_795_000_000)
        let (store, clock) = try makeStore(now)
        try await store.insertEpisode(episode("e-old", "Planned the Goa trip budget", at: now.addingTimeInterval(-10 * 86_400)))
        try await store.insertEpisode(episode("e-yday", "Debugged the Omi wake word and picked a new voice", at: now.addingTimeInterval(-86_400)))
        try await store.insertEpisode(episode("e-today", "Chatted about chai", at: now.addingTimeInterval(-600)))
        let recall = Recall(store: store, embedder: nil, factIndex: VectorIndex(), clock: clock)
        let items = try await recall.recall(RecallQuery(text: "what did we talk about yesterday?", now: now, timeZone: tz))
        #expect(items.first?.id == "e-yday")
        #expect(!items.contains { $0.id == "e-old" })
        let recent = try await recall.recall(RecallQuery(text: "what did we talk about?", now: now, timeZone: tz))
        #expect(recent.prefix(2).map(\.id) == ["e-today", "e-yday"])   // newest first
        #expect(recent.contains { $0.id == "e-old" })
    }

    @Test func plainQuestionsDontPullEpisodes() async throws {
        let now = Date(timeIntervalSince1970: 1_795_000_000)
        let (store, clock) = try makeStore(now)
        try await store.insertEpisode(episode("e1", "Debugged the wake word", at: now.addingTimeInterval(-3_600)))
        let recall = Recall(store: store, embedder: nil, factIndex: VectorIndex(), clock: clock)
        #expect(try await recall.recall(RecallQuery(text: "what's my sister's name", now: now)).isEmpty)
    }

    @Test func factsLearnedSinceListsNewAndChangedButNotConfirmed() async throws {
        let start = Date(timeIntervalSince1970: 1_795_000_000)
        let (store, clock) = try makeStore(start)
        let old = try await store.insertFact(FactDraft(predicate: "city", text: "Lives in Delhi", type: .profile), tentative: false)
        clock.advance(by: .seconds(86_400))
        let since = clock.now
        clock.advance(by: .seconds(60))
        let moved = try await store.supersede(old, with: FactDraft(predicate: "city", text: "Lives in Bengaluru", type: .profile),
                                              reason: "moved", sourceEpisode: nil)
        clock.advance(by: .seconds(60))
        let chai = try await store.insertFact(FactDraft(predicate: "likes", text: "Likes masala chai", type: .preference), tentative: true)
        let items = try await store.factsLearned(since: since)
        #expect(items.map(\.fact.id) == [chai, moved])
        #expect(items.first { $0.fact.id == moved }?.previous == "Lives in Delhi")
        #expect(items.first { $0.fact.id == chai }?.previous == nil)
        clock.advance(by: .seconds(60))
        try await store.confirm(chai)
        #expect(try await store.fact(chai)?.tentative == false)
        #expect(try await store.factsLearned(since: since).map(\.fact.id) == [moved])
    }
}
