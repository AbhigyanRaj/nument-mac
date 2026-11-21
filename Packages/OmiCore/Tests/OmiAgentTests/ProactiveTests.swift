import Foundation
import OmiFoundation
import OmiLLM
import OmiMemory
import OmiResolve
import OmiStore
import OmiTools
import Synchronization
import Testing

@testable import OmiAgent

// D1–D3 and B3: brief, nudges, watchers, reminders, weekly memory review.

let ist = TimeZone(identifier: "Asia/Kolkata")!

/// 21 Nov 2026 at hh:mm IST.
func istDate(_ hour: Int, _ minute: Int = 0, day: Int = 21) -> Date {
    var c = DateComponents()
    c.year = 2026; c.month = 11; c.day = day; c.hour = hour; c.minute = minute
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = ist
    return cal.date(from: c)!
}

final class FakeCalendarService: CalendarService, Sendable {
    let events: [CalendarClient.Event]
    init(_ events: [CalendarClient.Event]) { self.events = events }
    func agenda(from: Date, to: Date, calendar: String) async throws -> [CalendarClient.Event] {
        events.filter { ($0.start ?? .distantPast) < to && ($0.end ?? .distantFuture) > from }
    }
    func create(title: String, start: Date, end: Date, attendees: [String], addMeet: Bool, reminderMinutes: Int?, calendar: String)
        async throws -> String { "new" }
}

final class FakeMailService: MailService, Sendable {
    let messages = Mutex<[GmailClient.Message]>([])
    init(_ m: [GmailClient.Message] = []) { messages.withLock { $0 = m } }
    func inbox(query: String, max: Int) async throws -> [GmailClient.Message] { Array(messages.withLock { $0 }.prefix(max)) }
    func send(to: String, subject: String, body: String, threadID: String?, inReplyTo: String?) async throws -> String { "x" }
}

final class FakeWhatsAppService: WhatsAppService, Sendable {
    let rows = Mutex<[WhatsAppUI.ChatRow]>([])
    init(_ r: [WhatsAppUI.ChatRow]) { rows.withLock { $0 = r } }
    func set(_ r: [WhatsAppUI.ChatRow]) { rows.withLock { $0 = r } }
    func chats() async throws -> [WhatsAppUI.ChatRow] { rows.withLock { $0 } }
    func read(_ chat: String, limit: Int) async throws -> [WhatsAppUI.Message] { [] }
    func send(_ text: String, to chat: String) async throws -> ToolResult { .ok("sent") }
    func call(_ chat: String, video: Bool) async throws -> ToolResult { .ok("calling") }
}

/// `ps` / `lsof` answers for the build watcher.
final class FakeBuildShell: ShellExecuting, Sendable {
    let running = Mutex<Bool>(true)
    func run(_ command: String, cwd: String?, timeout: Duration) async -> ShellCommandOutput {
        let on = running.withLock { $0 }
        if command.hasPrefix("ps -axo") {
            return ShellCommandOutput(exitCode: 0, stdout: on ? "  4242 /usr/bin/swift-build -j 2\n  77 /bin/zsh\n" : "  77 /bin/zsh\n")
        }
        if command.hasPrefix("lsof") { return ShellCommandOutput(exitCode: 0, stdout: "p4242\nfcwd\nn/Users/me/Desktop/nument\n") }
        if command.hasPrefix("ps -o pid= -p") { return ShellCommandOutput(exitCode: on ? 0 : 1, stdout: on ? " 4242\n" : "") }
        return ShellCommandOutput(exitCode: 0, stdout: "")
    }
}

struct ProactiveHarness {
    let engine: ProactiveEngine
    let store: ProactiveStore
    let memory: MemoryStore
    let clock: ManualClock

