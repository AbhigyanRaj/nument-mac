import Foundation
import OmiLLM
import OmiPrivacy
import OmiTools

/// Spotify (Step 21.1).
enum SpotifyPack {
    static let all: [ToolDefinition] = [control, nowPlaying, play, search]

    static let control = ToolDefinition(
        name: "spotify.control", description: "Play, pause, next or previous in Spotify (a video in Chrome: chrome.media).",
        schema: .object([.init("op", .string(enumValues: SpotifyTools.Op.allCases.map(\.rawValue)))]), risk: .safe,
        timeout: .seconds(8), pack: .spotify, sideEffects: true
    ) { args, ctx in
        guard let op = args.string("op").flatMap(SpotifyTools.Op.init(rawValue:)) else { throw ToolError.badArguments("op") }
        return op == .pause ? await pauseAnything(chrome: ctx.services.chrome) : await SpotifyTools.control(op)
    }

    /// "Pause the music": Spotify if it is actually playing, else a Chrome tab that is playing sound (YouTube etc.).
    /// Says what it found; never "paused" without a read-back.
    static func pauseAnything(chrome: ChromeTools?) async -> ToolResult {
        let spotify = await SpotifyTools.control(.pause)
        guard spotify.data["noop"]?.boolValue == true else { return spotify }
        guard let chrome else { return spotify }
        switch await chrome.pauseAudible() {
        case .result(let r): return r
        case .nothingPlaying: return .ok("Nothing's playing in Spotify or Chrome.", data: ["noop": true])
        case .unreadable: return .ok("\(spotify.summary) I couldn't check Chrome.", data: ["noop": true], verified: false)
        }
    }

    static let nowPlaying = ToolDefinition(
        name: "spotify.now_playing", description: "What's playing in Spotify.", schema: .object([]), risk: .safe,
        timeout: .seconds(5), pack: .spotify
    ) { _, _ in await SpotifyTools.nowPlaying() }

    static let play = ToolDefinition(
        name: "spotify.play", description: "Play a song, artist, album or playlist (a search query or a spotify: URI). Put the "
            + "artist in the query when the owner names one ('tum hi ho by arijit singh').",
        schema: .object([
            .init("query", .string(), required: false), .init("uri", .string(description: "spotify:track:…"), required: false),
        ]),
        risk: .safe, timeout: .seconds(25), pack: .spotify, sideEffects: true
    ) { args, ctx in
        if let uri = args.string("uri") { return await SpotifyTools.play(uri: uri) }
        // "tum hi ho song by arijit on spotify" → search "tum hi ho arijit", and the result must be by Arijit.
        let raw = try ToolKit.required(args, "query")
        let wanted = SpotifyQuery.parse(raw)
        let query = SpotifyQuery.clean(raw)
        if let secrets = ctx.services.secrets, let id = try? secrets.get("spotify.clientID"),
           let secret = try? secrets.get("spotify.clientSecret"),
           let uri = await SpotifyTools.searchWebAPI(query, wanted: wanted, clientID: id, clientSecret: secret) {
            let r = await SpotifyTools.play(uri: uri)
            if r.ok, r.verification == .verified { return r }
        }
        // Search in the app and press the best result; verified with AppleScript before it says "Playing".
        return await SpotifyTools.playTopResult(query, wanted: wanted)
    }

    static let search = ToolDefinition(
        name: "spotify.search", description: "Only open Spotify's search page for a query, without playing. To play something use spotify.play.",
        schema: .object([.init("query", .string())]), risk: .safe, timeout: .seconds(5), pack: .spotify, sideEffects: true
    ) { args, _ in SpotifyTools.openSearch(try ToolKit.required(args, "query")) }
}

/// Apple Notes (Step 21.3).
enum NotesPack {
    static let all: [ToolDefinition] = [create, append, search]

    static let create = ToolDefinition(
        name: "notes.create", description: "Create a note in Apple Notes (the owner's words and script).",
        schema: .object([.init("title", .string()), .init("body", .string())]), risk: .reversible, timeout: .seconds(25),
        pack: .notes, outputClass: .c2
    ) { args, _ in await NotesTools.create(title: try ToolKit.required(args, "title"), body: args.string("body") ?? "") }

