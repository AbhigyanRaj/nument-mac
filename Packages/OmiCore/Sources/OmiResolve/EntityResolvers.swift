import Foundation

// Step 15.6: apps, projects and Chrome profiles. Pure logic over injected candidate lists; the
// index builders (NSWorkspace / folder scan / Chrome `Local State`) live in OmiTools and pass lists in.

/// Shared name scoring for non-person entities (exact names are decisive here).
enum EntityNameScorer {
    struct Prepared: Sendable {
        let core: String
        let squash: String
        let folded: String
        let compact: String        // no spaces: "whatsapp", "vscode"
        let tokens: Set<String>
        let foldedTokens: Set<String>
        let initials: String       // "visual studio code" → "vsc"
    }

    static func prepare(_ text: String) -> Prepared {
        let n = NameNormalizer.normalize(splitCamelCase(text))
        return Prepared(
            core: n.core,
            squash: n.squash,
            folded: n.folded,
            compact: n.core.replacingOccurrences(of: " ", with: ""),
            tokens: Set(n.tokens),
            foldedTokens: Set(n.foldedTokens),
            initials: String(n.tokens.compactMap(\.first))
        )
    }

    /// "VeraawellAPI" → "Veraawell API", "nument-backend" handled by normalization.
    static func splitCamelCase(_ s: String) -> String {
        var out = ""
        var prev: Character?
        for c in s {
            if let p = prev, c.isUppercase, p.isLowercase { out.append(" ") }
            out.append(c)
            prev = c
        }
        return out
    }

    /// Score in 0…1 and whether it is decisive (exact / alias).
    static func score(query q: Prepared, name n: Prepared) -> (Double, MatchReason, Bool) {
        if q.core.isEmpty || n.core.isEmpty { return (0, .none, false) }
        if q.core == n.core { return (1, .exact, true) }
        if q.compact == n.compact { return (0.97, .exact, true) }
        if q.squash == n.squash || q.folded == n.folded { return (0.95, .squash, true) }
        // Every query token is in the name: "chrome" → "Google Chrome", "nument" → "nument backend".
        if q.foldedTokens.isSubset(of: n.foldedTokens) {
            let extra = n.foldedTokens.count - q.foldedTokens.count
            return (max(0.75, 0.9 - 0.03 * Double(max(0, extra - 1))), .text, false)
        }
        if q.compact.count >= 2 && q.compact == n.initials { return (0.86, .text, false) }
        // Fuzzy: penalize query words the name doesn't have ("slack and message rahul" is not Slack).
        let jw = Similarity.jaroWinkler(q.folded, n.folded)
        let compactJW = Similarity.jaroWinkler(q.compact, n.compact)
        var best = max(jw, compactJW)
        let unmatched = q.foldedTokens.filter { t in
            !n.foldedTokens.contains { Similarity.jaroWinkler(t, $0) >= 0.88 }
        }.count
        if unmatched > 0 && q.foldedTokens.count > 1 {
            best *= Double(q.foldedTokens.count - unmatched) / Double(q.foldedTokens.count)
        }
        return (best * 0.92, best >= 0.9 ? .text : .none, false)
    }

    /// Words that don't name an entity ("the", "app", "wala", "ko", …).
    static func clean(_ text: String, extraStopWords: Set<String>) -> String {
        let stop: Set<String> = ["the", "a", "an", "app", "application", "wala", "wali", "wale", "vala", "ko", "se",
                                 "mein", "me", "my", "mera", "meri", "apna", "apni", "please"]
        let tokens = NameNormalizer.basicNormalize(text).split(separator: " ").map(String.init)
        let kept = tokens.filter { !stop.contains($0) && !extraStopWords.contains($0) }
        return (kept.isEmpty ? tokens : kept).joined(separator: " ")
    }
}

// MARK: - Apps

/// An installed or running application.
public struct AppCandidate: Sendable, Hashable, Identifiable, Codable {
    /// Bundle identifier, e.g. "com.microsoft.VSCode".
    public var id: String
    public var name: String
    public var aliases: [String]
    public var isRunning: Bool

    public init(id: String, name: String, aliases: [String] = [], isRunning: Bool = false) {
        self.id = id
        self.name = name
        self.aliases = aliases
        self.isRunning = isRunning
    }
}