    static func make(
        at date: Date, prefs: ProactivePrefs = ProactivePrefs(), calendar: (any CalendarService)? = nil, mail: (any MailService)? = nil,
        whatsapp: (any WhatsAppService)? = nil, shell: any ShellExecuting = FakeBuildShell(), llm: LLMClient? = nil
    ) throws -> ProactiveHarness {
        let clock = ManualClock(now: date)
        let db = try OmiDatabase.inMemory()
        let store = ProactiveStore(db, clock: clock)
        let memory = MemoryStore(db, clock: clock)
        let sources = ProactiveSources(
            calendar: calendar.map { c in { @Sendable in c } }, gmail: mail.map { m in { @Sendable in m } },
            whatsapp: whatsapp.map { w in { @Sendable in w } }, whatsappReady: { whatsapp != nil }, memory: memory, shell: shell)
        let engine = ProactiveEngine(
            store: store, sources: sources, llm: llm, prompts: try AgentFixtures.prompts(), ownerName: "Abhigyan", clock: clock,
            timeZone: ist, prefs: prefs)
        return ProactiveHarness(engine: engine, store: store, memory: memory, clock: clock)
    }
}

@Suite struct WatchParserTests {
    let now = istDate(15)

    @Test func whatsappReply() {
        let p = WatchParser.parse("tell me when Rahul replies on WhatsApp", now: now, timeZone: ist)
        #expect(p?.kind == .whatsappReply)
        #expect(p?.target == "Rahul")
    }

    @Test func emailFrom() {
        #expect(WatchParser.parse("let me know when Priya emails me", now: now, timeZone: ist)?.kind == .emailFrom)
        #expect(WatchParser.parse("when Priya emails me", now: now, timeZone: ist)?.target == "Priya")
    }

    @Test func buildDone() {
        let p = WatchParser.parse("tell me when the build in nument finishes", now: now, timeZone: ist)
        #expect(p?.kind == .buildDone)
        #expect(p?.target == "nument")
    }

    @Test func reminders() {
        let six = WatchParser.parse("at 6 pm remind me to call Maa", now: now, timeZone: ist)
        #expect(six?.kind == .time)
        #expect(six?.fireAt == istDate(18))
        #expect(six?.note == "call Maa")
        #expect(WatchTime.parse("remind me in 20 minutes", now: now, timeZone: ist) == now.addingTimeInterval(1_200))
        #expect(WatchTime.parse("in an hour", now: now, timeZone: ist) == now.addingTimeInterval(3_600))
        #expect(WatchTime.parse("shaam 6 baje yaad dilana", now: now, timeZone: ist) == istDate(18))
        // "at 6" said at 3 pm is 6 pm; "at 9 am" said at 3 pm is tomorrow morning.
        #expect(WatchTime.parse("at 6 remind me", now: now, timeZone: ist) == istDate(18))
        #expect(WatchTime.parse("at 9 am", now: now, timeZone: ist) == istDate(9, day: 22))
        #expect(WatchTime.parse("tomorrow at 10:30 am", now: now, timeZone: ist) == istDate(10, 30, day: 22))
        #expect(WatchParser.parse("how are you", now: now, timeZone: ist) == nil)
    }
}

@Suite struct ProactivePrefsTests {
    @Test func quietHoursWrapMidnight() {
        let p = ProactivePrefs()   // 22:00 to 7:00
        #expect(p.isQuiet(istDate(23), timeZone: ist))
        #expect(p.isQuiet(istDate(6, 59), timeZone: ist))
        #expect(!p.isQuiet(istDate(7), timeZone: ist))
        #expect(!p.isQuiet(istDate(13), timeZone: ist))
        var off = p
        off.quietEndMinutes = off.quietStartMinutes
        #expect(!off.isQuiet(istDate(23), timeZone: ist))
    }
}

@Suite struct ProactiveEngineTests {
    @Test func reminderFiresOnceAtItsTime() async throws {
        let h = try ProactiveHarness.make(at: istDate(17, 50))
        try await h.store.add(WatcherRecord(
            id: "w1", kind: .time, condition: "at 6 pm remind me to call Maa", note: "call Maa", fireAt: istDate(18),
            createdAt: h.clock.now))
        #expect(await h.engine.tick().isEmpty)
        h.clock.set(to: istDate(18, 0))
        let cards = await h.engine.tick()
        let card = try #require(cards.first)
        #expect(card.kind == .reminder)
        #expect(card.title == "call Maa.")
        #expect(card.actions.map(\.id).contains("snooze"))
        await h.engine.delivered(card)
        #expect(await h.engine.tick().isEmpty)
        #expect(try await h.store.watcher("w1")?.status == .fired)
    }

