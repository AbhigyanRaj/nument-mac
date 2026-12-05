import AppKit
import Foundation
import OmiBridge
import OmiLLM
import OmiPrivacy
import OmiResolve
import OmiTools

extension ToolPack {
    public static let whatsapp: ToolPack = "whatsapp"
    public static let chrome: ToolPack = "chrome"
    public static let timeline: ToolPack = "timeline"
    public static let meetings: ToolPack = "meetings"
}

/// App-provided WhatsApp access (the live driver is MainActor; the app wraps it).
public protocol WhatsAppService: Sendable {
    /// The chat list for an owner request (may bring WhatsApp forward). Throws when it couldn't be read.
    func chats() async throws -> [WhatsAppUI.ChatRow]
    /// The chat list with where it came from. `front: false` = background poll: never moves focus, throws if hidden.
    func chatList(front: Bool) async throws -> WhatsAppUI.ChatListRead
    func read(_ chat: String, limit: Int) async throws -> [WhatsAppUI.Message]
    func send(_ text: String, to chat: String) async throws -> ToolResult
    func call(_ chat: String, video: Bool) async throws -> ToolResult
}

extension WhatsAppService {
    public func chatList(front: Bool) async throws -> WhatsAppUI.ChatListRead {
        WhatsAppUI.ChatListRead(rows: try await chats(), source: .accessibility)
    }
}

/// WhatsApp (Step 20). Names resolve against WhatsApp's own chat list ("maa" → "Mom ❤️").
enum WhatsAppPack {
    static let all: [ToolDefinition] = [unread, read, send, reply, call]
    static let notReady = "WhatsApp isn't available. Open WhatsApp and turn on Accessibility for Omi."

    /// Fuzzy, relationship-aware match of a spoken name to a chat display name.
    static let selfWords: Set<String> = ["myself", "me", "self", "my own chat", "my self", "mujhe", "khud", "khud ko", "apne aap"]

    static func resolve(_ name: String, in chats: [WhatsAppUI.ChatRow], lexicon: RelationshipLexicon?) -> Result<String, ToolError> {
        if let exact = chats.first(where: { $0.name == name }) { return .success(exact.name) }
        // "myself" / "me": WhatsApp lists the owner's own chat as "<Name> (You)".
        if selfWords.contains(name.lowercased().trimmingCharacters(in: .whitespaces)) {
            if let own = chats.first(where: { $0.name.hasSuffix("(You)") }) {
                UserDefaults.standard.set(own.name, forKey: "whatsapp.selfChat")   // remembered for when it scrolls out of the list
                return .success(own.name)
            }
            if let saved = UserDefaults.standard.string(forKey: "whatsapp.selfChat"), !saved.isEmpty { return .success(saved) }
            return .failure(.notFound("Your own chat (\"(You)\") isn't in the recent list. Open it once in WhatsApp, then retry."))
        }
        let people = chats.enumerated().map { i, c in
            PersonCandidate(id: c.name, displayName: c.name, channels: [.whatsapp],
                            recencyScore: max(0, 1 - Double(i) / Double(max(chats.count, 1))))
        }
        guard let lexicon else { return .failure(.notFound("No chat called \(name).")) }
        switch PersonResolver(people: people, lexicon: lexicon).resolve(name, context: .init(channel: .whatsapp)) {
        case .pick(let s): return .success(s.candidate.displayName)
        case .ask(let choices, _):
            return .failure(.badArguments("Ambiguous: " + choices.map(\.candidate.displayName).joined(separator: " or ") + ". Ask the owner which one."))
        case .notFound(let message): return .failure(.notFound(message))
        }
    }

    /// Resolves `to` against the chat list before the confirmation card, so the card names the real chat and an
    /// unknown or ambiguous name goes back to the model (to ask) instead of to the owner as "Rahul ko bhej doon?".
    static let resolveRecipient: ToolDefinition.Precheck = { args, ctx in
        guard let name = args.string("to"), let wa = await ctx.services.whatsapp?(), let chats = try? await wa.chats() else {
            return .proceed(args)
        }
        switch resolve(name, in: chats, lexicon: ctx.services.lexicon) {
        case .success(let target): return .proceed(target == name ? args : args.applying(["to": target]))
        case .failure(let error): return .fail(.fail(AgentRuntime.describe(error)))
        }
    }

