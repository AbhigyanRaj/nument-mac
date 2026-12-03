import Foundation

/// What the signed-in owner may use, from the server (`access` in `/v1/me` and `/v1/heartbeat`). The server decides;
/// the app only mirrors it. Missing or unparseable → `.free` (the safe default).
public struct Entitlements: Codable, Sendable, Equatable {
    public enum Plan: String, Codable, Sendable, CaseIterable { case free, student, premium, admin }
    public enum Tier: String, Codable, Sendable { case free, premium, soon }

    public struct Feature: Codable, Sendable, Equatable, Identifiable {
        public var key: String
        public var title: String
        public var blurb: String
        public var tier: Tier
        /// Agent tools this feature unlocks ("web.search"); empty for settings-level features ("wake_word").
        public var tools: [String]
        /// Coming-soon animation id ("multi_cursor"), when it has one.
        public var teaser: String?
        public var id: String { key }
        enum CodingKeys: String, CodingKey { case key, title, blurb, tier, tools, teaser }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            key = try c.decode(String.self, forKey: .key)
            title = try c.decode(String.self, forKey: .title)
            blurb = (try? c.decodeIfPresent(String.self, forKey: .blurb)) ?? ""
            tier = try c.decode(Tier.self, forKey: .tier)
            tools = (try? c.decodeIfPresent([String].self, forKey: .tools)) ?? []
            teaser = try? c.decodeIfPresent(String.self, forKey: .teaser)
        }
        public init(key: String, title: String, blurb: String, tier: Tier, tools: [String] = [], teaser: String? = nil) {
            self.key = key; self.title = title; self.blurb = blurb; self.tier = tier; self.tools = tools; self.teaser = teaser
        }
    }

    public struct Prices: Codable, Sendable, Equatable {
        public var premiumMonthly: Int
        public var premiumYearly: Int
        public var studentMonthly: Int
        public var studentYearly: Int
        public var foundingMonthly: Int
        /// "extra": prices are shown "+ GST".
        public var gst: String
        public init(premiumMonthly: Int = 199, premiumYearly: Int = 1_999, studentMonthly: Int = 99, studentYearly: Int = 999,
                    foundingMonthly: Int = 99, gst: String = "extra") {
            self.premiumMonthly = premiumMonthly; self.premiumYearly = premiumYearly; self.studentMonthly = studentMonthly
            self.studentYearly = studentYearly; self.foundingMonthly = foundingMonthly; self.gst = gst
        }
    }

    public struct Request: Codable, Sendable, Equatable {
        public enum Status: String, Codable, Sendable { case pending, approved, declined }
        public var status: Status
        public var feature: String
        public var plan: Plan
        public var createdAt: Date
        public var decidedAt: Date?
        public init(status: Status, feature: String, plan: Plan, createdAt: Date, decidedAt: Date? = nil) {
            self.status = status; self.feature = feature; self.plan = plan; self.createdAt = createdAt; self.decidedAt = decidedAt
        }
    }

    public var plan: Plan
    public var isAdmin: Bool
    /// Founding member number (1…100), if one.
    public var foundingNumber: Int?
    public var premiumUntil: Date?
    /// Signed in with a college email: Request offers the Student plan.
    public var studentEligible: Bool
    /// Feature keys usable right now.
    public var features: Set<String>
    public var catalog: [Feature]
    public var prices: Prices
    public var request: Request?
    /// Coming-soon features the owner said "I want this" to.
    public var interests: Set<String>
    /// Premium features asked for in the last 7 days (for "You asked for 6 Premium things this week").
    public var premiumTries: Int

    public init(plan: Plan = .free, isAdmin: Bool = false, foundingNumber: Int? = nil, premiumUntil: Date? = nil,
                studentEligible: Bool = false, features: Set<String> = [], catalog: [Feature] = [], prices: Prices = .init(),
                request: Request? = nil, interests: Set<String> = [], premiumTries: Int = 0) {
        self.plan = plan; self.isAdmin = isAdmin; self.foundingNumber = foundingNumber; self.premiumUntil = premiumUntil
        self.studentEligible = studentEligible; self.features = features; self.catalog = catalog; self.prices = prices
        self.request = request; self.interests = interests; self.premiumTries = premiumTries
    }

    enum CodingKeys: String, CodingKey {
        case plan, isAdmin, foundingNumber, premiumUntil, studentEligible, features, catalog, prices, request, interests, premiumTries
    }

    /// Tolerant: a missing or unknown field falls back to its Free default instead of dropping the whole block.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        plan = (try? c.decodeIfPresent(Plan.self, forKey: .plan)) ?? .free
        isAdmin = (try? c.decodeIfPresent(Bool.self, forKey: .isAdmin)) ?? false
        foundingNumber = try? c.decodeIfPresent(Int.self, forKey: .foundingNumber)
        premiumUntil = try? c.decodeIfPresent(Date.self, forKey: .premiumUntil)
        studentEligible = (try? c.decodeIfPresent(Bool.self, forKey: .studentEligible)) ?? false
        features = (try? c.decodeIfPresent(Set<String>.self, forKey: .features))
            ?? Set(FeatureCatalog.all.filter { $0.tier == .free }.map(\.key))
        let rows = (try? c.decodeIfPresent([Feature?].self, forKey: .catalog)) ?? nil
        let parsed = rows?.compactMap { $0 } ?? []
        catalog = parsed.isEmpty ? FeatureCatalog.all : parsed
        prices = (try? c.decodeIfPresent(Prices.self, forKey: .prices)) ?? Prices()
        request = try? c.decodeIfPresent(Request.self, forKey: .request)
        interests = (try? c.decodeIfPresent(Set<String>.self, forKey: .interests)) ?? []
        premiumTries = (try? c.decodeIfPresent(Int.self, forKey: .premiumTries)) ?? 0
    }

    /// The server's `access` block (ISO 8601 dates, with or without fractional seconds).
    public static func decode(_ data: Data) -> Entitlements? {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { dec in
            let s = try dec.singleValueContainer().decode(String.self)
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = f.date(from: s) ?? ISO8601DateFormatter().date(from: s) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: dec.codingPath, debugDescription: "bad date \(s)"))
        }
        return try? d.decode(Entitlements.self, from: data)
    }

    /// Before the first heartbeat, or when the server sends nothing: Free with the built-in catalog.
    public static let free = Entitlements(features: Set(FeatureCatalog.all.filter { $0.tier == .free }.map(\.key)),
                                          catalog: FeatureCatalog.all)
    /// Admin, and dev builds talking to providers directly: everything.
    public static let everything = Entitlements(plan: .admin, isAdmin: true,
                                                features: Set(FeatureCatalog.all.filter { $0.tier != .soon }.map(\.key)),
                                                catalog: FeatureCatalog.all)

    public func allows(_ feature: String) -> Bool { plan == .admin || features.contains(feature) }

    /// Admin's "See the app as …": the same account with another plan's features.
    public func preview(as p: Plan) -> Entitlements {
        guard isAdmin, p != .admin else { return self }
        var e = self
        e.plan = p
        let tiers: Set<Tier> = p == .free ? [.free] : [.free, .premium]
        e.features = Set((catalog.isEmpty ? FeatureCatalog.all : catalog).filter { tiers.contains($0.tier) }.map(\.key))
        e.premiumUntil = p == .free ? nil : Date().addingTimeInterval(5 * 86_400)
        return e
    }

    public var isPaidPlan: Bool { plan == .premium || plan == .student || plan == .admin }

    /// The locked feature that owns `tool`, if the owner can't use it now.
    public func lockedFeature(forTool tool: String) -> Feature? {
        guard plan != .admin else { return nil }
        return (catalog.isEmpty ? FeatureCatalog.all : catalog).first { $0.tools.contains(tool) && !features.contains($0.key) }
    }

    /// Tools hidden from the model on this plan.
    public var lockedTools: Set<String> {
        guard plan != .admin else { return [] }
        return Set((catalog.isEmpty ? FeatureCatalog.all : catalog).filter { !features.contains($0.key) }.flatMap(\.tools))
    }

    public func feature(_ key: String) -> Feature? { (catalog.isEmpty ? FeatureCatalog.all : catalog).first { $0.key == key } }

    /// Whole days of Premium left (rounded up), when on a time-limited plan.
    public func daysLeft(now: Date = Date()) -> Int? {
        guard let premiumUntil, plan == .premium || plan == .student else { return nil }
        let s = premiumUntil.timeIntervalSince(now)
        return s > 0 ? Int((s / 86_400).rounded(.up)) : 0
    }

    /// "Free", "Student · 5 days left", "Premium · 1 day left", "Admin", plus " · Founding member" for the first 100.
    public func badge(now: Date = Date()) -> String {
        let base = planBadge(now: now)
        guard let n = foundingNumber, plan != .admin else { return base }
        return base + " · Founding member"
    }

    private func planBadge(now: Date) -> String {
        switch plan {
        case .free: return "Free"
        case .admin: return "Admin"
        case .premium, .student:
            let name = plan == .premium ? "Premium" : "Student"
            guard let d = daysLeft(now: now) else { return name }
            return "\(name) · \(d) \(d == 1 ? "day" : "days") left"
        }
    }

    /// "₹199/month + GST".
    public func priceLine(student: Bool = false) -> String {
        let monthly = foundingNumber != nil ? prices.foundingMonthly : (student ? prices.studentMonthly : prices.premiumMonthly)
        return "₹\(monthly)/month" + (prices.gst == "extra" ? " + GST" : "")
    }
}