    @Test func remindersFireInQuietHoursButNudgesDont() async throws {
        let meeting = CalendarClient.Event(id: "e1", title: "Late sync", start: istDate(23, 5), end: istDate(23, 30))
        let h = try ProactiveHarness.make(at: istDate(23), calendar: FakeCalendarService([meeting]))
        try await h.store.add(WatcherRecord(id: "w", kind: .time, condition: "now", note: "stretch", fireAt: istDate(22, 59), createdAt: h.clock.now))
        let cards = await h.engine.tick()
        #expect(cards.map(\.kind) == [.reminder])
    }

    @Test func meetingNudgeFiveMinutesBeforeWithOpenAction() async throws {
        let meeting = CalendarClient.Event(
            id: "e1", title: "Standup", start: istDate(10, 0), end: istDate(10, 15), meetLink: "https://meet.google.com/abc")
        let h = try ProactiveHarness.make(at: istDate(9, 50), calendar: FakeCalendarService([meeting]))
        #expect(await h.engine.tick().isEmpty)   // 10 minutes out: too early
        h.clock.set(to: istDate(9, 55))
        let card = try #require(await h.engine.tick().first)
        #expect(card.kind == .meeting)
        #expect(card.title == "Standup in 5 minutes.")
        #expect(card.spoken?.hasSuffix("Join?") == true)
        #expect(card.actions.first?.label == "Join")
        #expect(card.url == "https://meet.google.com/abc")
        #expect(await h.engine.perform("open", on: card) == .openURL("https://meet.google.com/abc"))
        await h.engine.delivered(card)
        h.clock.advance(by: .seconds(60))
        #expect(await h.engine.tick().isEmpty)   // shown once
    }

    @Test func nudgesAreRateLimited() async throws {
        var prefs = ProactivePrefs()
        prefs.maxNudgesPerHour = 1
        let events = [
            CalendarClient.Event(id: "a", title: "A", start: istDate(10, 4), end: istDate(10, 30), attendees: ["Priya"]),
            CalendarClient.Event(id: "b", title: "B", start: istDate(10, 5), end: istDate(10, 30), attendees: ["Priya"]),
        ]
        let h = try ProactiveHarness.make(at: istDate(10), prefs: prefs, calendar: FakeCalendarService(events))
        let first = await h.engine.tick()
        #expect(first.count == 1)
        await h.engine.delivered(first[0])
        #expect(await h.engine.tick().isEmpty)   // limit reached for this hour
    }

    @Test func promiseDueTodayIsNudgedThatMorningAndDoneClosesIt() async throws {
        let h = try ProactiveHarness.make(at: istDate(8, day: 20))
        let due = try await h.memory.addOpenLoop(text: "Send the invoice to Priya", dueAt: istDate(17))
        h.clock.set(to: istDate(9))
        #expect(await h.engine.tick().isEmpty)   // too early on the due day
        h.clock.set(to: istDate(9, 35))
        let card = try #require(await h.engine.tick().first)
        #expect(card.kind == .openLoop && card.badge == "Due today")
        #expect(card.title == "You said you'd send the invoice to Priya.")
        #expect(card.spoken == "You said you'd send the invoice to Priya. Done yet?")
        #expect(card.actions.map(\.id) == ["loop_done", "loop_later"])
        #expect(card.loopIDs == [due])
        await h.engine.delivered(card)
        #expect(try await h.memory.openLoops().first { $0.id == due }?.nudgedAt != nil)
        h.clock.advance(by: .seconds(600))
        #expect(await h.engine.tick().isEmpty)   // once
        #expect(await h.engine.perform("loop_done", on: card) == .notice("Marked done."))
        #expect(try await h.memory.openLoops().contains { $0.id == due } == false)
    }