    static let unread = ToolDefinition(
        name: "whatsapp.unread_summary", description: "Chats with unread WhatsApp messages (from the chat list previews; does not mark anything read).",
        schema: .object([]), risk: .safe, timeout: .seconds(25), pack: .whatsapp, outputClass: .c2, untrustedOutput: true
    ) { _, ctx in
        guard let wa = await ctx.services.whatsapp?() else { return .fail(notReady) }
        let list: WhatsAppUI.ChatListRead
        do { list = try await wa.chatList(front: true) } catch let e as ToolError { return .fail(AgentRuntime.describe(e)) }
        return unreadSummary(list)
    }

    /// "No unread" only from a positive read of the list with zero unread markers (and no unread count on the sidebar).
    static func unreadSummary(_ list: WhatsAppUI.ChatListRead) -> ToolResult {
        guard !list.rows.isEmpty else { return .fail(WhatsAppUI.unreadableMessage) }
        let rows = list.unread
        let data: BridgeJSON = ["source": .string(list.source.rawValue), "chats_read": .number(Double(list.rows.count)),
                                "unread_chats": .number(Double(max(rows.count, list.unreadBadge ?? 0)))]
        let fromVision = list.source == .vision
        guard !rows.isEmpty else {
            if let badge = list.unreadBadge, badge > 0 {
                return .ok("WhatsApp shows \(badge) unread chat\(badge == 1 ? "" : "s"), but I couldn't see which.", data: data, verified: false)
            }
            return fromVision
                ? .ok("I don't see unread chats on WhatsApp's screen.", data: data, verified: false)
                : .ok("No unread WhatsApp messages.", data: data)
        }
        var lines = rows.prefix(10).map { r -> String in
            let preview = Minimizer.truncate(r.preview, max: 200)
            return "\(r.name) (\(r.unread)): \(preview.isEmpty ? "(no preview)" : preview)"
        }
        if let badge = list.unreadBadge, badge > rows.count {
            let more = badge - rows.count
            lines.append("\(more) more unread chat\(more == 1 ? "" : "s") further down the list.")
        }
        return .ok(lines.joined(separator: "\n"), data: data, verified: !fromVision)
    }

    static let read = ToolDefinition(
        name: "whatsapp.read_chat",
        description: "Read the last messages in one WhatsApp chat or group (opening it marks them read). 'Last 5 messages "
            + "from Gupta family' → limit 5.",
        schema: .object([.init("chat", .string(description: "Name as the owner said it, e.g. 'maa', 'Rahul'")),
                         .init("limit", .integer(description: "How many recent messages, default 15, at most 25"), required: false)]),
        risk: .safe, timeout: .seconds(20), pack: .whatsapp, outputClass: .c2, untrustedOutput: true
    ) { args, ctx in
        guard let wa = await ctx.services.whatsapp?() else { return .fail(notReady) }
        let name = try ToolKit.required(args, "chat")
        let target = try resolve(name, in: try await wa.chats(), lexicon: ctx.services.lexicon).get()
        let msgs = try await wa.read(target, limit: max(1, min(args.int("limit") ?? 15, 25)))
        let text = msgs.map { "\($0.fromMe ? "Me" : ($0.sender ?? target)): \(Minimizer.truncate($0.text, max: 300))" }.joined(separator: "\n")
        // An empty read means the conversation wasn't readable, not that the chat is empty.
        guard !text.isEmpty else { return .fail("I opened \(target) but couldn't read its messages.") }
        return .ok(text, data: ["chat": .string(target)])
    }

    static let send = ToolDefinition(
        name: "whatsapp.send_message",
        description: "Send a WhatsApp message to a person or group (the owner confirms first). Default for 'tell / message / bol do' "
            + "to a person unless the owner says email. Pass the name as said: nicknames resolve, and unknown or ambiguous names "
            + "come back as an error: only then ask. 'Same message to X too' = the same text. A message asking someone to pay "
            + "is just a message.",
        schema: .object([.init("to", .string(description: "Name as the owner said it ('maa', 'Priya', 'Flatmates')")),
                         .init("text", .string(description: "The message in the owner's voice: their words, meaning, language and "
                            + "script (Roman Hinglish stays Roman); fix only obvious typos"))]),
        risk: .risky, timeout: .seconds(30), pack: .whatsapp, sendsContent: true, outputClass: .c2,
        preview: { args in
            let to = args.string("to") ?? "them"
            return PreviewText(title: "WhatsApp \(to)", spoken: "Send this to \(to)?", spokenHinglish: "\(to) को भेज दूँ?", editableField: "text")
        },
        precheck: resolveRecipient
    ) { args, ctx in
        guard let wa = await ctx.services.whatsapp?() else { return .fail(notReady) }
        let target = try resolve(try ToolKit.required(args, "to"), in: try await wa.chats(), lexicon: ctx.services.lexicon).get()
        return try await wa.send(try ToolKit.required(args, "text"), to: target)
    }