/// The built-in copy of the server's catalog: the fallback before the first heartbeat and for evals. The server's
/// `catalog` wins when present, so features can move between Free and Premium without an app release.
public enum FeatureCatalog {
    public static let all: [Entitlements.Feature] = free + premium + soon

    static let free: [Entitlements.Feature] = [
        .init(key: "dictation", title: "Dictation", blurb: "Type anywhere by voice, cleaned up as you speak.", tier: .free),
        .init(key: "omi", title: "Omi assistant", blurb: "Ask Omi anything and run your Mac by voice.", tier: .free),
        .init(key: "gmail_read", title: "Gmail", blurb: "Read mail and get an inbox summary.", tier: .free,
              tools: ["gmail.inbox_summary", "mail.latest", "mail.unread_count"]),
        .init(key: "calendar_view", title: "Calendar", blurb: "What's on today, tomorrow, this week.", tier: .free,
              tools: ["calendar.agenda", "calendar.join_meeting"]),
        .init(key: "files", title: "Files", blurb: "Find, open and move files.", tier: .free,
              tools: ["files.find", "files.open", "files.move", "files.reveal", "files.rename", "files.create_folder"]),
        .init(key: "media", title: "YouTube and Spotify", blurb: "Play, pause and switch, in the tab you already have.", tier: .free),
        .init(key: "meetings", title: "Meetings", blurb: "Record, transcribe and get English notes.", tier: .free),
        .init(key: "memory", title: "Memory", blurb: "Omi remembers what you tell it.", tier: .free),
        .init(key: "dev_basics", title: "Terminal, GitHub and editors", blurb: "Read-only terminal, repos and commits, open in your editor.",
              tier: .free),
        .init(key: "connectors", title: "Connected apps", blurb: "Notion, Slack and more through connectors.", tier: .free),
    ]