    @Test func undatedPromiseWaitsForNextMorningAndLaterAsksAgain() async throws {
        let h = try ProactiveHarness.make(at: istDate(15))
        let id = try await h.memory.addOpenLoop(text: "I'll reply to Rahul about the offsite", counterpart: "person:rahul")
        h.clock.set(to: istDate(21))
        #expect(await h.engine.tick().isEmpty)   // same day: no nudge
        h.clock.set(to: istDate(9, 50, day: 22))
        #expect(await h.engine.tick().isEmpty)   // before 10:00
        h.clock.set(to: istDate(10, 1, day: 22))
        let card = try #require(await h.engine.tick().first)
        #expect(card.title == "You said you'd reply to Rahul about the offsite.")
        await h.engine.delivered(card)
        #expect(await h.engine.perform("loop_later", on: card) == .notice("Okay, I'll remind you later."))
        h.clock.advance(by: .seconds(3_600))
        #expect(await h.engine.tick().isEmpty)   // not yet
        h.clock.advance(by: .seconds(2 * 3_600 + 60))
        let again = try #require(await h.engine.tick().first)
        #expect(again.loopIDs == [id])
        await h.engine.delivered(again)
        h.clock.advance(by: .seconds(4 * 3_600))
        #expect(await h.engine.tick().isEmpty)   // two a day at most, and not again within 20 hours
    }

    @Test func atMostTwoPromiseNudgesADay() async throws {
        var prefs = ProactivePrefs()
        prefs.maxNudgesPerHour = 10
        let h = try ProactiveHarness.make(at: istDate(8), prefs: prefs)
        var ids: [Int64] = []
        for t in ["Send the deck to Rahul", "Pay the electricity bill", "Book the cab"] {
            ids.append(try await h.memory.addOpenLoop(text: t, dueAt: istDate(18)))
        }
        h.clock.set(to: istDate(10))
        let cards = await h.engine.tick()
        #expect(cards.count == 2)
        for c in cards { await h.engine.delivered(c) }
        h.clock.advance(by: .seconds(3_600))
        #expect(await h.engine.tick().isEmpty)
        h.clock.set(to: istDate(10, day: 22))
        let next = await h.engine.tick()
        #expect(next.count == 2)
        #expect(next.first?.loopIDs == [ids[2]] && next.first?.badge == "Overdue")   // the one not nudged yet goes first
    }

    @Test func spokenRepliesToANudge() {
        #expect(PromiseReply.action(for: "done") == "loop_done")
        #expect(PromiseReply.action(for: "Hey Omi, it's done!") == "loop_done")
        #expect(PromiseReply.action(for: "haan ho gaya") == "loop_done")
        #expect(PromiseReply.action(for: "remind me later") == "loop_later")
        #expect(PromiseReply.action(for: "not yet") == "loop_later")
        #expect(PromiseReply.action(for: "baad mein") == "loop_later")
        #expect(PromiseReply.action(for: "done with the deck, now email Rahul the summary please") == nil)
        #expect(PromiseReply.action(for: "what's the time") == nil)
    }

    @Test func nudgesOffMeansNoNudges() async throws {
        var prefs = ProactivePrefs()
        prefs.nudgesEnabled = false
        let h = try ProactiveHarness.make(at: istDate(9), prefs: prefs)
        _ = try await h.memory.addOpenLoop(text: "Pay rent", dueAt: istDate(12))
        #expect(await h.engine.tick().isEmpty)
    }

    @Test func whatsappReplyWatcherFiresOnNewMessage() async throws {
        let wa = FakeWhatsAppService([.init(name: "Rahul Mehta", preview: "ok see you", unread: 0)])
        let h = try ProactiveHarness.make(at: istDate(11), whatsapp: wa)
        await h.engine.setIntervals(whatsapp: 0)
        let ctx = ToolContext(
            services: ToolServices(claudeCode: nil, whatsapp: { wa }, watchers: h.store), clock: h.clock)
        let added = try await WatchPack.add.execute(ToolArguments(["condition": "tell me when Rahul replies on WhatsApp"]), ctx)
        #expect(added.ok)
        #expect(added.summary == "Okay, I'll tell you when Rahul Mehta replies on WhatsApp.")
        #expect(await h.engine.tick().isEmpty)
        wa.set([.init(name: "Rahul Mehta", preview: "Done, sent it", unread: 1)])
        h.clock.advance(by: .seconds(60))
        let card = try #require(await h.engine.tick().first)
        #expect(card.title == "Rahul Mehta replied on WhatsApp.")
        #expect(card.rows.first?.text == "Done, sent it")
        #expect(await h.engine.perform("open_whatsapp", on: card) == .openApp(bundleID: "net.whatsapp.WhatsApp"))
    }