    /// "Reply to Gupta family: on my way" → the chat is resolved from the list before the card, which says "Reply to …".
    static let reply = ToolDefinition(
        name: "whatsapp.reply",
        description: "Reply in an existing WhatsApp chat or group ('reply to Gupta family: on my way', 'usko reply karo ki…'); "
            + "the owner confirms first. If they ask what was said, read it with whatsapp.read_chat before drafting.",
        schema: .object([.init("to", .string(description: "The chat as the owner said it ('Gupta family', 'maa')")),
                         .init("text", .string(description: "The reply in the owner's voice, words, language and script"))]),
        risk: .risky, timeout: .seconds(30), pack: .whatsapp, sendsContent: true, outputClass: .c2,
        preview: { args in
            let to = args.string("to") ?? "them"
            return PreviewText(title: "Reply to \(to)", spoken: "Send this reply to \(to)?", spokenHinglish: "\(to) को जवाब भेज दूँ?",
                               editableField: "text")
        },
        precheck: resolveRecipient
    ) { args, ctx in
        guard let wa = await ctx.services.whatsapp?() else { return .fail(notReady) }
        let target = try resolve(try ToolKit.required(args, "to"), in: try await wa.chats(), lexicon: ctx.services.lexicon).get()
        return try await wa.send(try ToolKit.required(args, "text"), to: target)
    }

    static let call = ToolDefinition(
        name: "whatsapp.call",
        description: "Start a WhatsApp call (the owner confirms first). Voice unless the owner says video.",
        schema: .object([.init("to", .string()), .init("video", .boolean(), required: false)]),
        risk: .risky, timeout: .seconds(20), pack: .whatsapp,
        preview: { args in
            let to = args.string("to") ?? "them"
            let video = args.bool("video") == true
            return PreviewText(title: video ? "Video call" : "Voice call", spoken: "\(video ? "Video call" : "Call") \(to)?",
                               spokenHinglish: "\(to) को \(video ? "वीडियो कॉल" : "कॉल") करूँ?")
        },
        precheck: resolveRecipient
    ) { args, ctx in
        guard let wa = await ctx.services.whatsapp?() else { return .fail(notReady) }
        let target = try resolve(try ToolKit.required(args, "to"), in: try await wa.chats(), lexicon: ctx.services.lexicon).get()
        return try await wa.call(target, video: args.bool("video") == true)
    }
}

/// Chrome, web and YouTube (Step 18.7).
enum ChromePack {
    static let all: [ToolDefinition] = [open, readPage, switchTab, youtube, media, profiles, openWindow]
    static let notConnected = "Chrome isn't connected. Load the Omi extension in Chrome (Settings → Chrome)."

    static func profile(_ name: String?) -> OmiTools.ChromeProfile? { profile(name, in: ChromeProfiles.list()) }

    /// A spoken profile ("college", "personal", a name, an email, "Profile 2") among Chrome's profiles.
    static func profile(_ name: String?, in all: [OmiTools.ChromeProfile]) -> OmiTools.ChromeProfile? {
        guard let n = name?.lowercased().trimmingCharacters(in: .whitespaces), !n.isEmpty else { return nil }
        if let exact = all.first(where: { $0.directory.lowercased() == n || $0.name.lowercased() == n || $0.email.lowercased() == n }) {
            return exact
        }
        if ["college", "iiitd", "iiit"].contains(where: n.contains) { return all.first { $0.email.contains("iiitd") || $0.name.lowercased().contains("iiitd") } }
        if ["personal", "main", "default"].contains(where: n.contains) { return all.first { $0.directory == "Default" } }
        if let hit = all.first(where: { $0.name.lowercased().contains(n) || $0.email.lowercased().contains(n) }) { return hit }
        // "work profile", "my rahul profile": any spoken word that names one profile.
        let words = n.split(separator: " ").map(String.init).filter { $0.count > 2 && !["profile", "chrome", "the", "my", "account"].contains($0) }
        let hits = all.filter { p in words.contains { p.name.lowercased().contains($0) || p.email.lowercased().contains($0) } }
        return hits.count == 1 ? hits[0] : nil
    }