    static let premium: [Entitlements.Feature] = [
        .init(key: "whatsapp", title: "WhatsApp", blurb: "Read, reply, send, summarize chats and call.", tier: .premium,
              tools: ["whatsapp.unread_summary", "whatsapp.read_chat", "whatsapp.send_message", "whatsapp.reply", "whatsapp.call"]),
        .init(key: "web_answers", title: "Live web answers", blurb: "Weather, news, facts and research from the web.", tier: .premium,
              tools: ["web.search"]),
        .init(key: "page_summary", title: "Summarize this page", blurb: "Ask about the page you're reading.", tier: .premium,
              tools: ["chrome.read_page"]),
        .init(key: "screen_vision", title: "Screen vision", blurb: "Omi looks at your screen when text isn't enough.", tier: .premium),
        .init(key: "email_send", title: "Send email", blurb: "Write and send mail by voice.", tier: .premium,
              tools: ["gmail.send", "mail.send", "mail.draft"]),
        .init(key: "calendar_create", title: "Create events", blurb: "Block time and add events by voice.", tier: .premium,
              tools: ["calendar.create_event"]),
        .init(key: "files_read", title: "Read documents", blurb: "Ask what's inside PDFs and documents.", tier: .premium,
              tools: ["files.read"]),
        .init(key: "files_trash", title: "Move to Trash", blurb: "Clean up files by voice.", tier: .premium, tools: ["files.trash"]),
        .init(key: "polished_dictation", title: "Polished dictation", blurb: "Full rewrite in the tone you want.", tier: .premium),
        .init(key: "thinking_model", title: "Thinking model", blurb: "A stronger model for hard questions.", tier: .premium),
        .init(key: "app_control", title: "Omi cursor", blurb: "Omi clicks and types in any app with its own cursor.", tier: .premium,
              tools: ["computer.do"]),
        .init(key: "background_jobs", title: "Background jobs", blurb: "Long multi-step jobs that run while you work.", tier: .premium,
              tools: ["task.start"]),
        .init(key: "mac_scripts", title: "Mac scripts", blurb: "Automate Mac apps with scripts and menu commands.", tier: .premium,
              tools: ["script.run"]),
        .init(key: "terminal_changes", title: "Terminal changes", blurb: "Commands that change things, after your yes.", tier: .premium),
        .init(key: "coding_agents", title: "Coding agents", blurb: "Hand coding jobs to Claude Code or Codex.", tier: .premium,
              tools: ["dev.code"]),
        .init(key: "proactive", title: "Morning brief and nudges", blurb: "Your day each morning, and watchers that remind you.",
              tier: .premium, tools: ["watch.add", "watch.cancel", "watch.list"]),
        .init(key: "extra_voices", title: "Extra voices", blurb: "Choose Omi's voice.", tier: .premium),
        .init(key: "wake_word", title: "\"Omi\" wake word", blurb: "Talk hands-free, no key needed.", tier: .premium),
        .init(key: "speaker_bargein", title: "Talk over Omi", blurb: "Interrupt Omi even on speakers.", tier: .premium),
        .init(key: "learning", title: "Omi learns", blurb: "Remembers what worked and gets better with your feedback.", tier: .premium),
    ]

