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
        ("open gmail", "apps.open", "Switched to your Gmail tab."),
        ("pause the video", "chrome.media", "Paused."),
        ("next song", "spotify.control", "Next track."),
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
        ("switch to my Gmail tab", "apps.open", "Opened Google Chrome."),
        ("open gmail", "apps.open", "Opened Google Chrome."),
        ("open chrome in my college profile", "apps.open", "Opened Google Chrome."),
        ("no, the other one, the lofi version", "chrome.media", "Paused."),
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

@Suite struct CodingGuardTests {
    @Test(arguments: ["Investigate and fix the login bug in the Omi project", "Use Codex to add tests to webterm",
                      "Ask Claude Code to list the TODO comments"])
    func codingGoals(_ goal: String) { #expect(AgentRuntime.looksLikeCoding(goal)) }

    @Test(arguments: ["Find every invoice PDF on the Desktop and move them into Invoices", "Open my GitHub and tell me the 7th commit"])
    func otherGoals(_ goal: String) { #expect(!AgentRuntime.looksLikeCoding(goal)) }
}

@Suite struct TaskStatusRuleTests {
    @Test(arguments: ["how's that background task going?", "what is the status of the task", "is the task done yet", "task status"])
    func statusPhrasesRunTaskStatus(_ text: String) {
        #expect(RulesFixtures.engine.match(text)?.tool == "task.status")
    }

    @Test func otherTalkIsNotTaskStatus() {
        #expect(RulesFixtures.engine.match("how's the weather going to be")?.tool != "task.status")
    }
}

@Suite struct AcknowledgementTests {
    @Test(arguments: ["ok cool", "Okay.", "theek hai", "got it, thanks", "haan"])
    func acknowledgements(_ text: String) { #expect(AgentRuntime.isAcknowledgement(text)) }

    @Test(arguments: ["ok send it to Papa", "yes tell Riya I agree", "cool, play lofi", "", "ok ok ok ok ok"])
    func requests(_ text: String) { #expect(!AgentRuntime.isAcknowledgement(text)) }
}

@Suite struct TurnShapeTests {
    @Test(arguments: ["how long do I have before my standup?", "can I fit an hour at the gym before lunch today?", "am I free tomorrow at 11?"])
    func quickQuestions(_ text: String) { #expect(AgentRuntime.isQuickQuestion(text)) }

    @Test(arguments: ["what's my next meeting? tell whoever's in it I'm late", "go through my unread emails and add reminders",
                      "check all my projects and tell me which have changes", "open my GitHub and tell me the 7th commit"])
    func notQuickQuestions(_ text: String) { #expect(!AgentRuntime.isQuickQuestion(text)) }

    @Test(arguments: ["in the background, check git status in all my projects", "check all my projects and tell me which have changes",
                      "go through my unread emails and add reminders for anything I need to do"])
    func longJobs(_ text: String) { #expect(AgentRuntime.isLongJob(text)) }

    @Test(arguments: ["summarize the flatmates group", "Flatmates group mein kya chal raha hai", "how long do I have before my standup?",
                      "do a long thing"])
    func notLongJobs(_ text: String) { #expect(!AgentRuntime.isLongJob(text)) }

    @Test func wrongCantsPointAtTheTool() {
        #expect(AgentRuntime.toolForUnsupported("make this more formal and email it to Prof Sharma") == "gmail.send")
        #expect(AgentRuntime.toolForUnsupported("and set another reminder to call him at 6 today") == "reminders.add")
        #expect(AgentRuntime.toolForUnsupported("set an alarm for 6") == nil)
        #expect(AgentRuntime.toolForUnsupported("delete that email") == nil)
        #expect(AgentRuntime.toolForUnsupported("send an SMS to Rahul") == nil)
        #expect(AgentRuntime.toolForUnsupported("remind me when Rahul replies") == nil)
    }
}