    static let profiles = ToolDefinition(
        name: "chrome.profiles", description: "List the Chrome profiles on this Mac (name, email) and which ones Omi's extension is connected in.",
        schema: .object([]), risk: .safe, timeout: .seconds(5), pack: .chrome
    ) { _, ctx in
        let all = ChromeProfiles.list()
        guard !all.isEmpty else { return .fail("I couldn't find Chrome profiles. Is Google Chrome installed?") }
        let connected = ChromeProfiles.connected(all, sessionEmails: ctx.services.chrome?.connectedEmails ?? [])
        let lines = all.map { p in
            "\(p.name)\(p.email.isEmpty ? "" : " (\(p.email))")\(connected.contains(p.directory) ? ", connected" : "")"
        }
        let data = BridgeJSON.array(all.map { p -> BridgeJSON in
            ["name": .string(p.name), "email": .string(p.email), "directory": .string(p.directory), "connected": .bool(connected.contains(p.directory))]
        })
        return .ok("\(all.count) Chrome profile\(all.count == 1 ? "" : "s"): " + lines.joined(separator: "; "), data: data)
    }

    static let openWindow = ToolDefinition(
        name: "chrome.open",
        description: "Open a new Chrome window in a profile ('college', 'personal', a name or email), optionally incognito and "
            + "with a page. Works even when Chrome has no window open. For just a website in the current window use web.open_or_search.",
        schema: .object([
            .init("profile", .string(description: "Profile as the owner said it; omit for the last used one"), required: false),
            .init("url", .string(description: "Page or search text to open"), required: false),
            .init("incognito", .boolean(), required: false),
        ]),
        risk: .safe, timeout: .seconds(10), pack: .chrome, sideEffects: true
    ) { args, _ in
        var target: OmiTools.ChromeProfile?
        if let spoken = args.string("profile") {
            let all = ChromeProfiles.list()
            guard let p = profile(spoken, in: all) else {
                let names = all.map(\.name).joined(separator: ", ")
                return .fail("I couldn't find a Chrome profile called \(spoken).\(names.isEmpty ? "" : " Profiles: \(names).")")
            }
            target = p
        }
        let url = args.string("url").map(ChromeTools.urlFor)
        let incognito = args.bool("incognito") ?? false
        guard ChromeProfiles.openWindow(profileDirectory: target?.directory, url: url, incognito: incognito) else {
            return .fail("Couldn't open Chrome.")
        }
        var front = false
        for _ in 0..<30 {
            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.google.Chrome" { front = true; break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let where_ = target.map { " in \($0.name)" } ?? ""
        return .ok("Opened a\(incognito ? "n incognito" : " new") Chrome window\(where_).",
                   data: ["profile": target.map { .string($0.directory) } ?? .null], verified: front)
    }

    static let open = ToolDefinition(
        name: "web.open_or_search", description: "Open a URL, or search Google for text, in Chrome (optionally a profile: personal / college). A site that is already open is switched to, not reopened.",
        schema: .object([.init("query", .string(description: "URL or search text")), .init("profile", .string(), required: false)]),
        risk: .safe, timeout: .seconds(15), pack: .core, sideEffects: true
    ) { args, ctx in
        guard let chrome = ctx.services.chrome else { return .fail(notConnected) }
        var r = await chrome.openOrSearch(try ToolKit.required(args, "query"), profile: profile(args.string("profile")))
        // Opened without the extension, so the page can't be read back: point the model at web.search for the facts.
        if r.ok, r.verification != .verified, !(args.string("query") ?? "").contains("://") {
            // In data, not the summary: instant rules speak the summary as-is.
            if case .null = r.data {
                r.data = .object(["note": .string("The page can't be read here; if the owner wants the answer, call web.search with the same question.")])
            }
        }
        return r
    }

    static let readPage = ToolDefinition(
        name: "chrome.read_page", description: "Read the main text of the current Chrome tab (to summarize or answer about 'this page').",
        schema: .object([]), risk: .safe, timeout: .seconds(15), pack: .chrome, outputClass: .c2, untrustedOutput: true
    ) { _, ctx in
        guard let chrome = ctx.services.chrome else { return .fail(notConnected) }
        let r = await chrome.readPage()
        guard r.ok else { return r }
        let title = r.data["title"]?.stringValue ?? "", text = r.data["text"]?.stringValue ?? ""
        return .ok("\(title)\n\n\(Minimizer.screenText(text))")
    }

    static let switchTab = ToolDefinition(
        name: "chrome.switch_tab",
        description: "Switch to an already open Chrome tab whose title or URL contains the query (use this, not a new search, "
            + "for 'go to / switch to my X tab').",
        schema: .object([.init("query", .string(description: "One or two words from the tab's title or URL, e.g. 'gmail', 'pull requests'"))]), risk: .safe, timeout: .seconds(10), pack: .chrome, sideEffects: true
    ) { args, ctx in
        guard let chrome = ctx.services.chrome else { return .fail(notConnected) }
        return await chrome.activate(matching: try ToolKit.required(args, "query"))
    }

    static let youtube = ToolDefinition(
        name: "youtube.play", description: "Play a video on YouTube: reuses the open YouTube tab (else opens one), pauses other sound, verifies playback.",
        schema: .object([.init("query", .string())]), risk: .safe, timeout: .seconds(25), pack: .chrome, sideEffects: true
    ) { args, ctx in
        let query = try ToolKit.required(args, "query")
        async let spotify: ToolResult? = SpotifyTools.isRunning ? SpotifyTools.control(.pause) : nil   // one player at a time
        guard let chrome = ctx.services.chrome else { _ = await spotify; return .fail(notConnected) }
        var r = await chrome.youtubePlay(query)
        // Extension not loaded in Chrome: open the top result's watch page directly.
        if !r.ok, r.summary.contains("connected") { r = await NoExtensionMedia.playYouTube(query) }
        _ = await spotify
        return r
    }

    static let media = ToolDefinition(
        name: "chrome.media",
        description: "Pause, play or change volume of the video in the current Chrome tab (YouTube etc.). With Chrome in front, "
            + "'pause / play the video' means this, not Spotify.",
        schema: .object([.init("op", .string(enumValues: ["play", "pause", "toggle", "volume", "seek"])), .init("value", .number(), required: false)]),
        risk: .safe, timeout: .seconds(10), pack: .chrome, sideEffects: true
    ) { args, ctx in
        let op = try ToolKit.required(args, "op")
        guard let chrome = ctx.services.chrome else { return .fail(notConnected) }
        var r = await chrome.media(op, value: args.double("value"))
        if !r.ok, r.summary.contains("connected"), ["play", "pause", "toggle"].contains(op) { r = await NoExtensionMedia.pressPlayPause() }
        return r
    }
}

/// Activity timeline + clipboard history (Step 24).
enum TimelinePack {
    static let all: [ToolDefinition] = [query, clipboard]