    @Test func buildWatcherFiresWhenTheProcessesExit() async throws {
        let shell = FakeBuildShell()
        let h = try ProactiveHarness.make(at: istDate(11), shell: shell)
        let projects = ProjectResolver(projects: [ProjectCandidate(id: "nument", name: "nument", path: "/Users/me/Desktop/nument", otherNames: [])])
        let ctx = ToolContext(services: ToolServices(projects: { projects }, shell: shell, claudeCode: nil, watchers: h.store), clock: h.clock)
        let added = try await WatchPack.add.execute(ToolArguments(["condition": "tell me when the build in nument finishes"]), ctx)
        #expect(added.summary == "Okay, I'll tell you when the build in nument finishes.")
        #expect(await h.engine.tick().isEmpty)   // still building
        shell.running.withLock { $0 = false }
        let card = try #require(await h.engine.tick().first)
        #expect(card.title == "The build in nument finished.")
    }

    @Test func reminderToolValidatesTime() async throws {
        let h = try ProactiveHarness.make(at: istDate(15))
        let ctx = ToolContext(services: ToolServices(claudeCode: nil, watchers: h.store), clock: h.clock)
        let ok = try await WatchPack.add.execute(
            ToolArguments(["condition": "remind me to call Maa", "kind": "time", "at": "2026-11-21T18:00", "note": "call Maa"]), ctx)
        #expect(ok.summary == "Okay, I'll remind you at 6:00 PM.")
        let listed = try await WatchPack.list.execute(ToolArguments([:]), ctx)
        #expect(listed.summary == "1 active.")
        let cancelled = try await WatchPack.cancel.execute(ToolArguments(["query": "call maa"]), ctx)
        #expect(cancelled.ok)
        #expect(try await h.store.active().isEmpty)
        let none = try await WatchPack.add.execute(ToolArguments(["condition": "remind me later"]), ctx)
        #expect(!none.ok)
    }

    @Test func briefWorksWithoutGoogleAndShowsOncePerDay() async throws {
        let h = try ProactiveHarness.make(at: istDate(7, 30))
        #expect(await h.engine.noteActivity() == nil)   // before 8:00
        h.clock.set(to: istDate(8, 10))
        let brief = try #require(await h.engine.noteActivity())
        #expect(brief.kind == .brief)
        #expect(brief.title.hasPrefix("Good morning!"))
        #expect(brief.rows.contains { $0.id == "google" })   // tells how to get calendar and mail
        #expect(!brief.title.contains("\u{2014}"))
        await h.engine.delivered(brief)
        #expect(await h.engine.noteActivity() == nil)
        h.clock.set(to: istDate(8, 10, day: 22))
        #expect(await h.engine.noteActivity()?.kind == .brief)
    }

    @Test func briefSummarisesCalendarMailAndWhatsApp() async throws {
        let cal = FakeCalendarService([
            CalendarClient.Event(id: "1", title: "Standup", start: istDate(9, 30), end: istDate(9, 45)),
            CalendarClient.Event(id: "2", title: "Design review", start: istDate(14), end: istDate(15)),
        ])
        let mail = FakeMailService([.init(id: "m1", threadID: "t1", from: "Priya Shah <priya@x.com>", subject: "Q4 invoices",
                                          snippet: "", date: "", unread: true)])
        let wa = FakeWhatsAppService([.init(name: "Maa", preview: "call me", unread: 2), .init(name: "Work", preview: "", unread: 0)])
        let h = try ProactiveHarness.make(at: istDate(8, 5), calendar: cal, mail: mail, whatsapp: wa)
        let brief = await h.engine.briefNow()
        #expect(brief.title == "Good morning! 2 meetings today, first Standup at 9:30 AM. 1 important email and 1 WhatsApp chat waiting.")
        #expect(brief.rows.map(\.text).contains("Q4 invoices"))
        #expect(brief.rows.contains { $0.text == "Maa (2)" })
    }

