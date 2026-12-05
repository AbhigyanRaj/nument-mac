import Foundation
import Testing

@testable import OmiAgent

private struct ArraySource: ActivitySource {
    let items: [ActivityItem]
    func activity(from: Date, to: Date) async throws -> [ActivityItem] { items }
}

@Suite struct RoutineMinerTests {
    static let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Kolkata") ?? .current
        return c
    }()
    /// Saturday 5 Dec 2026, 6 pm IST.
    static let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 18)) ?? Date()

    static func day(_ daysAgo: Int) -> Date {
        calendar.date(byAdding: .day, value: -daysAgo, to: calendar.startOfDay(for: now)) ?? now
    }
    static func isWeekday(_ d: Date) -> Bool { (2...6).contains(calendar.component(.weekday, from: d)) }

    /// Gmail (in Chrome), then Slack, then Calendar around 9:40 on each weekday of the last two weeks, plus other apps
    /// later in the day.
    static func morningItems(daysAgo: [Int]) -> [ActivityItem] {
        var items: [ActivityItem] = []
        for d in daysAgo {
            let day = day(d)
            guard isWeekday(day) else { continue }
            let start = day.addingTimeInterval(9 * 3_600 + 40 * 60 + Double((d % 3 - 1) * 2 * 60))
            items += [
                ActivityItem(kind: .app, key: "Google Chrome", at: start, duration: 50),
                ActivityItem(kind: .page, key: "https://mail.google.com/mail/u/0/#inbox", at: start.addingTimeInterval(5)),
                ActivityItem(kind: .app, key: "Slack", at: start.addingTimeInterval(60), duration: 60),
                ActivityItem(kind: .app, key: "Calendar", at: start.addingTimeInterval(120), duration: 120),
                ActivityItem(kind: .app, key: "Xcode", at: day.addingTimeInterval(14 * 3_600), duration: 3_600),
                ActivityItem(kind: .app, key: "Notes", at: day.addingTimeInterval(16 * 3_600), duration: 300),
            ]
        }
        return items
    }

    @Test func findsTheWeekdayMorningRoutine() async throws {
        let miner = RoutineMiner(calendar: Self.calendar)
        let found = await miner.suggestions(from: ArraySource(items: Self.morningItems(daysAgo: Array(1...14))), now: Self.now)
        let top = try #require(found.first)
        #expect(top.items.map(\.label) == ["Gmail", "Slack", "Calendar"])
        #expect(top.message == "Every weekday ~9:40 am you open Gmail, then Slack, then Calendar. Want me to do that with one word?")
        #expect(top.pattern == .weekdays)
        #expect(top.days == 10)
        #expect(top.minuteOfDay == 580)
        #expect(top.confidence > 0.8)
        // The pieces of the routine aren't offered again on their own.
        #expect(!found.contains { $0.id == "page:mail.google.com|app:slack" || $0.id == "app:slack|app:calendar" })

        let skill = top.asSkill(name: "morning", now: Self.now)
        #expect(skill.id == "morning")
        #expect(skill.steps == [
            TaughtStep(tool: "web.open_or_search", args: ["query": "https://mail.google.com"], say: "Open Gmail"),
            TaughtStep(tool: "apps.open", args: ["app": "Slack"], say: "Open Slack"),
            TaughtStep(tool: "apps.open", args: ["app": "Calendar"], say: "Open Calendar"),
        ])
    }

    @Test func needsThreeDaysInTheLastTwoWeeks() {
        let miner = RoutineMiner(calendar: Self.calendar)
        // Only two weekdays (Thu 3 and Fri 4 Dec).
        #expect(miner.mine(Self.morningItems(daysAgo: [1, 2]), now: Self.now).isEmpty)
        // Plenty of days, but all more than 14 days ago.
        #expect(miner.mine(Self.morningItems(daysAgo: Array(16...30)), now: Self.now).isEmpty)
    }

    @Test func findsARoutineThatFollowsATrigger() {
        var items: [ActivityItem] = []
        for (d, hour) in zip([1, 2, 3, 4], [8, 12, 16, 20]) {
            let start = Self.day(d).addingTimeInterval(Double(hour) * 3_600)
            items += [
                ActivityItem(kind: .app, key: "Zoom", at: start, duration: 90),
                ActivityItem(kind: .app, key: "Notes", at: start.addingTimeInterval(120), duration: 60),
                ActivityItem(kind: .app, key: "Reminders", at: start.addingTimeInterval(240), duration: 60),
            ]
        }
        let found = RoutineMiner(calendar: Self.calendar).mine(items, now: Self.now)
        #expect(found.count == 1)
        let s = found.first
        #expect(s?.trigger == "Zoom")
        #expect(s?.message == "After you open Zoom, you usually open Notes, then Reminders. Want me to do that with one word?")
        #expect(s?.confidence == 0.79)
        #expect(s?.minuteOfDay == nil)
    }

    @Test func shortVisitsAndOmiItselfAreNoise() {
        let miner = RoutineMiner(calendar: Self.calendar)
        let t = Self.day(1).addingTimeInterval(9 * 3_600)
        let tokens = miner.tokenize([
            ActivityItem(kind: .app, key: "Nument", at: t, duration: 30),
            ActivityItem(kind: .app, key: "Finder", at: t.addingTimeInterval(40), duration: 1),
            ActivityItem(kind: .app, key: "Slack", at: t.addingTimeInterval(41), duration: 30),
            ActivityItem(kind: .app, key: "Slack", at: t.addingTimeInterval(80), duration: 30),
            ActivityItem(kind: .file, key: "/Users/me/Documents/plan.xlsx", at: t.addingTimeInterval(120)),
            ActivityItem(kind: .page, key: "https://www.github.com/nument", at: t.addingTimeInterval(150)),
        ], now: Self.now)
        #expect(tokens.map(\.id) == ["app:slack", "file:/Users/me/Documents/plan.xlsx", "page:github.com"])
        #expect(tokens.map(\.item.label) == ["Slack", "plan.xlsx", "GitHub"])
    }

    @Test func clockAndCircularTime() {
        #expect(RoutineMiner.clock(580) == "9:40 am")
        #expect(RoutineMiner.clock(0) == "12:00 am")
        #expect(RoutineMiner.clock(13 * 60 + 5) == "1:05 pm")
        #expect(RoutineMiner.circular(1_430 - 10) == -20)
    }
}
