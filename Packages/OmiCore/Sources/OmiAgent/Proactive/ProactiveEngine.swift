import Foundation
import OmiFoundation
import OmiLLM
import OmiMemory
import OmiPrivacy
import OmiStore
import OmiTools

// The proactive assistant (D1–D3, B3): morning brief, nudges, watchers/reminders and the weekly memory review.
// The engine decides *what* to show; the app decides *when* it may interrupt (not in a call, not while dictating,
// not while the panel is in use) and calls `tick()` / `noteActivity()` only then.

/// Owner settings for the proactive features (Settings → Proactive).
public struct ProactivePrefs: Sendable, Equatable {
    public var briefEnabled = true
    /// Minutes after midnight (8:00 = 480). The brief shows on the first activity after this, until 8 hours later.
    public var briefMinutes = 8 * 60
    /// Say the brief and nudges out loud (otherwise cards only).
    public var speak = false
    public var nudgesEnabled = true
    /// Quiet hours (no brief, nudges or memory review; reminders the owner asked for still fire). Equal = off.
    public var quietStartMinutes = 22 * 60
    public var quietEndMinutes = 7 * 60
    public var maxNudgesPerHour = 3
    public var memoryReview = true

    public init() {}

    public func isQuiet(_ date: Date, timeZone: TimeZone) -> Bool {
        guard quietStartMinutes != quietEndMinutes else { return false }
        let m = ProactiveEngine.minuteOfDay(date, timeZone)
        if quietStartMinutes < quietEndMinutes { return m >= quietStartMinutes && m < quietEndMinutes }
        return m >= quietStartMinutes || m < quietEndMinutes
    }
}

/// One card for the panel (already unmasked, no em or en dashes).
public struct ProactiveCard: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable, Equatable {
        case brief, meeting, openLoop = "open_loop", replyNudge = "reply_nudge", watcher, reminder, memoryReview = "memory_review"
    }
    public struct Action: Sendable, Equatable, Identifiable {
        public var id: String
        public var label: String
        public var primary: Bool
        public init(_ id: String, _ label: String, primary: Bool = false) {
            self.id = id
            self.label = label
            self.primary = primary
        }
    }
    public struct Row: Sendable, Equatable, Identifiable {
        public var id: String
        public var glyph: String
        public var text: String
        public var detail: String?
        /// Per-row buttons (memory review: Keep / Forget).
        public var actions: [Action]
        public init(id: String, glyph: String, text: String, detail: String? = nil, actions: [Action] = []) {
            self.id = id
            self.glyph = glyph
            self.text = text
            self.detail = detail
            self.actions = actions
        }
    }

    /// Dedupe key ("meeting:<event>:<start>", "brief:2026-11-21", "watch:<id>").
    public var id: String
    public var kind: Kind
    public var badge: String
    public var title: String
    /// One line to say when speaking is on.
    public var spoken: String?
    public var rows: [Row]
    public var actions: [Action]
    /// Link the primary "Open" action opens (Meet, Gmail).
    public var url: String?
    /// Watcher id (watcher / reminder cards).
    public var watcherID: String?
    /// Open-loop ids the card nudged about.
    public var loopIDs: [Int64]

    public init(
        id: String, kind: Kind, badge: String, title: String, spoken: String? = nil, rows: [Row] = [], actions: [Action] = [],
        url: String? = nil, watcherID: String? = nil, loopIDs: [Int64] = []
    ) {
        self.id = id
        self.kind = kind
        self.badge = badge
        self.title = title
        self.spoken = spoken
        self.rows = rows
        self.actions = actions
        self.url = url
        self.watcherID = watcherID
        self.loopIDs = loopIDs
    }

    /// Nudges count toward the hourly limit; watchers, reminders, the brief and the review don't.
    public var isNudge: Bool { [.meeting, .openLoop, .replyNudge].contains(kind) }
}

/// What a card button did, for the app to finish.
public enum ProactiveActionResult: Sendable, Equatable {
    case none
    case openURL(String)
    case openApp(bundleID: String)
    /// A short line to show ("Forgotten.").
    case notice(String)
    /// The card changed (a review row was kept or forgotten): show this one instead.
    case update(ProactiveCard)
    /// Close the card.
    case close
}

