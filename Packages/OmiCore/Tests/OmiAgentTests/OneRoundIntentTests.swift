import Foundation
import OmiLLM
import Testing

@testable import OmiAgent

@Suite struct OneRoundIntentTests {
    func done(_ tool: String, _ summary: String) -> AgentStep {
        AgentStep(id: UUID().uuidString, tool: tool, risk: .safe, status: .done, summary: summary, verification: "verified")
    }

    @Test(arguments: [
        ("open slack", "apps.open", "Opened Slack."),
        ("whatsapp kholo", "apps.open", "Opened WhatsApp."),
        ("play lahore on youtube", "youtube.play", "Playing “Lahore”."),
        ("arijit ke gaane laga do", "youtube.play", "Playing Arijit Singh."),
        ("search for mechanical keyboards", "web.open_or_search", "Searched Google."),
        ("volume 80", "system.set_volume", "Volume 80."),
    ])
    func endsWhenTheActionIsTheWholeRequest(_ say: String, _ tool: String, _ summary: String) {
        #expect(AgentRuntime.oneRoundLine(calls: [tool], steps: [done(tool, summary)], utterance: say) == summary)
    }

    @Test(arguments: [
        ("message Priya: sending the ML notes tonight", "apps.open", "Opened WhatsApp."),
        ("summarize this page", "apps.open", "Opened Google Chrome."),
        ("can you make it a bit louder, like 80", "apps.open", "Opened system.set_volume."),
        ("what's on my calendar", "apps.open", "Opened Calendar."),
        ("find my October invoice", "files.open", "Opened Invoice.pdf."),
        ("kesariya", "youtube.play", "Playing Kesariya."),
    ])
    func goesBackToTheModelWhenTheRequestWantsMore(_ say: String, _ tool: String, _ summary: String) {
        #expect(AgentRuntime.oneRoundLine(calls: [tool], steps: [done(tool, summary)], utterance: say) == nil)
    }

    @Test func openingAToolAsAnAppIsSentBack() async throws {
        let h = try Harness.make([
            .events(call("apps.open", #"{"app":"test.lookup"}"#)), .events(call("test.lookup", #"{"q":"x"}"#, id: "c2")),
            .events(text("Done.")),
        ])
        let events = await h.run("look up x")
        let first = try #require(h.provider.captured.dropFirst().first)
        #expect(toolResults(first).first?.contains("is a tool, not an app") == true)
        #expect(h.log.names() == ["test.lookup"])
        #expect(events.spoken == "Done.")
    }
}