    static let soon: [Entitlements.Feature] = [
        .init(key: "multi_cursor", title: "Multi-cursor", blurb: "Several Omi cursors working in different apps at once.", tier: .soon,
              teaser: "multi_cursor"),
        .init(key: "teach_once", title: "Teach once", blurb: "Show Omi a task once; it repeats it whenever you ask.", tier: .soon,
              teaser: "teach_once"),
        .init(key: "fastest_way", title: "Learns your fastest way", blurb: "Omi gets quicker at your routines every time.", tier: .soon,
              teaser: "fastest_way"),
        .init(key: "instant_replies", title: "Instant replies", blurb: "Answers in under a second, as you finish speaking.", tier: .soon,
              teaser: "instant_replies"),
        .init(key: "voice_edits", title: "Voice edits", blurb: "Select text and say \"shorter\" or \"more formal\".", tier: .soon,
              teaser: "voice_edits"),
        .init(key: "promise_tracker", title: "Promise tracker", blurb: "Catches \"I'll send it tonight\" and reminds you.", tier: .soon,
              teaser: "promise_tracker"),
        .init(key: "android_phone", title: "Omi on your phone", blurb: "Your Android phone, right on your Mac.", tier: .soon,
              teaser: "android_phone"),
        .init(key: "autopilot", title: "Overnight autopilot", blurb: "Jobs that run while you sleep, ready by morning.", tier: .soon,
              teaser: "autopilot"),
        .init(key: "meeting_agent", title: "Omi joins your meetings", blurb: "Takes notes and answers questions live.", tier: .soon,
              teaser: "meeting_agent"),
    ]
}
