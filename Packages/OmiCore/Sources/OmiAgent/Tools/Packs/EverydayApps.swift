import Foundation
import OmiLLM
import OmiPrivacy
import OmiTools

extension ToolPack {
    /// Apple Reminders (EventKit).
    public static let reminders: ToolPack = "reminders"
    /// Apple Mail (AppleScript).
    public static let mail: ToolPack = "mail"
}

/// Apple Reminders on this Mac ("remind me at 6" is a reminder with a due time).
enum RemindersPack {
    static let all: [ToolDefinition] = [list, add, complete]
    static let notReady = "Apple Reminders isn't available here."

    static func line(_ r: AppleEventKit.Reminder) -> String {
        guard let due = r.due else { return r.title }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_IN")
        f.timeZone = TimeZone(identifier: "Asia/Kolkata")
        f.dateFormat = "d MMM h:mm a"
        return "\(r.title) (due \(f.string(from: due)))"
    }

    static let list = ToolDefinition(
        name: "reminders.list", description: "Open items in the owner's Apple Reminders (optionally one list, e.g. 'Groceries').",
        schema: .object([.init("list", .string(description: "Reminders list name"), required: false)]),
        risk: .safe, timeout: .seconds(15), pack: .reminders, outputClass: .c2
    ) { args, ctx in
        guard let ek = ctx.services.localCalendar else { return .fail(notReady) }
        let items = try await ek.reminders(list: args.string("list"))
        let data = BridgeJSON.array(items.prefix(30).map { r -> BridgeJSON in
            ["id": .string(r.id), "title": .string(r.title), "due": ToolKit.iso(r.due), "list": .string(r.list)]
        })
        guard !items.isEmpty else { return .ok("No open reminders.", data: data) }
        // Spoken as is by the instant rule: the count plus the next three due (soonest first), the rest stay in data.
        let now = Date()
        let next = items.sorted { a, b in
            switch (a.due, b.due) {
            case let (x?, y?): return (x >= now) == (y >= now) ? x < y : x >= now
            case (.some, .none): return true
            default: return false
            }
        }
        let head = items.count == 1 ? "1 open reminder: " : "\(items.count) open reminders. Next: "
        return .ok(head + next.prefix(3).map(line).joined(separator: "; ") + ".", data: data)
    }

    static let add = ToolDefinition(
        name: "reminders.add",
        description: "Add an item to the owner's Apple Reminders app ('add milk to my reminders', 'put it in my Groceries list'). "
            + "For 'remind me at 6', set due: Reminders notifies at that time.",
        schema: .object([
            .init("title", .string()), .init("due", .string(description: "ISO date-time, if it has one"), required: false),
            .init("list", .string(description: "Reminders list name"), required: false),
        ]),
        risk: .reversible, timeout: .seconds(15), pack: .reminders, outputClass: .c2
    ) { args, ctx in
        guard let ek = ctx.services.localCalendar else { return .fail(notReady) }
        let title = try ToolKit.required(args, "title")
        let due = ToolKit.date(args.string("due"))
        let id = try await ek.addReminder(title: title, due: due, list: args.string("list"))
        let stored = try await ek.reminders(list: args.string("list")).contains { $0.id == id }
        return ToolResult.result(ok: true, summary: "Added “\(title)” to Reminders.", data: ["id": .string(id)],
                                 verification: stored ? .verified : .unverified("not found after saving"), undo: nil)
    }

    static let complete = ToolDefinition(
        name: "reminders.complete", description: "Mark an Apple Reminders item done: its id from reminders.list, or its title.",
        schema: .object([.init("reminder", .string(description: "Id or title"))]),
        risk: .reversible, timeout: .seconds(15), pack: .reminders, outputClass: .c2
    ) { args, ctx in
        guard let ek = ctx.services.localCalendar else { return .fail(notReady) }
        let query = try ToolKit.required(args, "reminder")
        let open = try await ek.reminders()
        let lower = query.lowercased()
        let matches = open.filter { $0.id == query } + open.filter { $0.id != query && $0.title.lowercased() == lower }
        let fuzzy = matches.isEmpty ? open.filter { $0.title.lowercased().contains(lower) } : matches
        guard let target = fuzzy.first else { return .fail("I couldn't find an open reminder called \(query).") }
        if fuzzy.count > 1, matches.isEmpty {
            return .fail("Which one: " + fuzzy.prefix(3).map(\.title).joined(separator: " or ") + "?",
                         data: .array(fuzzy.prefix(3).map { .string($0.title) }))
        }
        guard try ek.setCompleted(target.id, true) else { return .fail("I couldn't find that reminder.") }
        let stillOpen = try await ek.reminders().contains { $0.id == target.id }
        return .ok("Marked “\(target.title)” done.", data: ["id": .string(target.id)], verified: !stillOpen)
    }
}