/// Where the engine reads from. Everything is optional: a missing source is skipped (Google not connected,
/// WhatsApp closed) and the brief says what it couldn't see.
public struct ProactiveSources: Sendable {
    public var calendar: (@Sendable () async -> (any CalendarService)?)?
    public var gmail: (@Sendable () async -> (any MailService)?)?
    public var whatsapp: (@Sendable () async -> (any WhatsAppService)?)?
    /// WhatsApp is open and readable. Polls never launch WhatsApp just to look.
    public var whatsappReady: @Sendable () async -> Bool
    public var memory: MemoryStore?
    public var shell: any ShellExecuting
    /// Contacts for masking the brief before it goes to the model.
    public var knownEntities: @Sendable () async -> [KnownEntity]

    public init(
        calendar: (@Sendable () async -> (any CalendarService)?)? = nil, gmail: (@Sendable () async -> (any MailService)?)? = nil,
        whatsapp: (@Sendable () async -> (any WhatsAppService)?)? = nil, whatsappReady: @escaping @Sendable () async -> Bool = { false },
        memory: MemoryStore? = nil, shell: any ShellExecuting = LoginShellExecutor(),
        knownEntities: @escaping @Sendable () async -> [KnownEntity] = { [] }
    ) {
        self.calendar = calendar
        self.gmail = gmail
        self.whatsapp = whatsapp
        self.whatsappReady = whatsappReady
        self.memory = memory
        self.shell = shell
        self.knownEntities = knownEntities
    }
}

