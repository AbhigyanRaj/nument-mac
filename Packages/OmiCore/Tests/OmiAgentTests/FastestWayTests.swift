import Foundation
import Testing

@testable import OmiAgent

@Suite struct FastestWayTests {
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    static let downloads = "Hey Omi, open my Downloads folder please"

    /// shell.run: 9/9 at 0.4 s. apps.open → computer.do: 2/5 at 9 s.
    static func seeded(_ way: FastestWay, text: String = downloads) async {
        for i in 0..<9 {
            await way.record(text: text, method: "agent:shell.run", ok: true, ms: 400, now: t0.addingTimeInterval(Double(i)))
        }
        for i in 0..<5 {
            await way.record(text: text, method: "agent:apps.open>computer.do", ok: i < 2, ms: 9_000, now: t0.addingTimeInterval(Double(20 + i)))
        }
    }

    static func tempURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("omi-fastest-\(UUID().uuidString).json")
    }

    @Test func methodNamesAndKeys() {
        #expect(FastestWay.method(route: "agent", tools: ["tools.load", "apps.open", "computer.do", "computer.do"]) == "agent:apps.open>computer.do")
        #expect(FastestWay.method(route: "rule", tools: ["apps.open"]) == "rule:apps.open")
        #expect(FastestWay.method(route: "replay", tools: ["files.move"]) == "replay")
        #expect(FastestWay.method(route: "chat", tools: []) == "chat")
        #expect(FastestWay.key("open the downloads folder") == FastestWay.key("Hey Omi, open my Downloads folder please"))
        #expect(FastestWay.key("hey omi") == "")
    }

    @Test func picksTheFastestReliableMethodAndSaysWhatToAvoid() async throws {
        let way = FastestWay(url: nil, random: { 0.99 })
        await Self.seeded(way)
        #expect(await way.pick(for: "open downloads folder") == "agent:shell.run")
        let hint = try #require(await way.hint(for: "open downloads folder"))
        #expect(hint == "Fastest proven way for requests like this: shell.run (0.4 s, worked 9/9). Avoid apps.open then computer.do here (slow, 2/5).")
        // Unrelated requests get nothing.
        #expect(await way.hint(for: "play lofi on youtube") == nil)
    }

    @Test func noHintWithoutEnoughEvidence() async {
        let way = FastestWay(url: nil, random: { 0.99 })
        for _ in 0..<2 { await way.record(text: Self.downloads, method: "agent:shell.run", ok: true, ms: 300, now: Self.t0) }
        #expect(await way.hint(for: Self.downloads) == nil)
        await way.record(text: Self.downloads, method: "agent:shell.run", ok: true, ms: 300, now: Self.t0)
        #expect(await way.hint(for: Self.downloads)?.contains("worked 3/3") == true)
        // A method that mostly fails is never hinted, however many runs it has.
        let bad = FastestWay(url: nil, random: { 0.99 })
        for i in 0..<6 { await bad.record(text: Self.downloads, method: "agent:computer.do", ok: i == 0, ms: 2_000, now: Self.t0) }
        #expect(await bad.hint(for: Self.downloads) == nil)
        // Replays and bare routes are not something the model can follow.
        let replay = FastestWay(url: nil, random: { 0.99 })
        for _ in 0..<5 { await replay.record(text: Self.downloads, method: "replay", ok: true, ms: 100, now: Self.t0) }
        #expect(await replay.hint(for: Self.downloads) == nil)
    }

    @Test func explorationIsSmallAndBounded() async {
        #expect(FastestWay(url: nil, exploreRate: 0.9).exploreRate == 0.2)
        #expect(FastestWay(url: nil, exploreRate: -1).exploreRate == 0)
        // The draw decides: below the rate the hint is held back, above it is shown.
        let exploring = FastestWay(url: nil, exploreRate: 0.05, random: { 0.01 })
        await Self.seeded(exploring)
        #expect(await exploring.hint(for: Self.downloads) == nil)
        let exploiting = FastestWay(url: nil, exploreRate: 0.05, random: { 0.06 })
        await Self.seeded(exploiting)
        #expect(await exploiting.hint(for: Self.downloads) != nil)
        // With real draws about 5% of hints are held back (binomial n=2000, p=0.05: mean 100, sd ≈ 10).
        let real = FastestWay(url: nil, exploreRate: 0.05)
        await Self.seeded(real)
        var held = 0
        for _ in 0..<2_000 {
            if await real.hint(for: Self.downloads) == nil { held += 1 }
        }
        #expect((20...240).contains(held))
    }

    @Test func barelyTriedOrFailedMethodsDoNotDisplaceTheProvenOne() async throws {
        let way = FastestWay(url: nil, random: { 0.99 })
        await Self.seeded(way)
        // One failed try of something new: UCB's small bonus doesn't lift it over 9/9.
        await way.record(text: Self.downloads, method: "agent:finder.open", ok: false, ms: 3_000, now: Self.t0.addingTimeInterval(60))
        #expect(await way.pick(for: Self.downloads) == "agent:shell.run")
        // One lucky fast run is explored by pick, but the hint keeps the proven method until the new one has 3 runs.
        await way.record(text: Self.downloads, method: "agent:files.reveal", ok: true, ms: 200, now: Self.t0.addingTimeInterval(61))
        #expect(await way.pick(for: Self.downloads) == "agent:files.reveal")
        let hint = try #require(await way.hint(for: Self.downloads))
        #expect(hint.hasPrefix("Fastest proven way for requests like this: shell.run"))
    }

    @Test func correctionsLowerTheRewardOncePerTurnWithinTheWindow() async throws {
        let way = FastestWay(url: nil, random: { 0.99 })
        let text = "send the report to rahul on slack"
        for i in 0..<5 {
            await way.record(text: text, method: "agent:slack.send", ok: true, ms: 500, now: Self.t0.addingTimeInterval(Double(i * 10)))
            if i < 3 { #expect(await way.penalizeLast(now: Self.t0.addingTimeInterval(Double(i * 10 + 5)))) }
        }
        for i in 0..<5 {
            await way.record(text: text, method: "agent:apps.open>slack.send", ok: true, ms: 2_000, now: Self.t0.addingTimeInterval(Double(100 + i)))
        }
        let stats = try #require(await way.snapshot.intents[FastestWay.key(text)]?["agent:slack.send"])
        #expect(stats.corrections == 3)
        #expect(abs(stats.reward - (1 - 0.5 * 0.6 - 0.05)) < 1e-9)
        // 0.65 for the corrected one vs 0.8: the slower, uncorrected way wins.
        #expect(await way.pick(for: text) == "agent:apps.open>slack.send")
        let hint = try #require(await way.hint(for: text))
        #expect(hint.contains("Avoid slack.send here (often corrected, 3/5)"))

        // Once per turn, only within 3 minutes, only for the same request when one is given.
        let t = Self.t0.addingTimeInterval(1_000)
        await way.record(text: text, method: "agent:slack.send", ok: true, ms: 500, now: t)
        #expect(await way.penalizeLast(text: "play some music", now: t.addingTimeInterval(5)) == false)
        #expect(await way.penalizeLast(now: t.addingTimeInterval(200)) == false)
        await way.record(text: text, method: "agent:slack.send", ok: true, ms: 500, now: t)
        #expect(await way.penalizeLast(text: text, now: t.addingTimeInterval(5)))
        #expect(await way.penalizeLast(now: t.addingTimeInterval(6)) == false)
    }

    @Test func weeklyLessonsNameFailingAndMuchSlowerMethodsAndRefreshWeekly() async throws {
        let url = Self.tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let way = FastestWay(url: url, random: { 0.99 })
        await Self.seeded(way)
        let youtube = "play lofi on youtube"
        for i in 0..<4 {
            await way.record(text: youtube, method: "agent:media.play", ok: true, ms: 800, now: Self.t0.addingTimeInterval(Double(i)))
            await way.record(text: youtube, method: "agent:browser.open>computer.do", ok: true, ms: 7_000, now: Self.t0.addingTimeInterval(Double(i)))
        }
        let lessons = await way.weeklyLessons(now: Self.t0)
        #expect(lessons.contains("For requests like \"downloads folder open\", apps.open then computer.do keeps failing (2/5); use shell.run instead."))
        #expect(lessons.contains("For requests like \"lofi play youtube\", media.play is much faster (0.8 s vs 7.0 s with browser.open then computer.do)."))
        #expect(lessons.count <= 6)

        // Kept for a week (new evidence doesn't change them), then refreshed.
        for _ in 0..<6 { await way.record(text: "check my calendar today", method: "agent:calendar.list", ok: false, ms: 1_000, now: Self.t0) }
        #expect(await way.weeklyLessons(now: Self.t0.addingTimeInterval(6 * 86_400)) == lessons)
        let fresh = await way.weeklyLessons(now: Self.t0.addingTimeInterval(8 * 86_400))
        #expect(fresh.contains { $0.contains("calendar.list keeps failing (0/6)") })

        let block = await way.lessonsBlock(now: Self.t0.addingTimeInterval(8 * 86_400))
        #expect(block.hasPrefix("Lessons from your past runs"))
        #expect(block.split(separator: "\n").count <= 6)

        // Stats and lessons survive a restart.
        let reopened = FastestWay(url: url, random: { 0.99 })
        let saved = await way.snapshot
        #expect(await reopened.snapshot == saved)
        #expect(await reopened.hint(for: Self.downloads)?.contains("shell.run (0.4 s, worked 9/9)") == true)
    }

    @Test func lessonsAreEmptyWithoutEvidenceAndBlockIsBlank() async {
        let way = FastestWay(url: nil)
        #expect(await way.weeklyLessons(now: Self.t0).isEmpty)
        #expect(await way.lessonsBlock(now: Self.t0) == "")
        // Empty lessons are retried after a day instead of waiting a week.
        for i in 0..<4 { await way.record(text: "check my calendar today", method: "agent:calendar.list", ok: i == 0, ms: 900, now: Self.t0) }
        #expect(await way.weeklyLessons(now: Self.t0.addingTimeInterval(3_600)).isEmpty)
        #expect(await way.weeklyLessons(now: Self.t0.addingTimeInterval(2 * 86_400)).count == 1)
    }
}