/// Apple Mail on this Mac (AppleScript). Gmail over the API stays in the gmail pack.
enum MailPack {
    static let all: [ToolDefinition] = [unread, latest, draft, send]

    static let unread = ToolDefinition(
        name: "mail.unread_count", description: "How many unread emails are in Apple Mail's inbox.",
        schema: .object([]), risk: .safe, timeout: .seconds(20), pack: .mail
    ) { _, _ in await AppleMailTools.unreadCount() }

    static let latest = ToolDefinition(
        name: "mail.latest", description: "Sender and subject of the newest emails in Apple Mail's inbox (unread only if asked).",
        schema: .object([
            .init("limit", .integer(minimum: 1, maximum: 15), required: false),
            .init("unread_only", .boolean(), required: false),
        ]),
        risk: .safe, timeout: .seconds(25), pack: .mail, outputClass: .c2, untrustedOutput: true
    ) { args, _ in
        await AppleMailTools.latest(limit: args.int("limit") ?? 5, unreadOnly: args.bool("unread_only") ?? false)
    }

    static let draft = ToolDefinition(
        name: "mail.draft",
        description: "Write an email in Apple Mail and leave it open for the owner to check (not sent). Body in the owner's voice.",
        schema: .object([.init("to", .string(description: "Email address(es)")), .init("subject", .string()), .init("body", .string())]),
        risk: .reversible, timeout: .seconds(20), pack: .mail, outputClass: .c2
    ) { args, _ in
        await AppleMailTools.compose(to: try ToolKit.required(args, "to"), subject: args.string("subject") ?? "",
                                     body: try ToolKit.required(args, "body"), send: false)
    }

    static let send = ToolDefinition(
        name: "mail.send", description: "Send an email from Apple Mail (the owner confirms first). Body in the owner's voice and language.",
        schema: .object([.init("to", .string(description: "Email address(es)")), .init("subject", .string()), .init("body", .string())]),
        risk: .risky, timeout: .seconds(30), pack: .mail, sendsContent: true, outputClass: .c2,
        preview: { args in
            let to = args.string("to") ?? "them"
            return PreviewText(title: "Send email", spoken: "Send this email to \(to)?", spokenHinglish: "\(to) को ईमेल भेज दूँ?",
                               editableField: "body")
        }
    ) { args, _ in
        await AppleMailTools.compose(to: try ToolKit.required(args, "to"), subject: args.string("subject") ?? "",
                                     body: try ToolKit.required(args, "body"), send: true)
    }
}

/// Zoom, Google Meet, Teams and Slack links, and joining the next meeting from the calendar.
enum LinksPack {
    static let all: [ToolDefinition] = [open, joinMeeting]

    static let open = ToolDefinition(
        name: "links.open",
        description: "Open a Zoom, Google Meet, Teams or Slack link in the right app (Zoom links in the Zoom app, slack.com links in Slack).",
        schema: .object([.init("url", .string())]), risk: .safe, timeout: .seconds(10), pack: .apps, sideEffects: true
    ) { args, _ in await MeetingLinks.open(try ToolKit.required(args, "url")) }

    /// The meeting to join: one happening now (started up to 15 min ago) or the next one with a link today.
    static func pickMeeting(_ events: [AppleEventKit.Event], now: Date) -> AppleEventKit.Event? {
        let withLink = events.filter { $0.link != nil && !$0.allDay && $0.end > now }
        return withLink.first { $0.start <= now.addingTimeInterval(15 * 60) } ?? withLink.first
    }

    static let joinMeeting = ToolDefinition(
        name: "calendar.join_meeting",
        description: "Join the owner's current or next meeting that has a Zoom / Meet / Teams link (from the Mac's calendar).",
        schema: .object([]), risk: .safe, timeout: .seconds(20), pack: .calendar, sideEffects: true, outputClass: .c2
    ) { _, ctx in
        let now = ctx.clock.now
        var events: [AppleEventKit.Event] = []
        if let ek = ctx.services.localCalendar {
            events = try await ek.events(from: now.addingTimeInterval(-3 * 3600), to: now.addingTimeInterval(12 * 3600))
        } else if let google = await ctx.services.calendar?() {
            events = try await google.agenda(from: now.addingTimeInterval(-3 * 3600), to: now.addingTimeInterval(12 * 3600), calendar: "primary")
                .compactMap { e in
                    guard let start = e.start, let end = e.end else { return nil }
                    return AppleEventKit.Event(id: e.id, title: e.title, start: start, end: end, allDay: e.allDay, calendar: "Google", link: e.meetLink)
                }
        } else {
            return .fail(CalendarPack.notConnected)
        }
        guard let meeting = pickMeeting(events, now: now), let link = meeting.link else {
            return .ok("No meeting with a link coming up today.", data: ["noop": true])
        }
        var r = await MeetingLinks.open(link)
        if r.ok { r.summary = "Joining \(meeting.title)." }
        return r
    }
}
