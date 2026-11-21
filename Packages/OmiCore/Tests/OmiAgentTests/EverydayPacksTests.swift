import Foundation
import OmiFoundation
import OmiResolve
import OmiTools
import Testing
@testable import OmiAgent

/// Records what `dev.code` would open in Terminal.
final class RecordingHandoff: CodingHandoff, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var launches: [(CodingEngine, String, String)] = []
    func launch(engine: CodingEngine, directory: String, prompt: String) async -> ToolResult {
        lock.withLock { launches.append((engine, directory, prompt)) }
        return .ok("Handed to \(engine.displayName) in Terminal.", verified: false)
    }
}

@Suite struct DevCodeToolTests {
    let projects = ProjectResolver(projects: [
        ProjectCandidate(id: "1", name: "voicely-omi", path: "/Users/me/Desktop/voicely-omi", otherNames: ["Omi"]),
        ProjectCandidate(id: "2", name: "nument-backend", path: "/Users/me/Desktop/nument-backend"),
    ])

    func run(_ args: [String: String]) async throws -> (ToolResult, RecordingHandoff) {
        let handoff = RecordingHandoff()
        let resolver = projects
        let ctx = ToolContext(services: ToolServices(projects: { resolver }, claudeCode: nil, localCalendar: nil, coding: handoff))
        let r = try await DevPack.code.execute(ToolArguments(args), ctx)
        return (r, handoff)
    }

    @Test func handsToTheNamedEngineInTheProjectFolder() async throws {
        let (r, h) = try await run(["project": "omi", "task": "ask Codex to fix the login bug"])
        #expect(r.ok)
        #expect(h.launches.first?.0 == .codex && h.launches.first?.1 == "/Users/me/Desktop/voicely-omi")
        #expect(h.launches.first?.2.hasPrefix("ask Codex to fix the login bug") == true && h.launches.first?.2.contains("don't commit") == true)
        let (_, h2) = try await run(["project": "nument backend", "task": "add rate limiting", "engine": "opencode"])
        #expect(h2.launches.first?.0 == .opencode && h2.launches.first?.1 == "/Users/me/Desktop/nument-backend")
    }

    @Test func unknownProjectIsAQuestionNotALaunch() async throws {
        let (r, h) = try await run(["project": "zzqx", "task": "fix it"])
        #expect(!r.ok && h.launches.isEmpty)
    }

    @Test func windowTitleSegments() {
        #expect(DevPack.titleSegments("Package.swift — voicely-omi") == ["Package.swift", "voicely-omi"])
        #expect(DevPack.titleSegments("voicely-omi — zsh — 80×24").first == "voicely-omi")
    }

    @Test func isRegisteredAndOldNameIsGone() {
        let r = ToolRegistry.standard()
        #expect(r.definition("dev.code")?.pack == .dev && r.definition("dev.claude_code") == nil)
        #expect(r.definition("dev.code")?.risk == .risky)
    }
}

@Suite struct EverydayRoutingTests {
    @Test(arguments: [
        ("create a folder called invoices on my desktop", "files"), ("rename this file to final", "files"),
        ("what's the volume at", "system"), ("open bluetooth settings", "system"), ("open my college chrome profile", "chrome"),
        ("open incognito", "chrome"), ("ask codex to fix the tests", "dev"), ("cloud code se login fix karao", "dev"),
        ("what's on my reminders", "reminders"), ("any unread mail in apple mail", "mail"), ("join my zoom meeting", "calendar"),
        ("reply to Gupta family on my way", "whatsapp"),
    ])
    func loadsTheRightPack(_ text: String, _ pack: String) {
        #expect(ToolRegistry.preselect(text: text).contains(ToolPack(rawValue: pack)), "\(text)")
    }

    @Test func guideNamesTheNewTools() {
        for word in ["create a folder", "Codex", "profiles", "reminders", "Apple Mail", "join the next meeting", "last resort"] {
            #expect(CoreTools.packGuide.contains(word), "\(word)")
        }
    }
}

@Suite struct EverydayToolTests {
    @Test func chromeProfileByWords() {
        let all = [ChromeProfile(directory: "Default", name: "Abhigyan", email: "a@gmail.com"),
                   ChromeProfile(directory: "Profile 1", name: "Work", email: "a@company.com"),
                   ChromeProfile(directory: "Profile 2", name: "Abhigyan (IIITD)", email: "a@iiitd.ac.in")]
        #expect(ChromePack.profile("work profile", in: all)?.directory == "Profile 1")
        #expect(ChromePack.profile("college", in: all)?.directory == "Profile 2")
        #expect(ChromePack.profile("personal", in: all)?.directory == "Default")
        #expect(ChromePack.profile("Profile 1", in: all)?.directory == "Profile 1")
        #expect(ChromePack.profile("banana", in: all) == nil)
    }

    @Test func picksTheMeetingToJoin() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func ev(_ title: String, _ startMin: Double, link: String?) -> AppleEventKit.Event {
            AppleEventKit.Event(id: title, title: title, start: now.addingTimeInterval(startMin * 60), end: now.addingTimeInterval((startMin + 30) * 60),
                                allDay: false, calendar: "Work", link: link)
        }
        let events = [ev("Done", -60, link: "https://zoom.us/j/1"), ev("Lunch", 10, link: nil), ev("Standup", 5, link: "https://meet.google.com/x"),
                      ev("Later", 120, link: "https://zoom.us/j/2")]
        #expect(LinksPack.pickMeeting(events, now: now)?.title == "Standup")
        #expect(LinksPack.pickMeeting([ev("Later", 120, link: "https://zoom.us/j/2")], now: now)?.title == "Later")
        #expect(LinksPack.pickMeeting([ev("Lunch", 10, link: nil)], now: now) == nil)
    }

    @Test func createFolderToolMakesItWithUndo() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("omi-cf-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: base) }
        let ctx = ToolContext(services: ToolServices(claudeCode: nil, localCalendar: nil))
        let r = try await FilesPack.createFolder.execute(ToolArguments(["name": "Invoices 2026", "location": base]), ctx)
        let path = (base as NSString).appendingPathComponent("Invoices 2026")
        #expect(r.ok && r.verification == .verified && FileTools.isDirectory(path) && r.undo == .deletePaths([path]))
    }

    @Test func calendarWithoutAnyBackendSaysSo() async throws {
        let ctx = ToolContext(services: ToolServices(claudeCode: nil, localCalendar: nil))
        let r = try await CalendarPack.agenda.execute(ToolArguments([:]), ctx)
        #expect(!r.ok && r.summary.contains("Calendars"))
        let rem = try await RemindersPack.list.execute(ToolArguments([:]), ctx)
        #expect(!rem.ok)
    }
}
