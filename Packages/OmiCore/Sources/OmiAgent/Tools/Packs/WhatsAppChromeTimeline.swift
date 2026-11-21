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
    static let all: [ToolDefinition] = [unread, read, send, call]
    static let notReady = "WhatsApp isn't available. Open WhatsApp and turn on Accessibility for Omi."

    /// Fuzzy, relationship-aware match of a spoken name to a chat display name.
    static func resolve(_ name: String, in chats: [WhatsAppUI.ChatRow], lexicon: RelationshipLexicon?) -> Result<String, ToolError> {
        if let exact = chats.first(where: { $0.name == name }) { return .success(exact.name) }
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
        name: "whatsapp.read_chat", description: "Read the latest messages in one WhatsApp chat (opening it marks them read).",
        schema: .object([.init("chat", .string(description: "Name as the owner said it, e.g. 'maa', 'Rahul'")), .init("limit", .integer(), required: false)]),
        risk: .safe, timeout: .seconds(20), pack: .whatsapp, outputClass: .c2, untrustedOutput: true
    ) { args, ctx in
        guard let wa = await ctx.services.whatsapp?() else { return .fail(notReady) }
        let name = try ToolKit.required(args, "chat")
        let target = try resolve(name, in: try await wa.chats(), lexicon: ctx.services.lexicon).get()
        let msgs = try await wa.read(target, limit: min(args.int("limit") ?? 15, 15))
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
    static let all: [ToolDefinition] = [open, readPage, switchTab, youtube, media]
    static let notConnected = "Chrome isn't connected. Load the Omi extension in Chrome (Settings → Chrome)."

    static func profile(_ name: String?) -> OmiTools.ChromeProfile? {
        guard let n = name?.lowercased(), !n.isEmpty else { return nil }
        let all = ChromeProfiles.list()
        if ["college", "iiitd", "iiit"].contains(where: n.contains) { return all.first { $0.email.contains("iiitd") || $0.name.lowercased().contains("iiitd") } }
        if ["personal", "main", "default"].contains(where: n.contains) { return all.first { $0.directory == "Default" } }
        return all.first { $0.name.lowercased().contains(n) || $0.email.lowercased().contains(n) }
    }

    static let open = ToolDefinition(
        name: "web.open_or_search", description: "Open a URL, or search Google for text, in Chrome (optionally a profile: personal / college).",
        schema: .object([.init("query", .string(description: "URL or search text")), .init("profile", .string(), required: false)]),
        risk: .safe, timeout: .seconds(15), pack: .core, sideEffects: true
    ) { args, ctx in
        guard let chrome = ctx.services.chrome else { return .fail(notConnected) }
        return await chrome.openOrSearch(try ToolKit.required(args, "query"), profile: profile(args.string("profile")))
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
        name: "youtube.play", description: "Search YouTube and play the top video.",
        schema: .object([.init("query", .string())]), risk: .safe, timeout: .seconds(25), pack: .chrome, sideEffects: true
    ) { args, ctx in
        guard let chrome = ctx.services.chrome else { return .fail(notConnected) }
        return await chrome.youtubePlay(try ToolKit.required(args, "query"))
    }

    static let media = ToolDefinition(
        name: "chrome.media",
        description: "Pause, play or change volume of the video in the current Chrome tab (YouTube etc.). With Chrome in front, "
            + "'pause / play the video' means this, not Spotify.",
        schema: .object([.init("op", .string(enumValues: ["play", "pause", "toggle", "volume", "seek"])), .init("value", .number(), required: false)]),
        risk: .safe, timeout: .seconds(10), pack: .chrome, sideEffects: true
    ) { args, ctx in
        guard let chrome = ctx.services.chrome else { return .fail(notConnected) }
        return await chrome.media(try ToolKit.required(args, "op"), value: args.double("value"))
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
    static let all: [ToolDefinition] = [search, recent]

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