/// "devin" → Devin.app, "vs code" → Visual Studio Code, "whatsapp" → WhatsApp (Step 15.6).
public struct AppResolver: Sendable {
    /// Well-known spoken names → bundle IDs. Only used when that app is in the candidate list.
    public static let builtinAliases: [String: [String]] = [
        "com.microsoft.VSCode": ["vs code", "vscode", "code", "visual studio code", "visual studio"],
        "com.google.Chrome": ["chrome", "google chrome", "browser"],
        "net.whatsapp.WhatsApp": ["whatsapp", "whats app", "watsapp", "wa"],
        "com.apple.Music": ["music", "apple music", "itunes"],
        "com.spotify.client": ["spotify", "gaane"],
        "com.apple.Safari": ["safari"],
        "com.apple.finder": ["finder", "files"],
        "com.apple.systempreferences": ["settings", "system settings", "system preferences", "preferences"],
        "com.tinyspeck.slackmacgap": ["slack"],
        "com.apple.Terminal": ["terminal"],
        "com.apple.Notes": ["notes", "apple notes"],
        "com.apple.mail": ["mail", "apple mail"],
        "com.apple.iCal": ["calendar", "ical"],
        "com.apple.reminders": ["reminders"],
        "com.apple.ActivityMonitor": ["activity monitor", "task manager"],
        "com.apple.calculator": ["calculator", "calc"],
        "us.zoom.xos": ["zoom"],
        "com.figma.Desktop": ["figma"],
        "notion.id": ["notion"],
        "com.openai.chat": ["chatgpt", "chat gpt"],
        "com.anthropic.claudefordesktop": ["claude", "cloud", "claude app", "cloud app", "clod", "claud"],
        "com.apple.Preview": ["preview"],
        "com.apple.TextEdit": ["textedit", "text edit"],
        "com.apple.mobilesms": ["messages", "imessage"],
        "com.apple.FaceTime": ["facetime", "face time"],
        "com.apple.Photos": ["photos"],
        "com.apple.AppStore": ["app store"],
    ]

    /// "gmail", "YouTube", "google docs": a website people say like an app.
    public static func isWebService(_ name: String) -> Bool {
        let n = name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return webServices.contains(n) || webServices.contains(n.replacingOccurrences(of: " ", with: ""))
    }

    /// Sites people say like apps ("open gmail"): never a near-miss Mac app.
    static let webServices: Set<String> = [
        "gmail", "youtube", "github", "google", "google docs", "googledocs", "google drive", "googledrive", "google sheets",
        "googlesheets", "google meet", "googlemeet", "linkedin", "twitter", "instagram", "facebook", "netflix", "amazon", "reddit",
        "hotstar", "jio hotstar", "jiohotstar", "prime video", "primevideo", "gemini", "perplexity", "leetcode", "stack overflow",
        "stackoverflow", "outlook", "yahoo mail", "yahoomail",
    ]

    public let policy: DecisionPolicy
    private let entries: [(app: AppCandidate, names: [EntityNameScorer.Prepared], aliasKeys: Set<String>)]

    public init(apps: [AppCandidate], learnedAliases: [Alias] = [], policy: DecisionPolicy = .entities) {
        self.policy = policy
        var learned: [String: [String]] = [:]
        for a in learnedAliases { learned[a.entityID, default: []].append(a.key) }
        entries = apps.map { app in
            let aliasWords = app.aliases + (Self.builtinAliases[app.id] ?? []) + (learned[app.id] ?? [])
            let keys = Set(aliasWords.map { NameNormalizer.basicNormalize($0) })
            let names = [app.name.replacingOccurrences(of: ".app", with: "")].map(EntityNameScorer.prepare)
            return (app, names, keys)
        }
    }

    public func resolve(_ query: String, language: ReplyLanguage = .en) -> Resolution<AppCandidate> {
        let cleaned = EntityNameScorer.clean(query, extraStopWords: [])
        let q = EntityNameScorer.prepare(cleaned)
        guard !q.core.isEmpty else { return .notFound(message: Copy.notFound(query: query, kind: .app, language: language)) }
        var scored: [Scored<AppCandidate>] = []
        for e in entries {
            var (s, reason, decisive) = (0.0, MatchReason.none, false)
            if e.aliasKeys.contains(q.core) || e.aliasKeys.contains(q.compact) {
                (s, reason, decisive) = (1, .alias, true)
            }
            for n in e.names {
                let r = EntityNameScorer.score(query: q, name: n)
                if r.0 > s { (s, reason, decisive) = r }
            }
            if s < 0.4 { continue }
            // "gmail" is a website, not a fuzzy Mail: web services only match an app by its exact name or alias.
            if Self.webServices.contains(q.core) || Self.webServices.contains(q.compact), reason != .alias, reason != .exact { continue }
            let prior = e.app.isRunning ? 0.03 : 0
            scored.append(Scored(candidate: e.app, score: min(1, s + prior), base: s, reason: reason, decisive: decisive))
        }
        return policy.decide(scored, query: query, language: language, kind: .app) { $0.name }
    }

    /// Strict variant for Tier-0 rules: returns an app only on a confident pick.
    public func pick(_ query: String) -> AppCandidate? {
        resolve(query).picked
    }
}

// MARK: - Projects

/// A code project folder.
public struct ProjectCandidate: Sendable, Hashable, Identifiable, Codable {
    public var id: String
    /// Folder name ("nument-backend").
    public var name: String
    public var path: String
    /// `package.json` name, git remote repo name, owner aliases.
    public var otherNames: [String]

    public init(id: String, name: String, path: String, otherNames: [String] = []) {
        self.id = id
        self.name = name
        self.path = path
        self.otherNames = otherNames
    }
}

/// "nument backend" → ~/Desktop/nument-backend (Step 15.6).
public struct ProjectResolver: Sendable {
    public let policy: DecisionPolicy
    private let entries: [(project: ProjectCandidate, names: [EntityNameScorer.Prepared], aliasKeys: Set<String>)]

