import Foundation
import OmiFoundation
import OmiTools
import Synchronization
import Testing

@testable import OmiAgent

/// A WhatsApp whose chat list is either readable (`list`) or not (nil → throws like the live driver does).
final class ScriptedWhatsApp: WhatsAppService, Sendable {
    let list: WhatsAppUI.ChatListRead?
    let messages: [WhatsAppUI.Message]
    let fronts = Mutex<[Bool]>([])
    init(_ list: WhatsAppUI.ChatListRead?, messages: [WhatsAppUI.Message] = []) {
        self.list = list
        self.messages = messages
    }
    func chatList(front: Bool) async throws -> WhatsAppUI.ChatListRead {
        fronts.withLock { $0.append(front) }
        guard let list else { throw ToolError.failed(WhatsAppUI.unreadableMessage) }
        return list
    }
    func chats() async throws -> [WhatsAppUI.ChatRow] { try await chatList(front: true).rows }
    func read(_ chat: String, limit: Int) async throws -> [WhatsAppUI.Message] { messages }
    func send(_ text: String, to chat: String) async throws -> ToolResult { .fail("not in tests") }
    func call(_ chat: String, video: Bool) async throws -> ToolResult { .fail("not in tests") }
}

@Suite struct RuleHonestyTests {
    static func fakeQuit(_ result: ToolResult) -> ToolDefinition {
        ToolDefinition(name: "apps.quit", description: "x", schema: .object([.init("app", .string())]), risk: .reversible, pack: .apps) { _, _ in result }
    }

    @Test func unverifiedRuleResultSpeaksTheToolNotTheCannedReply() async throws {
        let h = try Harness.make([], tools: [Self.fakeQuit(.ok("I asked Slack to quit, but it's still open.", verified: false))],
                                 rules: RulesFixtures.engine)
        let events = await h.run("quit Slack")
        #expect(h.provider.callCount == 0)
        #expect(events.spoken == "I asked Slack to quit, but it's still open.")
    }

    @Test func verifiedRuleResultKeepsTheCannedReply() async throws {
        let h = try Harness.make([], tools: [Self.fakeQuit(.ok("Quit."))], rules: RulesFixtures.engine)
        #expect(await h.run("quit Slack").spoken == "Closed Slack.")
    }

    @Test func pauseWithNothingPlayingSaysSo() async throws {
        let pause = ToolDefinition(name: "spotify.control", description: "x", schema: .object([.init("op", .string())]), risk: .safe,
                                   pack: .spotify, sideEffects: true) { _, _ in .ok("Nothing's playing in Spotify or Chrome.", data: ["noop": true]) }
        let h = try Harness.make([], tools: [pause], rules: RulesFixtures.engine)
        #expect(await h.run("pause the music").spoken == "Nothing's playing in Spotify or Chrome.")
    }
}

@Suite struct WhatsAppHonestyTests {
    func unread(_ wa: ScriptedWhatsApp) async throws -> ToolResult {
        let ctx = ToolContext(services: ToolServices(claudeCode: nil, whatsapp: { wa }))
        return try await WhatsAppPack.unread.execute(ToolArguments([:]), ctx)
    }

    @Test func unreadableListIsAnErrorNotNone() async throws {
        let wa = ScriptedWhatsApp(nil)
        let r = try await unread(wa)
        #expect(!r.ok)
        #expect(r.summary == WhatsAppUI.unreadableMessage)
        #expect(!r.summary.lowercased().contains("no unread"))
        #expect(wa.fronts.withLock { $0 } == [true])    // the owner asked: allowed to bring WhatsApp up
    }

    @Test func noneOnlyFromAPositiveReadWithZeroBadges() async throws {
        let read = WhatsAppUI.ChatListRead(rows: [.init(name: "Rahul", preview: "ok", time: "10:05", unread: 0)], unreadBadge: 0)
        let r = try await unread(ScriptedWhatsApp(read))
        #expect(r.ok && r.summary == "No unread WhatsApp messages." && r.verification == .verified)
    }

    @Test func sidebarCountWithoutVisibleRowsIsNotNone() async throws {
        let read = WhatsAppUI.ChatListRead(rows: [.init(name: "Rahul", preview: "ok", unread: 0)], unreadBadge: 2)
        let r = try await unread(ScriptedWhatsApp(read))
        #expect(r.summary == "WhatsApp shows 2 unread chats, but I couldn't see which.")
        #expect(r.verification != .verified)
    }

    @Test func visionZeroIsHedged() async throws {
        let read = WhatsAppUI.ChatListRead(rows: [.init(name: "Rahul", preview: "ok", unread: 0)], source: .vision)
        let r = try await unread(ScriptedWhatsApp(read))
        #expect(r.summary == "I don't see unread chats on WhatsApp's screen.")
        #expect(r.verification != .verified)
    }

    @Test func listsUnreadAndCountsTheRest() async throws {
        let read = WhatsAppUI.ChatListRead(rows: [
            .init(name: "Mom", preview: "call me", time: "11:42", unread: 2), .init(name: "Work", preview: "", unread: 0),
        ], unreadBadge: 3)
        let r = try await unread(ScriptedWhatsApp(read))
        #expect(r.ok && r.verification == .verified)
        #expect(r.summary == "Mom (2): call me\n2 more unread chats further down the list.")
    }

    @Test func emptyConversationReadIsAFailure() async throws {
        let wa = ScriptedWhatsApp(WhatsAppUI.ChatListRead(rows: [.init(name: "Mom", preview: "hi", unread: 1)]))
        let ctx = ToolContext(services: ToolServices(claudeCode: nil, whatsapp: { wa }))
        let r = try await WhatsAppPack.read.execute(ToolArguments(["chat": "Mom"]), ctx)
        #expect(!r.ok && r.summary == "I opened Mom but couldn't read its messages.")
    }

    @Test func backgroundBriefNeverBringsWhatsAppForward() async {
        let wa = ScriptedWhatsApp(WhatsAppUI.ChatListRead(rows: [.init(name: "Mom", preview: "hi", unread: 1)]))
        let sources = ProactiveSources(whatsapp: { wa }, whatsappReady: { true })
        let chats = await ProactiveEngine.briefChats(sources, ManualClock(now: Date()))
        #expect(chats?.map(\.name) == ["Mom"])
        #expect(wa.fronts.withLock { $0 } == [false])
        // Unreadable in the background → nothing listed (no claim either way).
        let hidden = ScriptedWhatsApp(nil)
        let none = await ProactiveEngine.briefChats(ProactiveSources(whatsapp: { hidden }, whatsappReady: { true }), ManualClock(now: Date()))
        #expect(none?.isEmpty == true)
    }
}