    static let query = ToolDefinition(
        name: "timeline.query", description: "Find apps, pages, windows or files the owner used, e.g. 'that flights site yesterday'.",
        schema: .object([.init("text", .string(), required: false), .init("hours_back", .integer(description: "how far back, default 48"), required: false)]),
        risk: .safe, timeout: .seconds(5), pack: .timeline, outputClass: .c2
    ) { args, ctx in
        guard let t = ctx.services.timeline else { return .fail("Timeline is off.") }
        let from = ctx.clock.now.addingTimeInterval(-Double(args.int("hours_back") ?? 48) * 3600)
        let rows = try await t.query(text: args.string("text"), from: from, limit: 10)
        let df = DateFormatter(); df.dateFormat = "d MMM h:mm a"
        let lines = rows.map { "\(df.string(from: $0.startedAt)) · \($0.kind.rawValue) · \($0.title ?? $0.app ?? "") \($0.url ?? $0.path ?? "")" }
        return .ok(lines.isEmpty ? "Nothing found." : lines.joined(separator: "\n"))
    }

    static let clipboard = ToolDefinition(
        name: "clipboard.search", description: "Find something the owner copied recently (links, text).",
        schema: .object([.init("text", .string(), required: false)]), risk: .safe, timeout: .seconds(5), pack: .timeline, outputClass: .c2
    ) { args, ctx in
        guard let t = ctx.services.timeline else { return .fail("Clipboard history is off.") }
        let clips = try await t.searchClips(args.string("text"), limit: 8)
        let df = DateFormatter(); df.dateFormat = "d MMM h:mm a"
        let lines = clips.map { "\(df.string(from: $0.copiedAt)) · \($0.url ?? Minimizer.truncate($0.text ?? "", max: 200))" }
        return .ok(lines.isEmpty ? "Nothing found." : lines.joined(separator: "\n"))
    }
}

/// Google Meet notes (Step 25.4): search transcripts and read the latest meeting's notes.
enum MeetingsPack {
    static let all: [ToolDefinition] = [search, recent, ask]

