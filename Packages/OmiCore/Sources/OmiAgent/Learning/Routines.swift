import Foundation
import OmiTools

// Watches your day and gets better: mines the local activity timeline for sequences the owner repeats (same apps,
// sites or files in the same order, at a similar time of day or right after the same thing), at least 3 days out
// of the last 14, and offers to do them with one word. Pure logic over an injected source, so it is testable.

/// One thing the owner opened, as the miner sees it.
public struct ActivityItem: Sendable, Equatable {
    public enum Kind: String, Sendable, Codable { case app, page, file }
    public var kind: Kind
    /// App name, page URL or host, or file path.
    public var key: String
    public var at: Date
    /// How long it stayed in front, when known (app switches shorter than a few seconds are noise).
    public var duration: TimeInterval?

    public init(kind: Kind, key: String, at: Date, duration: TimeInterval? = nil) {
        self.kind = kind; self.key = key; self.at = at; self.duration = duration
    }
}

/// Where activity comes from (the timeline in the app; arrays in tests).
public protocol ActivitySource: Sendable {
    func activity(from: Date, to: Date) async throws -> [ActivityItem]
}

/// The activity timeline (`TimelineStore`) as a miner source. Window titles are skipped: apps, pages, files only.
public struct TimelineActivitySource: ActivitySource {
    public let store: TimelineStore
    public var limit: Int

    public init(store: TimelineStore, limit: Int = 20_000) { self.store = store; self.limit = limit }

    public func activity(from: Date, to: Date) async throws -> [ActivityItem] {
        try await store.query(text: nil, from: from, to: to, limit: limit).compactMap { e -> ActivityItem? in
            let duration = e.endedAt.map { $0.timeIntervalSince(e.startedAt) }
            switch e.kind {
            case .app: return e.app.map { ActivityItem(kind: .app, key: $0, at: e.startedAt, duration: duration) }
            case .page: return e.url.map { ActivityItem(kind: .page, key: $0, at: e.startedAt, duration: duration) }
            case .file: return e.path.map { ActivityItem(kind: .file, key: $0, at: e.startedAt, duration: duration) }
            case .window: return nil
            }
        }.sorted { $0.at < $1.at }
    }
}

/// A repeated sequence Omi can offer to do with one word.
public struct RoutineSuggestion: Sendable, Equatable, Identifiable {
    public enum Days: String, Sendable, Equatable { case weekdays, weekends, everyDay, mostDays }

    public struct Item: Sendable, Equatable {
        public var kind: ActivityItem.Kind
        /// Normalized key: app name, host, or path.
        public var key: String
        /// For the owner: "Gmail", "Slack", "report.xlsx".
        public var label: String
    }

    /// Stable id: the items' tokens joined.
    public var id: String
    public var items: [Item]
    /// "Every weekday ~9:40 am you open Gmail, then Slack, then Calendar. Want me to do that with one word?"
    public var message: String
    /// 0…1.
    public var confidence: Double
    /// Distinct days it happened in the window.
    public var days: Int
    /// Typical start, minutes after midnight (time routines).
    public var minuteOfDay: Int?
    public var pattern: Days?
    /// What it follows (trigger routines): the label of the item before it.
    public var trigger: String?

    /// Steps on existing tools, ready to save as a skill.
    public var steps: [TaughtStep] {
        items.map { item in
            switch item.kind {
            case .app: return TaughtStep(tool: "apps.open", args: ["app": item.label], say: "Open \(item.label)")
            case .page: return TaughtStep(tool: "web.open_or_search", args: ["query": "https://\(item.key)"], say: "Open \(item.label)")
            case .file:
                return TaughtStep(tool: "files.open", args: ["path": item.key], say: "Open \((item.key as NSString).lastPathComponent)")
            }
        }
    }

    /// The routine as a taught skill the owner can run by name ("morning").
    public func asSkill(name: String, now: Date) -> TaughtSkill {
        TaughtSkill(id: SkillBuilder.slug(name), name: name, keywords: IntentKeywords.of(name), steps: steps, parameters: [], createdAt: now)
    }
}