    @Test func briefUsesOneMaskedLLMCall() async throws {
        // Echo whatever token Rahul got in the WhatsApp line.
        let provider = ScriptedProvider([.dynamic { request in
            let user = request.messages.last?.text ?? ""
            let after = user.components(separatedBy: "WhatsApp unread: ").last ?? ""
            let token = after.components(separatedBy: " (").first ?? "?"
            return text("Morning! Standup at 9:30, and \(token) is waiting on WhatsApp.")
        }])
        let llm = makeClient(provider)
        let wa = FakeWhatsAppService([.init(name: "Rahul Mehta", preview: "ping", unread: 1)])
        let clock = ManualClock(now: istDate(8, 5))
        let db = try OmiDatabase.inMemory()
        let sources = ProactiveSources(
            calendar: { FakeCalendarService([CalendarClient.Event(id: "1", title: "Standup", start: istDate(9, 30), end: istDate(9, 45))]) },
            whatsapp: { wa }, whatsappReady: { true }, memory: MemoryStore(db, clock: clock), knownEntities: { [AgentFixtures.rahul] })
        let engine = ProactiveEngine(
            store: ProactiveStore(db, clock: clock), sources: sources, llm: llm, prompts: try AgentFixtures.prompts(), ownerName: "Abhigyan",
            clock: clock, timeZone: ist)
        let brief = await engine.briefNow()
        #expect(provider.callCount == 1)
        #expect(brief.title == "Morning! Standup at 9:30, and Rahul Mehta is waiting on WhatsApp.")
        let sent = outboundText(provider.captured)
        #expect(!sent.contains("Rahul") && !sent.contains("Mehta"))
        #expect(provider.captured[0].tools.isEmpty)
    }

    @Test func weeklyMemoryReviewKeepAndForget() async throws {
        var prefs = ProactivePrefs()
        prefs.briefEnabled = false
        let h = try ProactiveHarness.make(at: istDate(10), prefs: prefs)
        #expect(await h.engine.noteActivity() == nil)   // first run starts the week
        let a = try await h.memory.insertFact(FactDraft(predicate: "likes", text: "Abhigyan likes masala chai", type: .preference), tentative: false)
        let b = try await h.memory.insertFact(FactDraft(predicate: "works_on", text: "Abhigyan is building Omi", type: .project), tentative: true)
        h.clock.advance(by: .seconds(6 * 86_400))
        #expect(await h.engine.noteActivity() == nil)   // not a week yet
        h.clock.advance(by: .seconds(86_400 + 60))
        let review = try #require(await h.engine.noteActivity())
        #expect(review.kind == .memoryReview)
        #expect(review.title == "2 things I learned about you this week.")
        #expect(Set(review.rows.map(\.id)) == [String(a), String(b)])
        guard case .update(let next) = await h.engine.perform("forget", row: String(a), on: review) else {
            Issue.record("expected an updated card")
            return
        }
        #expect(next.rows.map(\.id) == [String(b)])
        #expect(await h.engine.perform("keep", row: String(b), on: next) == .notice("Kept."))
        #expect(try await h.memory.fact(a) == nil)   // forgotten facts are gone (kept on disk until retention purges them)
        #expect(try await h.memory.allActiveFacts().map(\.id) == [b])
        #expect(try await h.memory.fact(b)?.tentative == false)
        await h.engine.delivered(review)
        #expect(await h.engine.noteActivity() == nil)   // next one in a week
    }