    static let append = ToolDefinition(
        name: "notes.append", description: "Add text to the end of a note (creates it if missing).",
        schema: .object([.init("title", .string()), .init("text", .string())]), risk: .reversible, timeout: .seconds(25),
        pack: .notes, outputClass: .c2
    ) { args, _ in
        await NotesTools.append(title: try ToolKit.required(args, "title"), text: try ToolKit.required(args, "text"))
    }

    static let search = ToolDefinition(
        name: "notes.search", description: "Find notes by title or text.", schema: .object([.init("query", .string())]),
        risk: .safe, timeout: .seconds(10), pack: .notes, outputClass: .c2
    ) { args, _ in await NotesTools.search(try ToolKit.required(args, "query")) }
}

/// Gmail (Step 19.4). Executors use the injected client; nil → "not connected".
enum GmailPack {
    static let all: [ToolDefinition] = [inbox, send]
    static let notConnected = "Gmail isn't connected. Sign in to Google in Settings → Google."

    static let inbox = ToolDefinition(
        name: "gmail.inbox_summary", description: "Recent unread inbox messages (sender, subject, snippet).",
        schema: .object([.init("query", .string(description: "Gmail search, default unread from the last 2 days"), required: false)]),
        risk: .safe, timeout: .seconds(20), pack: .gmail, outputClass: .c2, untrustedOutput: true
    ) { args, ctx in
        guard let mail = await ctx.services.gmail?() else { return .fail(notConnected) }
        let query = args.string("query") ?? "in:inbox is:unread newer_than:2d -category:promotions -category:social"
        let messages = try await mail.inbox(query: query, max: Minimizer.Limits.inboxItems)
        let minimal = Minimizer.inboxSummary(messages.map { InboxItem(from: $0.from, subject: $0.subject, snippet: $0.snippet) })
        let data = BridgeJSON.array(zip(messages, minimal).map { pair -> BridgeJSON in
            let (m, item) = pair
            return ["from": .string(item.from), "subject": .string(item.subject), "snippet": .string(item.snippet),
             "date": .string(m.date), "unread": .bool(m.unread), "thread_id": .string(m.threadID)]
        })
        return .ok(messages.isEmpty ? "No unread mail." : "\(messages.count) unread.", data: data)
    }

    static let send = ToolDefinition(
        name: "gmail.send",
        description: "Send an email (the owner confirms first). For replies pass thread_id. If you only have a name, find the "
            + "address with gmail.inbox_summary (query 'from:name') before asking. Write the body in the owner's voice and language.",
        schema: .object([
            .init("to", .string(description: "Address or ⟨EMAIL_n⟩ token")), .init("subject", .string()), .init("body", .string()),
            .init("thread_id", .string(), required: false),
        ]),
        risk: .risky, timeout: .seconds(20), pack: .gmail, sendsContent: true, outputClass: .c2,
        preview: { args in
            let to = args.string("to") ?? "them"
            return PreviewText(title: "Send email", spoken: "Send this to \(to)?", spokenHinglish: "\(to) को भेज दूँ?",
                               editableField: "body")
        },
        precheck: { args, _ in
            // A bare name ("Prof Sharma") can't be sent to: look the address up first instead of asking the owner.
            let to = args.string("to") ?? ""
            if to.contains("@") || to.contains("EMAIL") { return .proceed(args) }
            return .fail(.fail("\"\(to)\" isn't an email address. Find it with gmail.inbox_summary (query 'from:\(to.split(separator: " ").last.map(String.init) ?? to)'), "
                + "then call gmail.send again with the address. Ask the owner only if mail has no match."))
        }
    ) { args, ctx in
        guard let mail = await ctx.services.gmail?() else { return .fail(notConnected) }
        let id = try await mail.send(
            to: try ToolKit.required(args, "to"), subject: args.string("subject") ?? "", body: try ToolKit.required(args, "body"),
            threadID: args.string("thread_id"), inReplyTo: nil)
        return .ok("Sent.", data: ["id": .string(id)])
    }
}

/// Google Calendar (Step 19.5).
enum CalendarPack {
    static let all: [ToolDefinition] = [agenda, createEvent]
    static let notConnected = "No calendar is connected. Sign in to Google in Settings → Google, or allow Calendars for Omi."