public actor ProactiveEngine {
    private let store: ProactiveStore
    private let sources: ProactiveSources
    private let llm: LLMClient?
    private let prompts: PromptLibrary?
    private let clock: any OmiClock
    private let timeZone: TimeZone
    private var prefs: ProactivePrefs
    private var ownerName: String

    private var briefCache: (day: String, card: ProactiveCard)?
    private var events: (fetched: Date, day: String, list: [CalendarClient.Event])?
    private var lastWhatsAppPoll: Date?
    private var lastMailPoll: Date?
    /// How often each source is polled for watchers and nudges.
    public var whatsappInterval: TimeInterval = 45
    public var mailInterval: TimeInterval = 180
    public var calendarInterval: TimeInterval = 300

    public init(
        store: ProactiveStore, sources: ProactiveSources, llm: LLMClient? = nil, prompts: PromptLibrary? = nil, ownerName: String = "",
        clock: any OmiClock = SystemClock(), timeZone: TimeZone = TimeZone(identifier: "Asia/Kolkata") ?? .current,
        prefs: ProactivePrefs = ProactivePrefs()
    ) {
        self.store = store
        self.sources = sources
        self.llm = llm
        self.prompts = prompts
        self.clock = clock
        self.timeZone = timeZone
        self.prefs = prefs
        self.ownerName = ownerName
    }

    public func update(prefs: ProactivePrefs) { self.prefs = prefs }
    /// Poll intervals in seconds (tests use 0).
    public func setIntervals(whatsapp: TimeInterval? = nil, mail: TimeInterval? = nil, calendar: TimeInterval? = nil) {
        if let whatsapp { whatsappInterval = whatsapp }
        if let mail { mailInterval = mail }
        if let calendar { calendarInterval = calendar }
    }
    public func update(ownerName: String) { self.ownerName = ownerName }
    public var currentPrefs: ProactivePrefs { prefs }

    // MARK: - Entry points

    /// The owner is at the Mac (first input after idle, unlock, wake word, ⌥). Returns the morning brief or the weekly
    /// memory review when one is due. The app shows it and calls `delivered`.
    public func noteActivity() async -> ProactiveCard? {
        let now = clock.now
        if let brief = await dueBrief(now) { return brief }
        return await dueReview(now)
    }

    /// Periodic check (every ~30 s while Omi may interrupt): fired watchers and reminders first, then nudges within
    /// the hourly limit and outside quiet hours.
    public func tick() async -> [ProactiveCard] {
        let now = clock.now
        _ = try? await store.expireOld()
        var cards = await checkWatchers(now)
        if prefs.nudgesEnabled, !prefs.isQuiet(now, timeZone: timeZone) {
            let shown = (try? await store.shownCount(kinds: Self.nudgeKinds, since: now.addingTimeInterval(-3_600))) ?? 0
            let budget = prefs.maxNudgesPerHour - shown
            if budget > 0 { cards += Array(await nudges(now).prefix(budget)) }
        }
        return cards
    }

    /// The app showed `card`: log it (rate limits, once a day) and close what it was about.
    public func delivered(_ card: ProactiveCard) async {
        let now = clock.now
        try? await store.logShown(key: card.id, kind: card.kind.rawValue)
        switch card.kind {
        case .brief:
            try? await store.setState("brief.lastDay", dayKey(now))
            briefCache = nil
        case .memoryReview:
            try? await store.setState("review.last", String(now.timeIntervalSince1970))
        case .watcher, .reminder:
            if let id = card.watcherID { try? await store.setStatus(id, .fired) }
        case .openLoop, .replyNudge:
            for id in card.loopIDs { try? await sources.memory?.markNudged(id) }
        case .meeting:
            break
        }
        Log.event(.agent, "proactive_shown", ["kind": .identifier(card.kind.rawValue)])
    }

    /// A card button. `row` is the row id for per-row buttons.
    public func perform(_ action: String, row: String? = nil, on card: ProactiveCard) async -> ProactiveActionResult {
        switch action {
        case "open":
            return card.url.map(ProactiveActionResult.openURL) ?? .close
        case "open_whatsapp":
            return .openApp(bundleID: "net.whatsapp.WhatsApp")
        case "keep", "forget":
            guard let row, let id = Int64(row), let memory = sources.memory else { return .none }
            if action == "keep" { try? await memory.confirm(id) } else { try? await memory.forget(id) }
            var next = card
            next.rows.removeAll { $0.id == row }
            return next.rows.isEmpty ? .notice(action == "keep" ? "Kept." : "Forgotten.") : .update(next)
        case "keep_all":
            if let memory = sources.memory {
                for r in card.rows { if let id = Int64(r.id) { try? await memory.confirm(id) } }
            }
            return .notice("Great, I'll keep all of that.")
        case "loop_done":
            if let memory = sources.memory { for id in card.loopIDs { try? await memory.closeLoop(id) } }
            return .notice("Marked done.")
        case "snooze":
            let now = clock.now
            let at = now.addingTimeInterval(10 * 60)
            let note = card.rows.first?.text
            try? await store.add(WatcherRecord(
                id: OmiID.make(at: now), kind: .time, condition: "snoozed: " + (note ?? card.title), note: note, fireAt: at,
                createdAt: now, expiresAt: at.addingTimeInterval(86_400)))
            return .notice("Okay, again in 10 minutes.")
        default:
            return .close
        }
    }

    /// Builds the brief now (tests, "give me my brief").
    public func briefNow() async -> ProactiveCard { await makeBrief(clock.now) }

    // MARK: - Morning brief (D1)

    private func dueBrief(_ now: Date) async -> ProactiveCard? {
        guard prefs.briefEnabled, !prefs.isQuiet(now, timeZone: timeZone) else { return nil }
        let minute = Self.minuteOfDay(now, timeZone)
        guard minute >= prefs.briefMinutes, minute < prefs.briefMinutes + 8 * 60 else { return nil }
        let day = dayKey(now)
        guard (try? await store.state("brief.lastDay")) != day else { return nil }
        if let cached = briefCache, cached.day == day { return cached.card }
        let card = await makeBrief(now)
        briefCache = (day, card)
        return card
    }

    struct BriefData: Sendable {
        var events: [CalendarClient.Event]?
        var mail: [GmailClient.Message]?
        var chats: [WhatsAppUI.ChatRow]?
        var loops: [OpenLoop] = []
    }

    func gatherBrief(_ now: Date) async -> BriefData {
        let end = endOfDay(now)
        async let events = Self.briefEvents(sources, clock, from: now, to: end)
        async let mail = Self.briefMail(sources, clock)
        async let chats = Self.briefChats(sources, clock)
        var data = BriefData(events: await events, mail: await mail, chats: await chats)
        if let loops = try? await sources.memory?.openLoops() {
            data.loops = Array(loops.filter { $0.ownerSide == "me" && ($0.dueAt.map { $0 <= end } ?? false) }.prefix(5))
        }
        return data
    }

    /// nil = not connected; [] = connected, nothing there (or too slow).
    static func briefEvents(_ sources: ProactiveSources, _ clock: any OmiClock, from: Date, to: Date) async -> [CalendarClient.Event]? {
        guard let calendar = await sources.calendar?() else { return nil }
        return await Race.run(timeout: .seconds(6), clock: clock) {
            (try? await calendar.agenda(from: from, to: to, calendar: "primary")) ?? []
        } ?? []
    }

    static func briefMail(_ sources: ProactiveSources, _ clock: any OmiClock) async -> [GmailClient.Message]? {
        guard let gmail = await sources.gmail?() else { return nil }
        return await Race.run(timeout: .seconds(6), clock: clock) {
            (try? await gmail.inbox(query: importantMailQuery, max: 6)) ?? []
        } ?? []
    }

    static func briefChats(_ sources: ProactiveSources, _ clock: any OmiClock) async -> [WhatsAppUI.ChatRow]? {
        guard await sources.whatsappReady(), let wa = await sources.whatsapp?() else { return nil }
        return await Race.run(timeout: .seconds(6), clock: clock) {
            ((try? await wa.chatList(front: false).rows) ?? []).filter { $0.unread > 0 }
        } ?? []
    }

    static let importantMailQuery = "in:inbox is:unread is:important newer_than:1d -category:promotions -category:social"

    func makeBrief(_ now: Date) async -> ProactiveCard {
        let data = await gatherBrief(now)
        var rows: [ProactiveCard.Row] = []
        let timed = (data.events ?? []).filter { !$0.allDay }
        for e in timed.prefix(4) {
            rows.append(.init(id: "event:" + e.id, glyph: "◷", text: e.title, detail: e.start.map { clockText($0) }))
        }
        if let mail = data.mail, !mail.isEmpty {
            for m in mail.prefix(3) {
                rows.append(.init(id: "mail:" + m.id, glyph: "✉", text: m.subject.isEmpty ? "(no subject)" : m.subject,
                                  detail: Self.senderName(m.from)))
            }
        }
        if let chats = data.chats, !chats.isEmpty {
            let names = chats.prefix(4).map { "\($0.name) (\($0.unread))" }.joined(separator: ", ")
            rows.append(.init(id: "whatsapp", glyph: "💬", text: names, detail: "WhatsApp"))
        }
        for loop in data.loops.prefix(3) {
            rows.append(.init(id: "loop:\(loop.id)", glyph: "☐", text: loop.text, detail: "Due"))
        }
        if data.events == nil && data.mail == nil {
            rows.append(.init(id: "google", glyph: "ⓘ", text: "Connect Google in Settings to see your calendar and mail here."))
        }
        let line = await briefLine(data, now: now) ?? fallbackLine(data, now: now)
        return ProactiveCard(
            id: "brief:" + dayKey(now), kind: .brief, badge: "Morning brief", title: line, spoken: line, rows: rows,
            actions: [.init("dismiss", "Thanks", primary: true)])
    }

    /// One masked LLM call (chat job, no tools): the spoken line. nil → the fallback line.
    func briefLine(_ data: BriefData, now: Date) async -> String? {
        guard let llm, let prompts, let system = try? prompts.render(.brief, ["owner_name": ownerName.isEmpty ? "the owner" : ownerName])
        else { return nil }
        let session = MaskSession()
        let first = ownerName.split(separator: " ").first.map(String.init)
        let masker = Masker(entities: await sources.knownEntities(), session: session,
                            options: MaskerOptions(ownerFirstName: first, doNotMask: ["Omi", "WhatsApp", "Gmail"], useNameTagger: true))
        func m(_ s: String) -> String { masker.mask(s, dataClass: .c2, sensitiveAllowed: false).text }
        var lines = ["Now: " + Self.longDate(now, timeZone)]
        if let events = data.events {
            let list = events.filter { !$0.allDay }.prefix(6).map { e in (e.start.map { clockText($0) + " " } ?? "") + m(e.title) }
            lines.append("Calendar today: " + (list.isEmpty ? "nothing left" : list.joined(separator: "; ")))
        } else {
            lines.append("Calendar: not connected")
        }
        if let mail = data.mail {
            let list = mail.prefix(5).map { "From " + m(Self.senderName($0.from)) + ": " + m($0.subject) }
            lines.append("Important unread email: " + (list.isEmpty ? "none"
                : UntrustedContent.wrap(list.joined(separator: "\n"), source: "gmail:inbox")))
        }
        if let chats = data.chats {
            let list = chats.prefix(6).map { m($0.name) + " (\($0.unread))" }
            lines.append("WhatsApp unread: " + (list.isEmpty ? "none" : list.joined(separator: ", ")))
        }
        if !data.loops.isEmpty {
            lines.append("Due: " + data.loops.map { m($0.text) }.joined(separator: "; "))
        }
        let request = LLMRequest(
            job: .chat, messages: [.system(system), .user(lines.joined(separator: "\n"))], maxOutputTokens: 160,
            maskedExcerpt: "brief\n" + lines.joined(separator: "\n"))
        guard let completion = await Race.run(timeout: .seconds(12), clock: clock, { try? await llm.complete(request) }),
              let completion
        else { return nil }
        let text = ReplyStyle.scrubDashes(session.unmask(completion.text)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains("⟨") else { return nil }
        let words = text.split(separator: " ")
        return words.count > 45 ? words.prefix(45).joined(separator: " ") + "…" : text
    }

    func fallbackLine(_ data: BriefData, now: Date) -> String {
        var parts: [String] = []
        let timed = (data.events ?? []).filter { !$0.allDay }
        if let first = timed.first {
            let when = first.start.map { " at " + clockText($0) } ?? ""
            parts.append(timed.count == 1 ? "One meeting today: \(first.title)\(when)." : "\(timed.count) meetings today, first \(first.title)\(when).")
        } else if data.events != nil {
            parts.append("No more meetings today.")
        }
        var waiting: [String] = []
        if let n = data.mail?.count, n > 0 { waiting.append(n == 1 ? "1 important email" : "\(n) important emails") }
        if let n = data.chats?.count, n > 0 { waiting.append(n == 1 ? "1 WhatsApp chat" : "\(n) WhatsApp chats") }
        if !waiting.isEmpty { parts.append(waiting.joined(separator: " and ") + " waiting.") }
        if !data.loops.isEmpty { parts.append(data.loops.count == 1 ? "One promise is due today." : "\(data.loops.count) promises are due today.") }
        let greeting = Self.minuteOfDay(now, timeZone) < 12 * 60 ? "Good morning!" : "Hi!"
        return ([greeting] + (parts.isEmpty ? ["The day looks clear."] : parts)).joined(separator: " ")
    }

    // MARK: - Nudges (D2)

    static let nudgeKinds = [ProactiveCard.Kind.meeting, .openLoop, .replyNudge].map(\.rawValue)

    func nudges(_ now: Date) async -> [ProactiveCard] {
        var out: [ProactiveCard] = []
        for e in await todayEvents(now) where !e.allDay {
            guard let start = e.start else { continue }
            let lead = start.timeIntervalSince(now)
            guard lead > 30, lead <= 6 * 60 else { continue }
            let key = "meeting:\(e.id):\(Int(start.timeIntervalSince1970))"
            if (try? await store.lastShown(key: key)) != nil { continue }
            let minutes = max(1, Int((lead / 60).rounded()))
            out.append(ProactiveCard(
                id: key, kind: .meeting, badge: "Meeting", title: Self.meetingTitle(e.title, minutes: minutes),
                spoken: Self.meetingTitle(e.title, minutes: minutes) + (e.meetLink != nil ? " Open it?" : ""),
                rows: [.init(id: "event", glyph: "◷", text: e.title, detail: clockText(start))],
                actions: e.meetLink != nil ? [.init("open", "Open", primary: true), .init("dismiss", "Later")] : [.init("dismiss", "OK", primary: true)],
                url: e.meetLink))
        }
        guard let memory = sources.memory, let loops = try? await memory.openLoops() else { return out }
        let day = dayKey(now)
        let end = endOfDay(now)
        func fresh(_ l: OpenLoop) -> Bool { l.nudgedAt.map { now.timeIntervalSince($0) >= 86_400 } ?? true }
        let due = loops.filter { $0.ownerSide == "me" && fresh($0) && ($0.dueAt.map { $0 <= end } ?? false) }
        if !due.isEmpty, (try? await store.lastShown(key: "loops:" + day)) == nil {
            let title = due.count == 1 ? "Due today: " + Self.sentence(due[0].text) : "\(due.count) things are due today."
            out.append(ProactiveCard(
                id: "loops:" + day, kind: .openLoop, badge: "Due today", title: title, spoken: title,
                rows: due.prefix(4).map { .init(id: "loop:\($0.id)", glyph: "☐", text: $0.text, detail: $0.dueAt.map { clockText($0) }) },
                actions: [.init("loop_done", "Done", primary: true), .init("dismiss", "Later")], loopIDs: due.map(\.id)))
        }
        if let reply = loops.first(where: { l in
            l.ownerSide == "me" && l.dueAt == nil && fresh(l) && now.timeIntervalSince(l.createdAt) >= 4 * 3_600 && Self.isReplyPromise(l.text)
        }) {
            let key = "reply:\(reply.id):" + day
            if (try? await store.lastShown(key: key)) == nil {
                let title = "You said you'd " + Self.lowerFirst(Self.sentence(reply.text))
                out.append(ProactiveCard(
                    id: key, kind: .replyNudge, badge: "Reminder", title: title, spoken: title,
                    rows: [.init(id: "loop:\(reply.id)", glyph: "↩", text: reply.text)],
                    actions: [.init("loop_done", "Done", primary: true), .init("dismiss", "Later")], loopIDs: [reply.id]))
            }
        }
        return out
    }

    static func meetingTitle(_ title: String, minutes: Int) -> String {
        "\(title) starts in \(minutes) \(minutes == 1 ? "minute" : "minutes")."
    }

    static func isReplyPromise(_ text: String) -> Bool {
        text.lowercased().range(of: #"\b(reply|respond|get back|revert|answer|write back|call back|message|text|email|jawab)\b"#,
                                options: .regularExpression) != nil
    }

    private func todayEvents(_ now: Date) async -> [CalendarClient.Event] {
        let day = dayKey(now)
        if let e = events, e.day == day, now.timeIntervalSince(e.fetched) < calendarInterval { return e.list }
        guard let calendar = await sources.calendar?() else { return [] }
        let start = Calendar.current.date(byAdding: .hour, value: -1, to: now) ?? now
        let end = endOfDay(now)
        let clock = self.clock
        let list = await Race.run(timeout: .seconds(8), clock: clock) {
            try? await calendar.agenda(from: start, to: end, calendar: "primary")
        } ?? nil
        guard let list else { return events?.list ?? [] }
        events = (now, day, list)
        return list
    }

    // MARK: - Watchers and reminders (D3)

    func checkWatchers(_ now: Date) async -> [ProactiveCard] {
        guard let active = try? await store.active(), !active.isEmpty else { return [] }
        var out: [ProactiveCard] = []
        var chats: [WhatsAppUI.ChatRow]?
        if active.contains(where: { $0.kind == .whatsappReply }),
           lastWhatsAppPoll.map({ now.timeIntervalSince($0) >= whatsappInterval }) ?? true, await sources.whatsappReady(),
           let wa = await sources.whatsapp?() {
            lastWhatsAppPoll = now
            chats = try? await wa.chatList(front: false).rows   // background: never moves focus
        }
        var mail: (any MailService)?
        if active.contains(where: { $0.kind == .emailFrom }), lastMailPoll.map({ now.timeIntervalSince($0) >= mailInterval }) ?? true {
            lastMailPoll = now
            mail = await sources.gmail?()
        }
        for w in active {
            switch w.kind {
            case .time:
                guard let at = w.fireAt, at <= now else { continue }
                let note = w.note.map(Self.sentence) ?? w.condition
                out.append(ProactiveCard(
                    id: "watch:" + w.id, kind: .reminder, badge: "Reminder", title: note, spoken: "Reminder: " + Self.lowerFirst(note),
                    rows: [], actions: [.init("dismiss", "Done", primary: true), .init("snooze", "In 10 min")], watcherID: w.id))
            case .whatsappReply:
                guard let chats, let target = w.target, let row = Self.chat(target, in: chats) else { continue }
                guard let base = WatchBaseline.parse(w.baseline) else {
                    try? await store.updateBaseline(w.id, WatchBaseline(preview: row.preview, unread: row.unread).json)
                    continue
                }
                let changed = row.preview != (base.preview ?? "") || row.unread > (base.unread ?? 0)
                if row.unread > 0, changed {
                    out.append(ProactiveCard(
                        id: "watch:" + w.id, kind: .watcher, badge: "WhatsApp", title: "\(row.name) replied on WhatsApp.",
                        spoken: "\(row.name) replied on WhatsApp.",
                        rows: row.preview.isEmpty ? [] : [.init(id: "preview", glyph: "💬", text: row.preview)],
                        actions: [.init("open_whatsapp", "Open WhatsApp", primary: true), .init("dismiss", "OK")], watcherID: w.id))
                } else {
                    try? await store.markChecked(w.id)
                }
            case .emailFrom:
                guard let mail, let target = w.target else { continue }
                let seen = Set(WatchBaseline.parse(w.baseline)?.ids ?? [])
                guard let messages = try? await mail.inbox(query: EmailWatch.query(target), max: 5) else { continue }
                if let new = messages.first(where: { !seen.contains($0.id) }) {
                    let who = Self.senderName(new.from)
                    out.append(ProactiveCard(
                        id: "watch:" + w.id, kind: .watcher, badge: "Gmail", title: "New email from \(who).",
                        spoken: "New email from \(who).", rows: [.init(id: "mail", glyph: "✉", text: new.subject)],
                        actions: [.init("open", "Open Gmail", primary: true), .init("dismiss", "OK")],
                        url: "https://mail.google.com/mail/u/0/#inbox/" + new.threadID, watcherID: w.id))
                } else {
                    try? await store.markChecked(w.id)
                }
            case .buildDone:
                guard let path = w.target else { continue }
                let pids = WatchBaseline.parse(w.baseline)?.pids ?? []
                let name = w.note ?? (path as NSString).lastPathComponent
                if pids.isEmpty {
                    let found = await BuildProbe.buildPIDs(in: path, shell: sources.shell)
                    if found.isEmpty { try? await store.markChecked(w.id) } else { try? await store.updateBaseline(w.id, WatchBaseline(pids: found).json) }
                    continue
                }
                if await BuildProbe.alive(pids, shell: sources.shell).isEmpty {
                    out.append(ProactiveCard(
                        id: "watch:" + w.id, kind: .watcher, badge: "Build", title: "The build in \(name) finished.",
                        spoken: "The build in \(name) finished.", actions: [.init("dismiss", "OK", primary: true)], watcherID: w.id))
                } else {
                    try? await store.markChecked(w.id)
                }
            }
        }
        return out
    }

    static func chat(_ target: String, in chats: [WhatsAppUI.ChatRow]) -> WhatsAppUI.ChatRow? {
        if let exact = chats.first(where: { $0.name == target }) { return exact }
        let t = target.lowercased()
        return chats.first { $0.name.lowercased() == t } ?? chats.first { $0.name.lowercased().hasPrefix(t) }
            ?? chats.first { $0.name.lowercased().contains(t) }
    }

    // MARK: - Weekly memory review (B3)

    private func dueReview(_ now: Date) async -> ProactiveCard? {
        guard prefs.memoryReview, !prefs.isQuiet(now, timeZone: timeZone), let memory = sources.memory else { return nil }
        guard let raw = try? await store.state("review.last"), let seconds = Double(raw) else {
            // First run: the first review covers the coming week.
            try? await store.setState("review.last", String(now.timeIntervalSince1970))
            return nil
        }
        let last = Date(timeIntervalSince1970: seconds)
        guard now.timeIntervalSince(last) >= 7 * 86_400 else { return nil }
        // Not right after the brief: one card per moment.
        if let shown = (try? await store.lastShown(key: "brief:" + dayKey(now))), now.timeIntervalSince(shown) < 3_600 { return nil }
        let items = (try? await memory.factsLearned(since: last, limit: 10)) ?? []
        guard !items.isEmpty else {
            try? await store.setState("review.last", String(now.timeIntervalSince1970))
            return nil
        }
        return Self.reviewCard(items, day: dayKey(now))
    }

    /// Builds the review card now (tests, Settings → Memory "Review now").
    public func reviewNow(since: Date) async -> ProactiveCard? {
        guard let memory = sources.memory, let items = try? await memory.factsLearned(since: since, limit: 10), !items.isEmpty else {
            return nil
        }
        return Self.reviewCard(items, day: dayKey(clock.now))
    }

    static func reviewCard(_ items: [(fact: Fact, previous: String?)], day: String) -> ProactiveCard {
        let rows = items.map { item in
            ProactiveCard.Row(
                id: String(item.fact.id), glyph: item.previous == nil ? "✦" : "↻", text: item.fact.text,
                detail: item.previous.map { "Was: " + $0 } ?? (item.fact.tentative ? "Not sure" : nil),
                actions: [.init("keep", "Keep"), .init("forget", "Forget")])
        }
        let title = items.count == 1 ? "One new thing I learned about you this week." : "\(items.count) things I learned about you this week."
        return ProactiveCard(
            id: "review:" + day, kind: .memoryReview, badge: "What I know about you", title: title, spoken: title, rows: rows,
            actions: [.init("keep_all", "All good", primary: true), .init("dismiss", "Later")])
    }

    // MARK: - Helpers

    static func minuteOfDay(_ date: Date, _ tz: TimeZone) -> Int {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        let c = cal.dateComponents([.hour, .minute], from: date)
        return (c.hour ?? 0) * 60 + (c.minute ?? 0)
    }

    func dayKey(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    func endOfDay(_ date: Date) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let start = cal.startOfDay(for: date)
        return cal.date(byAdding: .day, value: 1, to: start) ?? date.addingTimeInterval(86_400)
    }

    func clockText(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "h:mm a"
        return f.string(from: date)
    }

    static func longDate(_ date: Date, _ tz: TimeZone) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_IN")
        f.timeZone = tz
        f.dateFormat = "EEEE d MMMM, h:mm a"
        return f.string(from: date)
    }

    /// "Rahul Mehta <rahul@x.com>" → "Rahul Mehta".
    static func senderName(_ from: String) -> String {
        if let lt = from.firstIndex(of: "<") {
            let name = from[..<lt].trimmingCharacters(in: CharacterSet(charactersIn: " \""))
            if !name.isEmpty { return name }
        }
        return from.trimmingCharacters(in: CharacterSet(charactersIn: " <>\""))
    }

    static func sentence(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = t.last else { return t }
        return ".!?".contains(last) ? t : t + "."
    }

    static func lowerFirst(_ s: String) -> String {
        guard let first = s.first, first.isUppercase else { return s }
        // Keep names and acronyms ("Rahul", "PR") as they are; lower only ordinary words ("Reply" → "reply").
        let word = s.prefix { $0.isLetter }
        if word.count > 1, word.dropFirst().allSatisfy(\.isUppercase) { return s }
        return ["Reply", "Send", "Call", "Message", "Text", "Email", "Get", "Respond", "Write", "Check", "Pay", "Book", "Finish", "Share",
                "Review", "Buy", "Ask", "Tell", "Answer", "Revert", "Submit", "Fix", "Follow"].contains(String(word))
            ? first.lowercased() + s.dropFirst() : s
    }
}
