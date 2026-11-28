import Foundation
import OmiLLM
import OmiPrivacy
import Testing

@testable import OmiAgent

/// C2: `prepareTurn` starts chat requests early; `commitTurn` reuses them when the final words match.
@Suite struct SpeculativeTurnTests {
    func collect(_ stream: AsyncStream<AgentEvent>) async -> [AgentEvent] {
        var out: [AgentEvent] = []
        for await e in stream { out.append(e) }
        return out
    }

    /// Waits (briefly) for the provider to see `count` requests.
    func waitForCalls(_ provider: ScriptedProvider, _ count: Int) async {
        for _ in 0..<200 where provider.callCount < count { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func committedMatchReusesTheInFlightRequest() async throws {
        let h = try Harness.make([.events(text("I'm good, thanks! How was your day?"))])
        let started = await h.runtime.prepareTurn(text: "Hey, how are you")
        #expect(started)
        await waitForCalls(h.provider, 1)
        #expect(h.provider.callCount == 1)   // the request left before the owner finished
        let events = await collect(await h.runtime.commitTurn(text: "hey how are you?"))
        #expect(events.outcome?.status == .answered)
        #expect(events.spoken == "I'm good, thanks! How was your day?")
        #expect(h.provider.callCount == 1)   // reused, not sent twice
        #expect(h.provider.captured[0].job == .chat)
        #expect(await h.runtime.hasSpeculation == false)
    }

    @Test func differentFinalWordsCancelAndStartFresh() async throws {
        let h = try Harness.make([.events(text("Speculative answer.")), .events(text("The real answer."))])
        #expect(await h.runtime.prepareTurn(text: "what's the capital of"))
        await waitForCalls(h.provider, 1)
        let events = await collect(await h.runtime.commitTurn(text: "what's the capital of Australia?"))
        #expect(events.spoken == "The real answer.")
        #expect(h.provider.callCount == 2)
        let lastUser = h.provider.captured[1].messages.last { $0.role == .user }?.text ?? ""
        #expect(lastUser.contains("Australia"))
    }

    @Test func actionTurnsStartEarlyButNothingRunsBeforeCommit() async throws {
        let h = try Harness.make([.events(text("ok"))])
        // Action turns start the model early too (speculativeAgent); tool calls stay buffered until commit.
        #expect(await h.runtime.prepareTurn(text: "open Spotify and play lo-fi") == true)
        #expect(await h.runtime.hasSpeculation == true)
        await h.runtime.cancelSpeculation()
        #expect(await h.runtime.hasSpeculation == false)
    }

    @Test func speculativeToolCallsRunOnlyAfterCommit() async throws {
        let log = ToolLog()
        let h = try Harness.make(
            [.events(call("test.lookup", #"{"q":"weather"}"#)), .events(text("Looks sunny."))], log: log)
        #expect(await h.runtime.prepareTurn(text: "how's the weather looking"))
        await waitForCalls(h.provider, 1)
        try? await Task.sleep(for: .milliseconds(40))
        #expect(log.names().isEmpty)   // buffered, not executed
        let events = await collect(await h.runtime.commitTurn(text: "how's the weather looking"))
        #expect(log.names() == ["test.lookup"])
        #expect(events.outcome?.status == .answered)
        #expect(h.provider.callCount == 2)
    }

    @Test func samePrepareTwiceKeepsOneRequestAndCancelDropsIt() async throws {
        let h = try Harness.make([.events(text("one")), .events(text("two"))])
        #expect(await h.runtime.prepareTurn(text: "any fun facts about octopuses"))
        #expect(await h.runtime.prepareTurn(text: "Any fun facts about octopuses?"))
        await waitForCalls(h.provider, 1)
        try? await Task.sleep(for: .milliseconds(20))
        #expect(h.provider.callCount == 1)
        await h.runtime.cancelSpeculation()
        #expect(await h.runtime.hasSpeculation == false)
        let events = await collect(await h.runtime.commitTurn(text: "any fun facts about octopuses"))
        #expect(events.spoken == "two")   // fresh request after the cancel
    }

    @Test func disabledByConfiguration() async throws {
        let h = try Harness.make([.events(text("hi"))], configure: { $0.speculativeChat = false })
        #expect(await h.runtime.prepareTurn(text: "how are you") == false)
    }

    @Test func keyIgnoresCaseAndPunctuation() {
        #expect(AgentRuntime.speculationKey("Hey, how are you?") == AgentRuntime.speculationKey("hey how are you"))
        #expect(AgentRuntime.speculationKey("कैसे हो?") == AgentRuntime.speculationKey("कैसे हो"))
        #expect(AgentRuntime.speculationKey("how are you") != AgentRuntime.speculationKey("how are you doing"))
    }
}

/// C1: chat turns send the compact prompt and three tools; acting escalates to the full agent turn.
@Suite struct ChatSlimTests {
    @Test func chatTurnUsesCompactPromptAndThreeTools() async throws {
        let h = try Harness.make([.events(text("Doing great!"))])
        _ = await h.run("hey Omi, how are you?")
        let r = try #require(h.provider.captured.first)
        #expect(r.job == .chat)
        #expect(r.messages[0].text.contains("You are Omi"))
        #expect(!r.messages[0].text.contains("SAFETY"))   // the agent prompt's section header
        #expect(r.tools.map(\.name) == ["memory.search", "report_unsupported", "web.search", "tools.load"])
    }

    @Test func agentTurnKeepsFullPromptAndCoreTools() async throws {
        let h = try Harness.make([.events(text("Done."))])
        _ = await h.run("send Rahul the report")
        let r = try #require(h.provider.captured.first)
        #expect(r.job == .agent)
        #expect(r.messages[0].text.contains("SAFETY"))
        #expect(r.tools.contains { $0.name == "ask_user" })
    }

    @Test func toolsLoadEscalatesToAgent() async throws {
        let h = try Harness.make([
            .events(call(ControlTool.loadTools, #"{"pack":"spotify"}"#)), .events(text("Playing.")),
        ])
        _ = await h.run("I am bored, cheer me up")
        #expect(h.provider.callCount == 2)
        let first = h.provider.captured[0], second = h.provider.captured[1]
        #expect(first.job == .chat)
        #expect(second.job == .agent)
        #expect(second.messages[0].text.contains("SAFETY"))
        #expect(second.tools.contains { $0.name == "spotify.play" })
    }

    @Test func compactPromptAndToolsAreSmall() throws {
        let prompts = try AgentFixtures.prompts()
        let chat = try prompts.render(.systemChat, ["owner_name": "Abhigyan"])
        let full = try prompts.render(.system, ["owner_name": "Abhigyan"])
        let toolChars = ToolRegistry.standard().chatSpecs()
            .map { $0.name.count + $0.description.count + $0.schema.rendered(for: .gemini).serialized().count }.reduce(0, +)
        // ≈ 4 characters per token: prompt + tools well under the 900-token chat budget (Devanagari costs more per char).
        #expect((chat.count + toolChars) / 4 < 700)   // +web.search in 1.1
        #expect(chat.count * 2 < full.count)
        #expect(!chat.contains("\u{2014}") && !chat.contains("\u{2013}"))
    }

    @Test func compactContextDropsScreenDetails() {
        let input = ContextInput(
            systemPrompt: "S", ownerName: "A", live: LiveContext(frontmostApp: "Xcode", windowTitle: "Secret.swift", nowPlaying: "Lo-fi"),
            now: Date(), userText: "hi", compact: true)
        let built = ContextBuilder(budgets: .chat).build(input, masker: Masker(entities: []))
        let dynamic = built.messages.map(\.text).joined(separator: "\n")
        #expect(!dynamic.contains("Xcode") && !dynamic.contains("Secret.swift"))
        #expect(dynamic.contains("Lo-fi"))
    }
}