    static let agenda = ToolDefinition(
        name: "calendar.agenda", description: "Events between two times (default: the rest of today). Google Calendar when "
            + "connected, else the Mac's Calendar app.",
        schema: .object([
            .init("from", .string(description: "ISO date-time"), required: false),
            .init("to", .string(description: "ISO date-time"), required: false),
        ]),
        risk: .safe, timeout: .seconds(15), pack: .calendar, outputClass: .c2, untrustedOutput: true
    ) { args, ctx in
        let google = await ctx.services.calendar?()
        guard google != nil || ctx.services.localCalendar != nil else { return .fail(notConnected) }
        let from = ToolKit.date(args.string("from")) ?? ctx.clock.now
        var tz = Calendar(identifier: .gregorian)
        tz.timeZone = TimeZone(identifier: "Asia/Kolkata") ?? .current
        let endOfDay = tz.date(byAdding: .day, value: 1, to: tz.startOfDay(for: from)) ?? from.addingTimeInterval(86_400)
        let to = ToolKit.date(args.string("to")) ?? endOfDay
        guard let cal = google else {
            // No Google: the Mac's own calendars (EventKit), which also show iCloud and other accounts added to Calendar.
            guard let ek = ctx.services.localCalendar else { return .fail(notConnected) }
            let events = try await ek.events(from: from, to: to)
            let data = BridgeJSON.array(events.map { e -> BridgeJSON in
                ["id": .string(e.id), "title": .string(e.title), "start": ToolKit.iso(e.start), "end": ToolKit.iso(e.end),
                 "all_day": .bool(e.allDay), "calendar": .string(e.calendar), "meet": e.link.map { .string($0) } ?? .null]
            })
            return .ok(events.isEmpty ? "Nothing on the calendar." : "\(events.count) event\(events.count == 1 ? "" : "s").", data: data)
        }
        let events = try await cal.agenda(from: from, to: to, calendar: "primary")
        let data = BridgeJSON.array(events.map { e -> BridgeJSON in
            ["id": .string(e.id), "title": .string(e.title), "start": ToolKit.iso(e.start), "end": ToolKit.iso(e.end),
             "all_day": .bool(e.allDay), "meet": e.meetLink.map { .string($0) } ?? .null]
        })
        return .ok(events.isEmpty ? "Nothing on the calendar." : "\(events.count) event\(events.count == 1 ? "" : "s").", data: data)
    }

    static let createEvent = ToolDefinition(
        name: "calendar.create_event", description: "Create an event. Attendees get invites (the owner confirms first). Google "
            + "Calendar when connected, else the Mac's Calendar app (no invites there).",
        schema: .object([
            .init("title", .string()), .init("start", .string(description: "ISO date-time")),
            .init("end", .string(description: "ISO date-time; default start + 30 min"), required: false),
            .init("attendees", .array(items: .string()), required: false),
            .init("add_meet", .boolean(), required: false),
        ]),
        risk: .reversible, timeout: .seconds(20), pack: .calendar, sendsContent: true, outputClass: .c2,
        dynamicRisk: { args in
            args.strings("attendees").isEmpty ? nil : DynamicRisk(.risky, reason: "Sends invites")
        },
        preview: { args in
            PreviewText(title: "Create event", spoken: "Create “\(args.string("title") ?? "this")” and send invites?",
                        spokenHinglish: "इवेंट बनाकर इनवाइट भेज दूँ?")
        }
    ) { args, ctx in
        let google = await ctx.services.calendar?()
        guard let start = ToolKit.date(args.string("start")) else { throw ToolError.badArguments("start") }
        let end = ToolKit.date(args.string("end")) ?? start.addingTimeInterval(1_800)
        let title = try ToolKit.required(args, "title")
        guard let cal = google else {
            guard let ek = ctx.services.localCalendar else { return .fail(notConnected) }
            let id = try await ek.createEvent(title: title, start: start, end: end, location: nil, notes: nil)
            let note = args.strings("attendees").isEmpty ? "" : " Invites need Google Calendar, so none were sent."
            return .ok("Added \(title) to your Calendar.\(note)", data: ["id": .string(id)], verified: ek.eventExists(id))
        }
        let id = try await cal.create(
            title: title, start: start, end: end, attendees: args.strings("attendees"), addMeet: args.bool("add_meet") ?? false,
            reminderMinutes: nil, calendar: "primary")
        return .ok("Added \(title).", data: ["id": .string(id)])
    }
}