    static let ask = ToolDefinition(
        name: "meetings.ask",
        description: "Answer a question about one recorded meeting (the latest by default, or one matching `meeting` by title or app), from its notes and transcript. e.g. 'what did Rahul say about pricing in the last meeting?'",
        schema: .object([.init("question", .string()),
                         .init("meeting", .string(description: "title words or app (zoom, meet); empty = latest"), required: false)]),
        risk: .safe, timeout: .seconds(20), pack: .meetings, outputClass: .c2, untrustedOutput: true
    ) { args, ctx in
        guard let store = ctx.services.meetings, let qa = ctx.services.meetingQA else { return .fail("Meeting notes are off.") }
        let rows = try await store.recentMeetings(limit: 20)
        guard !rows.isEmpty else { return .ok("No recorded meetings yet.") }
        let want = (args.string("meeting") ?? "").lowercased().trimmingCharacters(in: .whitespaces)
        let match = want.isEmpty || ["last", "latest", "recent"].contains(want) ? rows.first
            : rows.first { ($0.title ?? "").lowercased().contains(want) || $0.platform.lowercased().contains(want) } ?? rows.first
        guard let m = match else { return .ok("No recorded meetings yet.") }
        let answer = try await qa.answer(try ToolKit.required(args, "question"), meetingID: m.id)
        return .ok("\(m.title ?? "Meeting"): \(answer)")
    }

    static let search = ToolDefinition(
        name: MeetingsSearch.name, description: MeetingsSearch.description + " e.g. 'what did Priya say about the launch?'",
        schema: .object([.init("query", .string()), .init("speaker", .string(), required: false),
                         .init("from", .string(description: "ISO date"), required: false), .init("to", .string(description: "ISO date"), required: false)]),
        risk: .safe, timeout: .seconds(5), pack: .meetings, outputClass: .c2, untrustedOutput: true
    ) { args, ctx in
        guard let store = ctx.services.meetings else { return .fail("Meeting notes are off.") }
        let iso = { (s: String?) -> Date? in s.flatMap { ISO8601DateFormatter().date(from: $0.count == 10 ? $0 + "T00:00:00Z" : $0) } }
        return await MeetingsSearch(store: store).run(query: try ToolKit.required(args, "query"), speaker: args.string("speaker"),
                                                      from: iso(args.string("from")), to: iso(args.string("to")), limit: 10)
    }

    static let recent = ToolDefinition(
        name: "meetings.notes", description: "Notes (summary, decisions, action items) of recent recorded meetings, newest first.",
        schema: .object([.init("limit", .integer(), required: false)]),
        risk: .safe, timeout: .seconds(5), pack: .meetings, outputClass: .c2, untrustedOutput: true
    ) { args, ctx in
        guard let store = ctx.services.meetings else { return .fail("Meeting notes are off.") }
        let rows = try await store.recentMeetings(limit: min(args.int("limit") ?? 3, 5))
        guard !rows.isEmpty else { return .ok("No recorded meetings yet.") }
        let df = DateFormatter(); df.dateFormat = "d MMM h:mm a"
        let text = rows.map { m in
            let head = "\(m.title ?? "Meeting") · \(df.string(from: m.startedAt))"
            return head + "\n" + (m.summaryJSON.map { Minimizer.truncate($0, max: 2_000) } ?? "(no notes yet)")
        }.joined(separator: "\n\n")
        return .ok(text)
    }
}