public struct RoutineMiner: Sendable {
    public var calendar: Calendar
    public var windowDays = 14
    public var minDays = 3
    /// Longest gap between two items of one routine.
    public var maxGap: TimeInterval = 300
    /// How far from the typical time an occurrence may start, in minutes.
    public var timeTolerance = 45
    /// App visits shorter than this are passing through.
    public var minVisit: TimeInterval = 3
    public var minConfidence = 0.35

    static let ignoredApps: Set<String> = ["loginwindow", "nument", "omi", "screensaverengine", "dock", "spotlight", "control center",
                                           "notification center", "notificationcenter", "systemuiserver", "universalcontrol"]
    static let browsers = ["google chrome", "chrome", "safari", "arc", "brave browser", "firefox", "microsoft edge"]
    static let siteNames: [String: String] = [
        "mail.google.com": "Gmail", "calendar.google.com": "Google Calendar", "docs.google.com": "Google Docs",
        "drive.google.com": "Google Drive", "meet.google.com": "Google Meet", "sheets.google.com": "Google Sheets",
        "github.com": "GitHub", "web.whatsapp.com": "WhatsApp Web", "youtube.com": "YouTube", "app.slack.com": "Slack",
        "linkedin.com": "LinkedIn", "x.com": "X", "twitter.com": "X", "notion.so": "Notion", "chatgpt.com": "ChatGPT",
        "claude.ai": "Claude", "outlook.office.com": "Outlook", "figma.com": "Figma", "reddit.com": "Reddit",
    ]

    public init(calendar: Calendar = .current) { self.calendar = calendar }

    /// Reads the last `windowDays` from `source` and mines them.
    public func suggestions(from source: any ActivitySource, now: Date, limit: Int = 3) async -> [RoutineSuggestion] {
        let from = now.addingTimeInterval(-Double(windowDays) * 86_400)
        guard let items = try? await source.activity(from: from, to: now) else { return [] }
        return mine(items, now: now, limit: limit)
    }

    struct Token: Equatable {
        var id: String
        var item: RoutineSuggestion.Item
        var at: Date
    }

    struct Occurrence {
        var start: Date
        var day: Date
        var minute: Int
        var trigger: Token?
    }

    struct Candidate {
        var suggestion: RoutineSuggestion
        var tokens: [String]
    }

    public func mine(_ items: [ActivityItem], now: Date, limit: Int = 3) -> [RoutineSuggestion] {
        let tokens = tokenize(items, now: now)
        guard tokens.count >= 2 else { return [] }
        let activeDays = Set(tokens.map { calendar.startOfDay(for: $0.at) })

        // Every run of 2–4 distinct items with short gaps, keyed by the sequence.
        var occurrences: [[String]: [Occurrence]] = [:]
        var itemsFor: [[String]: [RoutineSuggestion.Item]] = [:]
        for i in tokens.indices {
            for length in 2...4 where i + length <= tokens.count {
                let run = Array(tokens[i..<(i + length)])
                guard Set(run.map(\.id)).count == length else { break }
                guard zip(run, run.dropFirst()).allSatisfy({ $1.at.timeIntervalSince($0.at) <= maxGap }) else { break }
                let key = run.map(\.id)
                let trigger = i > 0 && tokens[i].at.timeIntervalSince(tokens[i - 1].at) <= maxGap ? tokens[i - 1] : nil
                occurrences[key, default: []].append(Occurrence(start: run[0].at, day: calendar.startOfDay(for: run[0].at),
                                                                minute: minuteOfDay(run[0].at), trigger: trigger))
                itemsFor[key] = run.map(\.item)
            }
        }

        var candidates: [Candidate] = []
        for (key, occ) in occurrences {
            guard Set(occ.map(\.day)).count >= minDays, let seqItems = itemsFor[key] else { continue }
            if let c = timeRoutine(key, seqItems, occ, activeDays: activeDays) { candidates.append(c) }
            else if let c = triggerRoutine(key, seqItems, occ, tokens: tokens) { candidates.append(c) }
        }

        // A shorter sequence inside a longer one that happens about as often is the same routine.
        let kept = candidates.filter { c in
            !candidates.contains { o in
                o.tokens.count > c.tokens.count && Self.contains(o.tokens, c.tokens) && o.suggestion.days >= c.suggestion.days - 1
            }
        }
        return kept.map(\.suggestion)
            .filter { $0.confidence >= minConfidence }
            .sorted { ($0.confidence, $0.items.count, $1.id) > ($1.confidence, $1.items.count, $0.id) }
            .prefix(limit).map { $0 }
    }