    /// Every known project, for "all my projects".
    public var all: [ProjectCandidate] { entries.map(\.project) }

    public init(projects: [ProjectCandidate], learnedAliases: [Alias] = [], policy: DecisionPolicy = .entities) {
        self.policy = policy
        var learned: [String: [String]] = [:]
        for a in learnedAliases { learned[a.entityID, default: []].append(a.key) }
        entries = projects.map { p in
            let names = ([p.name] + p.otherNames).map(EntityNameScorer.prepare)
            return (p, names, Set((learned[p.id] ?? []).map { NameNormalizer.basicNormalize($0) }))
        }
    }

    public func resolve(_ query: String, language: ReplyLanguage = .en) -> Resolution<ProjectCandidate> {
        let cleaned = EntityNameScorer.clean(query, extraStopWords: ["project", "repo", "folder", "codebase"])
        let q = EntityNameScorer.prepare(cleaned)
        var scored: [Scored<ProjectCandidate>] = []
        for e in entries {
            var (s, reason, decisive) = (0.0, MatchReason.none, false)
            if e.aliasKeys.contains(q.core) { (s, reason, decisive) = (1, .alias, true) }
            for n in e.names {
                let r = EntityNameScorer.score(query: q, name: n)
                if r.0 > s { (s, reason, decisive) = r }
            }
            if s < 0.4 { continue }
            scored.append(Scored(candidate: e.project, score: s, base: s, reason: reason, decisive: decisive))
        }
        return policy.decide(scored, query: query, language: language, kind: .project) { $0.name }
    }
}

// MARK: - Chrome profiles

/// A Chrome profile from `Local State` → `profile.info_cache`.
public struct ChromeProfile: Sendable, Hashable, Identifiable, Codable {
    /// Profile directory ("Default", "Profile 1").
    public var id: String
    public var name: String
    public var email: String?
    public var aliases: [String]

    public init(id: String, name: String, email: String? = nil, aliases: [String] = []) {
        self.id = id
        self.name = name
        self.email = email
        self.aliases = aliases
    }
}

/// "college wala Chrome" → the IIITD profile, "personal" → Default (Steps 15.6, 18.6).
public struct ChromeProfileResolver: Sendable {
    public let policy: DecisionPolicy
    private let profiles: [ChromeProfile]

    static let personalWords: Set<String> = ["personal", "main", "default", "normal", "own", "gmail", "regular", "usual"]
    static let collegeWords: Set<String> = ["college", "university", "uni", "student", "iiitd", "school", "edu"]
    static let workWords: Set<String> = ["work", "office", "company", "job", "official"]

    public init(profiles: [ChromeProfile], policy: DecisionPolicy = .entities) {
        self.profiles = profiles
        self.policy = policy
    }

    private enum Kind { case personal, college, work, other }

    private static func kind(of p: ChromeProfile) -> Kind {
        guard let email = p.email?.lowercased(), let domain = email.split(separator: "@").last else {
            return p.id == "Default" ? .personal : .other
        }
        if domain.hasSuffix(".edu") || domain.hasSuffix(".ac.in") || domain.contains(".edu.") { return .college }
        if ["gmail.com", "googlemail.com", "yahoo.com", "outlook.com", "hotmail.com", "icloud.com"].contains(String(domain)) {
            return .personal
        }
        return .work
    }

    public func resolve(_ query: String, language: ReplyLanguage = .en) -> Resolution<ChromeProfile> {
        let cleaned = EntityNameScorer.clean(query, extraStopWords: ["chrome", "profile", "account", "browser", "id", "in", "wale", "waala"])
        let q = EntityNameScorer.prepare(cleaned)
        var scored: [Scored<ChromeProfile>] = []
        for p in profiles {
            var (s, reason, decisive) = (0.0, MatchReason.none, false)
            let aliasKeys = Set(p.aliases.map { NameNormalizer.basicNormalize($0) })
            if aliasKeys.contains(q.core) { (s, reason, decisive) = (1, .alias, true) }
            var names = [EntityNameScorer.prepare(p.name)]
            if let email = p.email {
                names.append(EntityNameScorer.prepare(email))
            }
            for n in names {
                let r = EntityNameScorer.score(query: q, name: n)
                if r.0 > s { (s, reason, decisive) = r }
            }
            let k = Self.kind(of: p)
            let words = q.tokens
            let kindScore: Double
            if !words.isDisjoint(with: Self.collegeWords) && k == .college {
                kindScore = 0.92
            } else if !words.isDisjoint(with: Self.workWords) && k == .work {
                kindScore = 0.92
            } else if !words.isDisjoint(with: Self.personalWords) && k == .personal {
                kindScore = p.id == "Default" ? 0.95 : 0.9
            } else {
                kindScore = 0
            }
            if kindScore > s { (s, reason, decisive) = (kindScore, .text, false) }
            if s < 0.4 { continue }
            scored.append(Scored(candidate: p, score: s, base: s, reason: reason, decisive: decisive))
        }
        return policy.decide(scored, query: query, language: language, kind: .chromeProfile) { $0.name }
    }
}
