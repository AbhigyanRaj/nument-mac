import AppKit
import EventKit
import Foundation
import OmiBridge
import OmiFoundation

// MARK: - Apple Calendar and Reminders (EventKit, on this Mac; no Google needed)

/// Calendar events and reminders from the Mac's own stores. Only usable in a process whose Info.plist explains the
/// access (TCC ends a process that asks without the usage string), so tests and CLIs get `nil` from `shared`.
public final class AppleEventKit: @unchecked Sendable {
    public struct Event: Sendable, Equatable {
        public var id: String
        public var title: String
        public var start: Date
        public var end: Date
        public var allDay: Bool
        public var calendar: String
        /// A Zoom / Meet / Teams / Slack link from the event's URL, location or notes.
        public var link: String?
        /// Other people invited (name or email; the owner left out).
        public var attendees: [String]
        /// The owner declined it, or it was cancelled.
        public var declined: Bool

        public init(id: String, title: String, start: Date, end: Date, allDay: Bool, calendar: String, link: String?,
                    attendees: [String] = [], declined: Bool = false) {
            self.id = id
            self.title = title
            self.start = start
            self.end = end
            self.allDay = allDay
            self.calendar = calendar
            self.link = link
            self.attendees = attendees
            self.declined = declined
        }
    }

    public struct Reminder: Sendable, Equatable {
        public var id: String
        public var title: String
        public var due: Date?
        public var list: String
        public var completed: Bool

        public init(id: String, title: String, due: Date?, list: String, completed: Bool) {
            self.id = id
            self.title = title
            self.due = due
            self.list = list
            self.completed = completed
        }
    }

    private let store = EKEventStore()
    private let lock = NSLock()

    /// nil when this process can't ask for Calendars/Reminders (no usage string in Info.plist).
    public static let shared: AppleEventKit? = {
        let info = Bundle.main.infoDictionary ?? [:]
        guard info["NSCalendarsFullAccessUsageDescription"] != nil, info["NSRemindersFullAccessUsageDescription"] != nil else { return nil }
        return AppleEventKit()
    }()

    private init() {}

    func access(_ type: EKEntityType) async -> Bool {
        switch EKEventStore.authorizationStatus(for: type) {
        case .fullAccess: return true
        case .notDetermined, .writeOnly:
            do {
                return type == .event ? try await store.requestFullAccessToEvents() : try await store.requestFullAccessToReminders()
            } catch { return false }
        default: return false
        }
    }

