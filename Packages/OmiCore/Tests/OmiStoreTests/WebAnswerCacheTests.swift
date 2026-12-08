import Foundation
import Testing
@testable import OmiStore

final class Clock: @unchecked Sendable {
    var t = Date(timeIntervalSince1970: 1_000_000)
}

@Suite struct WebAnswerCacheTests {
    @Test func normalizesQueries() {
        #expect(WebAnswerCache.normalize("What's the weather in Delhi?") == "weather delhi")
        #expect(WebAnswerCache.normalize("weather Delhi") == "weather delhi")
        #expect(WebAnswerCache.normalize("Hey Omi, who is the PM of India??") == "who pm india")
        #expect(WebAnswerCache.key(query: "Weather, Delhi!", kind: "auto") == WebAnswerCache.key(query: "weather delhi", kind: nil))
        #expect(WebAnswerCache.key(query: "delhi", kind: "news") != WebAnswerCache.key(query: "delhi", kind: nil))
    }

    @Test func picksTTLs() {
        #expect(WebAnswerCache.ttl(query: "weather in Delhi", kind: nil) == 1800)
        #expect(WebAnswerCache.ttl(query: "news about India", kind: nil) == 900)
        #expect(WebAnswerCache.ttl(query: "who is the founder of Infosys", kind: nil) == 604_800.0)
        #expect(WebAnswerCache.ttl(query: "best laptop for students", kind: nil) == 21_600.0)
        #expect(WebAnswerCache.ttl(query: "bitcoin price", kind: nil) == nil)
        #expect(WebAnswerCache.ttl(query: "India score right now", kind: nil) == nil)
        #expect(WebAnswerCache.ttl(query: "latest iPhone", kind: nil) == nil)
        #expect(WebAnswerCache.ttl(query: "usd to inr", kind: "fx") == nil)
    }

    @Test func expiresAfterTTL() async {
        let clock = Clock()
        let cache = WebAnswerCache(url: nil, now: { clock.t })
        await cache.store("32°C, clear", query: "weather Delhi", kind: nil)
        #expect(await cache.answer(query: "What's the weather in Delhi?", kind: nil) == "32°C, clear")
        clock.t += 29 * 60
        #expect(await cache.answer(query: "weather delhi", kind: nil) != nil)
        clock.t += 2 * 60
        #expect(await cache.answer(query: "weather delhi", kind: nil) == nil)
    }

    @Test func skipsVolatileAndEmpty() async {
        let cache = WebAnswerCache(url: nil)
        await cache.store("₹6,000,000", query: "bitcoin price", kind: nil)
        await cache.store("No results.", query: "capital of Narnia", kind: nil)
        #expect(await cache.count == 0)
    }

    @Test func evictsLeastRecentlyUsed() async {
        let clock = Clock()
        let cache = WebAnswerCache(url: nil, capacity: 2, now: { clock.t })
        await cache.store("A", query: "capital of france", kind: nil)
        clock.t += 1
        await cache.store("B", query: "capital of japan", kind: nil)
        clock.t += 1
        _ = await cache.answer(query: "capital of france", kind: nil)
        clock.t += 1
        await cache.store("C", query: "capital of peru", kind: nil)
        #expect(await cache.count == 2)
        #expect(await cache.answer(query: "capital of japan", kind: nil) == nil)
        #expect(await cache.answer(query: "capital of france", kind: nil) == "A")
    }

    @Test func persistsAndWraps() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("web-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let calls = Clock()
        let cache = WebAnswerCache(url: url)
        let search = cache.wrapping { q, _ in calls.t += 1; return "answer for \(q)" }
        _ = try await search("who invented the telephone", nil)
        _ = try await search("Who invented the telephone?", nil)
        #expect(calls.t.timeIntervalSince1970 == 1_000_001)
        let reloaded = WebAnswerCache(url: url)
        #expect(await reloaded.answer(query: "who invented telephone", kind: nil) == "answer for who invented the telephone")
    }
}