    // MARK: Time routines

    func timeRoutine(_ key: [String], _ items: [RoutineSuggestion.Item], _ occ: [Occurrence], activeDays: Set<Date>) -> Candidate? {
        // The center whose ±tolerance window covers the most distinct days.
        var best: (center: Int, cluster: [Occurrence])?
        for o in occ {
            var perDay: [Date: Occurrence] = [:]
            for x in occ where abs(Self.circular(x.minute - o.minute)) <= timeTolerance {
                if let cur = perDay[x.day], abs(Self.circular(cur.minute - o.minute)) <= abs(Self.circular(x.minute - o.minute)) { continue }
                perDay[x.day] = x
            }
            let cluster = Array(perDay.values)
            if cluster.count > (best?.cluster.count ?? 0) { best = (o.minute, cluster) }
        }
        guard let best, best.cluster.count >= minDays else { return nil }
        let minutes = best.cluster.map(\.minute).sorted()
        let median = minutes[minutes.count / 2]
        let spread = Double(minutes.map { abs(Self.circular($0 - median)) }.reduce(0, +)) / Double(minutes.count)
        let weekdays = best.cluster.map { calendar.component(.weekday, from: $0.day) }
        let pattern: RoutineSuggestion.Days
        let eligible: Int
        let isWeekend = { (d: Int) in d == 1 || d == 7 }
        if weekdays.allSatisfy({ !isWeekend($0) }) {
            pattern = .weekdays
            eligible = activeDays.filter { !isWeekend(calendar.component(.weekday, from: $0)) }.count
        } else if weekdays.allSatisfy(isWeekend) {
            pattern = .weekends
            eligible = activeDays.filter { isWeekend(calendar.component(.weekday, from: $0)) }.count
        } else {
            eligible = activeDays.count
            pattern = Double(best.cluster.count) >= 0.8 * Double(eligible) ? .everyDay : .mostDays
        }
        let support = min(1, Double(best.cluster.count) / Double(max(eligible, minDays)))
        let tightness = max(0, 1 - spread / Double(timeTolerance))
        let lengthBonus = min(1, Double(items.count - 1) / 3)
        let confidence = Self.round2(0.6 * support + 0.25 * tightness + 0.15 * lengthBonus)
        let lead: String = switch pattern {
        case .weekdays: "Every weekday"
        case .weekends: "Every weekend"
        case .everyDay: "Every day"
        case .mostDays: "Most days"
        }
        let rounded = (median + 2) / 5 * 5 % 1_440
        let message = "\(lead) ~\(Self.clock(rounded)) you open \(Self.list(items.map(\.label))). Want me to do that with one word?"
        return Candidate(suggestion: RoutineSuggestion(id: key.joined(separator: "|"), items: items, message: message, confidence: confidence,
                                                       days: best.cluster.count, minuteOfDay: rounded, pattern: pattern, trigger: nil),
                         tokens: key)
    }

    // MARK: Trigger routines