    /// Calendars / Reminders access was already given (proactive polls never ask; tools do).
    public static var calendarAuthorized: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }
    public static var remindersAuthorized: Bool { EKEventStore.authorizationStatus(for: .reminder) == .fullAccess }

    public static let noCalendarAccess = "Turn on Calendars for Omi in System Settings, Privacy and Security, Calendars."
    public static let noRemindersAccess = "Turn on Reminders for Omi in System Settings, Privacy and Security, Reminders."

    public func events(from: Date, to: Date) async throws -> [Event] {
        guard await access(.event) else { throw ToolError.permission(Self.noCalendarAccess) }
        let found: [EKEvent] = lock.withLock {
            store.events(matching: store.predicateForEvents(withStart: from, end: to, calendars: nil))
        }
        return found.sorted { $0.startDate < $1.startDate }.map { e in
            let text = [e.url?.absoluteString, e.location, e.notes].compactMap { $0 }.joined(separator: " ")
            let people = e.attendees ?? []
            let others = people.filter { !$0.isCurrentUser && $0.participantType != .room && $0.participantType != .resource }
                .map { p in p.name ?? p.url.absoluteString.replacingOccurrences(of: "mailto:", with: "") }
            let declined = e.status == .canceled || people.first(where: \.isCurrentUser)?.participantStatus == .declined
            return Event(id: e.eventIdentifier ?? e.calendarItemIdentifier, title: e.title ?? "(no title)", start: e.startDate,
                         end: e.endDate, allDay: e.isAllDay, calendar: e.calendar?.title ?? "", link: MeetingLinks.first(in: text),
                         attendees: others, declined: declined)
        }
    }

    public func createEvent(title: String, start: Date, end: Date, location: String?, notes: String?) async throws -> String {
        guard await access(.event) else { throw ToolError.permission(Self.noCalendarAccess) }
        return try lock.withLock {
            let e = EKEvent(eventStore: store)
            e.title = title
            e.startDate = start
            e.endDate = end
            e.location = location
            e.notes = notes
            guard let cal = store.defaultCalendarForNewEvents else { throw ToolError.failed("No calendar to add events to.") }
            e.calendar = cal
            try store.save(e, span: .thisEvent, commit: true)
            return e.eventIdentifier ?? e.calendarItemIdentifier
        }
    }

    public func eventExists(_ id: String) -> Bool { lock.withLock { store.event(withIdentifier: id) != nil } }

    public func reminders(includeCompleted: Bool = false, list: String? = nil) async throws -> [Reminder] {
        guard await access(.reminder) else { throw ToolError.permission(Self.noRemindersAccess) }
        let calendars: [EKCalendar]? = list.flatMap { name in
            let match = store.calendars(for: .reminder).filter { $0.title.localizedCaseInsensitiveContains(name) }
            return match.isEmpty ? nil : match
        }
        let predicate = includeCompleted ? store.predicateForReminders(in: calendars)
            : store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: calendars)
        let items: [Reminder] = await withCheckedContinuation { cont in
            store.fetchReminders(matching: predicate) { found in
                // Converted here: EKReminder isn't Sendable, so only plain values leave the callback.
                cont.resume(returning: (found ?? []).map { r in
                    Reminder(id: r.calendarItemIdentifier, title: r.title ?? "",
                             due: r.dueDateComponents.flatMap { Calendar.current.date(from: $0) },
                             list: r.calendar?.title ?? "", completed: r.isCompleted)
                })
            }
        }
        return items.sorted { ($0.due ?? .distantFuture) < ($1.due ?? .distantFuture) }
    }

    public func addReminder(title: String, due: Date?, list: String?) async throws -> String {
        guard await access(.reminder) else { throw ToolError.permission(Self.noRemindersAccess) }
        return try lock.withLock {
            let r = EKReminder(eventStore: store)
            r.title = title
            if let due {
                r.dueDateComponents = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: due)
                r.addAlarm(EKAlarm(absoluteDate: due))
            }
            let named = list.flatMap { name in store.calendars(for: .reminder).first { $0.title.localizedCaseInsensitiveContains(name) } }
            guard let cal = named ?? store.defaultCalendarForNewReminders() else { throw ToolError.failed("No Reminders list to add to.") }
            r.calendar = cal
            try store.save(r, commit: true)
            return r.calendarItemIdentifier
        }
    }

    /// Marks reminders done (or not). Returns false when the id is unknown.
    public func setCompleted(_ id: String, _ done: Bool) throws -> Bool {
        try lock.withLock {
            guard let r = store.calendarItem(withIdentifier: id) as? EKReminder else { return false }
            r.isCompleted = done
            try store.save(r, commit: true)
            return true
        }
    }
}

// MARK: - Meeting links (Zoom, Meet, Teams, Slack)

/// Finds meeting links in event text and turns web links into app links where an app is better. Pure.
public enum MeetingLinks {
    static let hosts = ["zoom.us", "meet.google.com", "teams.microsoft.com", "teams.live.com", "slack.com", "webex.com"]

    /// The first meeting link in free text (URL field, location, notes).
    public static func first(in text: String) -> String? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        let ns = text as NSString
        for m in detector.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            guard let url = m.url, let host = url.host?.lowercased() else { continue }
            if hosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) { return url.absoluteString }
        }
        return nil
    }

    /// Zoom web links open the Zoom app directly (`zoommtg://`), keeping the meeting id and passcode. Others unchanged.
    public static func appURL(for link: String) -> String {
        guard let comps = URLComponents(string: link), let host = comps.host?.lowercased(), host == "zoom.us" || host.hasSuffix(".zoom.us")
        else { return link }
        let parts = comps.path.split(separator: "/")
        guard parts.count >= 2, parts[0] == "j" || parts[0] == "s", parts[1].allSatisfy(\.isNumber) else { return link }
        var out = URLComponents()
        out.scheme = "zoommtg"
        out.host = "zoom.us"
        out.path = "/join"
        var items = [URLQueryItem(name: "action", value: "join"), URLQueryItem(name: "confno", value: String(parts[1]))]
        if let pwd = comps.queryItems?.first(where: { $0.name == "pwd" })?.value { items.append(URLQueryItem(name: "pwd", value: pwd)) }
        out.queryItems = items
        return out.string ?? link
    }

    /// Opens a meeting or Slack link in the right app (Zoom app when installed, Slack app for slack.com links).
    @MainActor
    public static func open(_ link: String) async -> ToolResult {
        guard let web = URL(string: link), web.scheme?.hasPrefix("http") == true || web.scheme == "zoommtg" else {
            return .fail("That doesn't look like a link.")
        }
        let host = web.host?.lowercased() ?? ""
        if host.hasSuffix("zoom.us"), NSWorkspace.shared.urlForApplication(withBundleIdentifier: "us.zoom.xos") != nil,
           let app = URL(string: appURL(for: link)), app.scheme == "zoommtg", NSWorkspace.shared.open(app) {
            return .ok("Opening the meeting in Zoom.", verified: false)
        }
        if host.hasSuffix("slack.com"), let slack = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.tinyspeck.slackmacgap") {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            if (try? await NSWorkspace.shared.open([web], withApplicationAt: slack, configuration: cfg)) != nil {
                return .ok("Opened it in Slack.", verified: false)
            }
        }
        return NSWorkspace.shared.open(web) ? .ok(host.contains("meet.google") ? "Opening Google Meet." : "Opened the link.", verified: false)
            : .fail("Couldn't open that link.")
    }
}

