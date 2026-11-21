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
        #expect(card.title == "Standup starts in 5 minutes.")
        #expect(card.spoken?.hasSuffix("Open it?") == true)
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
            CalendarClient.Event(id: "a", title: "A", start: istDate(10, 4), end: istDate(10, 30)),
            CalendarClient.Event(id: "b", title: "B", start: istDate(10, 5), end: istDate(10, 30)),
        ]
        let h = try ProactiveHarness.make(at: istDate(10), prefs: prefs, calendar: FakeCalendarService(events))
        let first = await h.engine.tick()
        #expect(first.count == 1)
        await h.engine.delivered(first[0])
        #expect(await h.engine.tick().isEmpty)   // limit reached for this hour
    }

    @Test func dueTodayAndReplyNudgesFromOpenLoops() async throws {
        let h = try ProactiveHarness.make(at: istDate(9))
        let due = try await h.memory.addOpenLoop(text: "Send the invoice to Priya", dueAt: istDate(17))
        let reply = try await h.memory.addOpenLoop(text: "Reply to Rahul about the offsite", counterpart: "person:rahul")
        h.clock.set(to: istDate(14))   // the reply promise is now 5 hours old
        let cards = await h.engine.tick()
        let dueCard = try #require(cards.first { $0.kind == .openLoop })
        #expect(dueCard.title == "Due today: Send the invoice to Priya.")
        #expect(dueCard.loopIDs == [due])
        let replyCard = try #require(cards.first { $0.kind == .replyNudge })
        #expect(replyCard.title == "You said you'd reply to Rahul about the offsite.")
        await h.engine.delivered(replyCard)
        #expect(try await h.memory.openLoops().first { $0.id == reply }?.nudgedAt != nil)
        #expect(await h.engine.perform("loop_done", on: dueCard) == .notice("Marked done."))
        #expect(try await h.memory.openLoops().contains { $0.id == due } == false)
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
}