    @Test func meetingNudgeSaysWhoAndWhatFromMemory() async throws {
        let standup = CalendarClient.Event(
            id: "s1", title: "Standup", start: istDate(10), end: istDate(10, 15), meetLink: "https://zoom.us/j/123",
            attendees: ["Rahul Mehta"])
        let solo = CalendarClient.Event(id: "f", title: "Focus time", start: istDate(10), end: istDate(11))
        let declined = CalendarClient.Event(id: "d", title: "Offsite prep", start: istDate(10), end: istDate(11),
                                            attendees: ["Priya"], declined: true)
        let allDay = CalendarClient.Event(id: "a", title: "Holiday", start: istDate(0), end: istDate(0, day: 22), allDay: true,
                                          attendees: ["Priya"])
        let h = try ProactiveHarness.make(at: istDate(9, 55), calendar: FakeCalendarService([standup, solo, declined, allDay]))
        _ = try await h.memory.addOpenLoop(text: "Rahul will fix the WhatsApp flake", ownerSide: "them", counterpart: "person:rahul")
        let cards = await h.engine.tick().filter { $0.kind == .meeting }
        #expect(cards.count == 1)   // no attendees and no link, declined and all-day events are skipped
        let card = try #require(cards.first)
        #expect(card.title == "Standup with Rahul in 5 minutes.")
        #expect(card.spoken == "Standup with Rahul in 5 minutes. Last time: Rahul will fix the WhatsApp flake. Join?")
        #expect(card.rows.contains { $0.id == "memory" && $0.text == "Rahul will fix the WhatsApp flake" })
        #expect(await h.engine.perform("open", on: card) == .openURL("https://zoom.us/j/123"))
    }

    @Test func macCalendarComesFirstThenGoogle() async throws {
        let clock = ManualClock(now: istDate(8, 5))
        let db = try OmiDatabase.inMemory()
        let google = FakeCalendarService([CalendarClient.Event(id: "g", title: "Google event", start: istDate(11), end: istDate(12))])
        let local = AppleEventKit.Event(id: "l", title: "Dentist", start: istDate(9, 30), end: istDate(10), allDay: false,
                                        calendar: "Home", link: nil)
        let sources = ProactiveSources(
            calendar: { google }, memory: MemoryStore(db, clock: clock),
            localEvents: { _, _ in [ProactiveSources.event(local)] },
            reminders: {
                [AppleEventKit.Reminder(id: "r1", title: "Buy milk", due: istDate(18), list: "Home", completed: false),
                 AppleEventKit.Reminder(id: "r2", title: "Renew passport", due: istDate(9, day: 30), list: "Home", completed: false)]
            })
        let engine = ProactiveEngine(store: ProactiveStore(db, clock: clock), sources: sources, clock: clock, timeZone: ist)
        let brief = await engine.briefNow()
        #expect(brief.rows.contains { $0.text == "Dentist" })
        #expect(!brief.rows.contains { $0.text == "Google event" })
        #expect(brief.rows.contains { $0.id == "reminder:r1" })
        #expect(!brief.rows.contains { $0.id == "reminder:r2" })   // not due today
        #expect(brief.title == "Good morning! One meeting today: Dentist at 9:30 AM. One reminder today.")
        // No Mac calendar access: Google instead.
        let googleOnly = ProactiveEngine(
            store: ProactiveStore(db, clock: clock),
            sources: ProactiveSources(calendar: { google }, localEvents: { _, _ in nil }), clock: clock, timeZone: ist)
        #expect(await googleOnly.briefNow().rows.contains { $0.text == "Google event" })
    }

    @Test func briefHasPromisesDueAndOneThingFromYesterday() async throws {
        let h = try ProactiveHarness.make(at: istDate(19, day: 20))
        _ = try await h.memory.insertFact(FactDraft(predicate: "likes", text: "Abhigyan likes masala chai", importance: 0.4), tentative: false)
        _ = try await h.memory.insertFact(FactDraft(predicate: "plan", text: "Abhigyan is moving to Pune in March", importance: 0.9), tentative: false)
        _ = try await h.memory.insertFact(FactDraft(predicate: "health", text: "Something sensitive", sensitivity: .sensitive, importance: 1),
                                          tentative: false)
        _ = try await h.memory.addOpenLoop(text: "Send the deck to Rahul", dueAt: istDate(12))
        h.clock.set(to: istDate(8, 30))
        let brief = await h.engine.briefNow()
        #expect(brief.rows.contains { $0.id == "yesterday" && $0.text == "Abhigyan is moving to Pune in March" })
        #expect(brief.rows.contains { $0.text == "Send the deck to Rahul" && $0.detail == "You promised" })
        #expect(brief.title.contains("One promise is due today."))
    }
}