// MARK: - Apple Mail (AppleScript)

public enum AppleMailTools {
    static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    static var installed: Bool { NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.mail") != nil }

    public static func unreadCount() async -> ToolResult {
        guard installed else { return .fail("Apple Mail isn't installed.") }
        switch await AppleScriptRunner.shared.run("tell application \"Mail\" to return unread count of inbox") {
        case .success(let s):
            guard let n = Int(s.trimmingCharacters(in: .whitespaces)) else { return .fail("Mail didn't give an unread count.") }
            return .ok(n == 0 ? "No unread mail in Apple Mail." : "\(n) unread in Apple Mail.", data: ["unread": .number(Double(n))])
        case .failure(let e): return .fail(e.localizedDescription)
        }
    }

    /// Sender, subject, date and read state of the newest inbox messages (content written by others: untrusted).
    public static func latest(limit: Int, unreadOnly: Bool) async -> ToolResult {
        guard installed else { return .fail("Apple Mail isn't installed.") }
        let n = max(1, min(limit, 15))
        let filter = unreadOnly ? "(messages of inbox whose read status is false)" : "(messages of inbox)"
        let r = await AppleScriptRunner.shared.run("""
            tell application "Mail"
                set out to ""
                set msgs to \(filter)
                set total to count of msgs
                set k to total
                if k > \(n) then set k to \(n)
                repeat with i from 1 to k
                    set m to item i of msgs
                    set out to out & (sender of m) & "\u{1F}" & (subject of m) & "\u{1F}" & ((date received of m) as string) & "\u{1F}" & ((read status of m) as string) & "\u{1E}"
                end repeat
                return (total as string) & "\u{1D}" & out
            end tell
            """)
        switch r {
        case .success(let s):
            let halves = s.components(separatedBy: "\u{1D}")
            let total = Int(halves.first ?? "") ?? 0
            let rows = (halves.count > 1 ? halves[1] : "").components(separatedBy: "\u{1E}").filter { !$0.isEmpty }.map { $0.components(separatedBy: "\u{1F}") }
            let data = JSONValue.array(rows.map { f -> JSONValue in
                ["from": .string(f.count > 0 ? f[0] : ""), "subject": .string(f.count > 1 ? f[1] : ""), "date": .string(f.count > 2 ? f[2] : ""),
                 "read": .bool(f.count > 3 && f[3] == "true")]
            })
            if rows.isEmpty { return .ok(unreadOnly ? "No unread mail in Apple Mail." : "The Apple Mail inbox is empty.", data: data) }
            let lines = rows.map { f in "\(f.count > 0 ? f[0] : ""): \(f.count > 1 ? f[1] : "")" }
            return .ok("\(total) \(unreadOnly ? "unread" : "in the inbox"). Latest:\n" + lines.joined(separator: "\n"), data: data)
        case .failure(let e): return .fail(e.localizedDescription)
        }
    }

    /// Creates an outgoing message; `send` false leaves it open as a draft for the owner.
    public static func compose(to: String, subject: String, body: String, send: Bool) async -> ToolResult {
        guard installed else { return .fail("Apple Mail isn't installed.") }
        let recipients = to.split(whereSeparator: { $0 == "," || $0 == ";" }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !recipients.isEmpty, recipients.allSatisfy({ $0.contains("@") }) else { return .fail("I need an email address to write to.") }
        let adds = recipients.map { "make new to recipient at end of to recipients with properties {address:\"\(esc($0))\"}" }
            .joined(separator: "\n            ")
        let r = await AppleScriptRunner.shared.run("""
            tell application "Mail"
                set m to make new outgoing message with properties {subject:"\(esc(subject))", content:"\(esc(body))", visible:\(send ? "false" : "true")}
                tell m
                    \(adds)
                end tell
                \(send ? "send m" : "activate")
                return "ok"
            end tell
            """)
        switch r {
        case .success: return send ? .ok("Sent from Apple Mail.", verified: false) : .ok("The draft is open in Mail for you to check.", verified: false)
        case .failure(let e): return .fail(e.localizedDescription)
        }
    }
}