    func triggerRoutine(_ key: [String], _ items: [RoutineSuggestion.Item], _ occ: [Occurrence], tokens: [Token]) -> Candidate? {
        var byTrigger: [String: (token: Token, days: Set<Date>)] = [:]
        for o in occ {
            guard let t = o.trigger, !key.contains(t.id) else { continue }
            byTrigger[t.id, default: (t, [])].days.insert(o.day)
        }
        guard let top = byTrigger.max(by: { ($0.value.days.count, $1.key) < ($1.value.days.count, $0.key) }),
              top.value.days.count >= minDays else { return nil }
        let triggerID = top.key, best = top.value
        let triggerDays = Set(tokens.filter { $0.id == triggerID }.map { calendar.startOfDay(for: $0.at) }).count
        let support = Double(best.days.count) / Double(max(triggerDays, minDays))
        let volume = min(1, Double(best.days.count) / 7)
        let lengthBonus = min(1, Double(items.count - 1) / 3)
        let confidence = Self.round2(0.6 * support + 0.25 * volume + 0.15 * lengthBonus)
        let message = "After you open \(best.token.item.label), you usually open \(Self.list(items.map(\.label))). "
            + "Want me to do that with one word?"
        return Candidate(suggestion: RoutineSuggestion(id: ([triggerID] + key).joined(separator: "|"), items: items, message: message,
                                                       confidence: confidence, days: best.days.count, minuteOfDay: nil, pattern: nil,
                                                       trigger: best.token.item.label),
                         tokens: [triggerID] + key)
    }

    // MARK: Tokens

    /// Items in the window as tokens: noise dropped, a browser followed by its page folded into the page, repeats collapsed.
    func tokenize(_ items: [ActivityItem], now: Date) -> [Token] {
        let from = now.addingTimeInterval(-Double(windowDays) * 86_400)
        let sorted = items.filter { $0.at >= from && $0.at <= now }.sorted { $0.at < $1.at }
        var out: [Token] = []
        for (i, item) in sorted.enumerated() {
            if item.kind == .app {
                let lower = item.key.lowercased()
                if Self.ignoredApps.contains(lower) { continue }
                if let d = item.duration, d < minVisit { continue }
                if Self.browsers.contains(lower), i + 1 < sorted.count, sorted[i + 1].kind == .page,
                   sorted[i + 1].at.timeIntervalSince(item.at) <= 60 { continue }
            }
            guard let token = token(item) else { continue }
            if out.last?.id == token.id { continue }
            out.append(token)
        }
        return out
    }

    func token(_ item: ActivityItem) -> Token? {
        let key = item.key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        switch item.kind {
        case .app:
            return Token(id: "app:" + key.lowercased(), item: .init(kind: .app, key: key, label: key), at: item.at)
        case .page:
            var host = (URLComponents(string: key)?.host ?? (key.contains("/") ? nil : key))?.lowercased()
            if host?.hasPrefix("www.") == true { host = String(host?.dropFirst(4) ?? "") }
            guard let host, !host.isEmpty else { return nil }
            return Token(id: "page:" + host, item: .init(kind: .page, key: host, label: Self.siteNames[host] ?? host), at: item.at)
        case .file:
            return Token(id: "file:" + key, item: .init(kind: .file, key: key, label: (key as NSString).lastPathComponent), at: item.at)
        }
    }

    // MARK: Helpers

    func minuteOfDay(_ date: Date) -> Int {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        return (c.hour ?? 0) * 60 + (c.minute ?? 0)
    }

    /// Minute difference folded into −720…720 (11:50 pm and 12:10 am are 20 minutes apart).
    static func circular(_ d: Int) -> Int {
        var x = d % 1_440
        if x > 720 { x -= 1_440 }
        if x < -720 { x += 1_440 }
        return x
    }

    static func contains(_ a: [String], _ b: [String]) -> Bool {
        guard b.count <= a.count else { return false }
        return (0...(a.count - b.count)).contains { Array(a[$0..<($0 + b.count)]) == b }
    }

    /// 580 → "9:40 am".
    static func clock(_ minute: Int) -> String {
        let h = minute / 60, m = minute % 60
        let h12 = h % 12 == 0 ? 12 : h % 12
        return String(format: "%ld:%02ld %@", h12, m, h < 12 ? "am" : "pm")
    }

    /// ["A", "B", "C"] → "A, then B, then C".
    static func list(_ labels: [String]) -> String { labels.joined(separator: ", then ") }

    static func round2(_ x: Double) -> Double { (min(1, max(0, x)) * 100).rounded() / 100 }
}
