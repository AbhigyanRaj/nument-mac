import Foundation
import OmiLLM
import OmiStore
import Testing

@testable import OmiAgent

@Suite struct FeedbackClassifierTests {
    @Test(arguments: [
        ("no, the other one", FeedbackSignal.correction), ("Nope", .correction), ("galat hai yaar", .correction),
        ("I said the second video", .correction), ("not this one, the blue one", .correction), ("dusra wala chalao", .correction),
        ("thanks!", .thanks), ("Thank you so much", .thanks), ("perfect", .thanks), ("shukriya", .thanks),
        ("try again", .retry), ("phir se try karo", .retry),
    ])
    func reads(_ text: String, _ expected: FeedbackSignal) {
        #expect(FeedbackClassifier.classify(text) == expected)
    }

    @Test(arguments: ["no worries", "no problem, open Gmail", "now open Gmail", "play another song", "what's the weather",
                      "nothing", "notes app kholo", "open the other folder later"])
    func ignoresOrdinaryFollowUps(_ text: String) {
        #expect(FeedbackClassifier.classify(text) == nil)
    }
}

@Suite struct WorkflowMemoryTests {
    @Test func keywordsDropFillerAndFoldNumbers() {
        #expect(IntentKeywords.of("Hey Omi, open my GitHub and tell me the 7th commit please") == ["#", "commit", "github", "open"])
        #expect(IntentKeywords.of("github kholo aur 5th commit batao") == IntentKeywords.of("github kholo, 7th commit batao"))
    }

    @Test func templateKeepsUsefulDoneStepsWithArgNames() {
        let steps: [(tool: String, argNames: [String], ok: Bool)] = [
            ("tools.load", ["pack"], true), ("github.repos", [], true), ("github.repos", [], true),
            ("web.search", ["q"], false), ("github.commits", ["repo", "count"], true),
        ]
        #expect(WorkflowMemory.template(steps) == ["github.repos", "github.commits(count, repo)"])
        // One useful step, or a run that ended on a failure, is not a recipe.
        #expect(WorkflowMemory.template([("github.repos", [], true)]) == nil)
        #expect(WorkflowMemory.template([("a.b", [], true), ("c.d", [], true), ("e.f", [], false)]) == nil)
    }

    @Test func savesReinforcesRecallsAndForgetsUnreliableOnes() async throws {
        let db = try OmiDatabase.inMemory()
        let memory = WorkflowMemory(LearningRepository(db))
        let id = try #require(await memory.remember(intent: "open my github and tell me the 7th commit", steps: ["github.repos", "github.commits(count, repo)"]))
        let again = await memory.remember(intent: "open my GitHub, tell me the 3rd commit", steps: ["github.repos", "github.commits(count, repo)"])
        #expect(again == id)
        let saved = try #require(try await memory.repository.workflows().first)
        #expect(saved.successes == 2 && saved.intent == "open my GitHub, tell me the 3rd commit")

        let found = await memory.recall("github pe 5th commit open karo")
        #expect(found.map(\.id) == [id])
        #expect(await memory.recall("play lofi on youtube").isEmpty)
        let text = WorkflowMemory.render(found)
        #expect(text.contains("github.repos → github.commits(count, repo) (worked 2×)"))

        for _ in 0..<3 { try await memory.repository.markFailure(workflowID: id) }
        #expect(await memory.recall("github pe 5th commit open karo").isEmpty)
    }

    @Test func backgroundBriefsLearnTheGoal() {
        #expect(AgentRuntime.learningIntent("Background task: open my github, 7th commit\nWork through every step") == "open my github, 7th commit")
        #expect(AgentRuntime.learningIntent("open notes") == "open notes")
    }
}

@Suite struct LearningLoopTests {
    static let open = ToolDefinition(
        name: "test.open", description: "Open a repo.", schema: .object([.init("repo", .string())]), risk: .safe, pack: .core
    ) { args, _ in .ok("Opened \(args.string("repo") ?? "").") }

    @Test func multiStepRunBecomesAWorkflowAndFeedbackScoresIt() async throws {
        let db = try OmiDatabase.inMemory()
        let stores = AgentStores(database: db)
        let h = try Harness.make(
            [
                .events(call("test.lookup", #"{"q":"repos"}"#)), .events(call("test.open", #"{"repo":"nument-mac"}"#, id: "c2")),
                .events(text("The 7th commit is Fix login.")),
                .events(text("Sorry, which one?")),
                .events(text("On it.")),
            ],
            tools: [Self.open], stores: stores)

        let first = await h.run("open my github and find the 7th commit")
        #expect(first.outcome?.status == .answered)
        let workflow = try #require(try await stores.learning.workflows().first)
        #expect(workflow.steps == ["test.lookup(q)", "test.open(repo)"])
        #expect(workflow.keywordList == ["#", "commit", "find", "github", "open"])

        _ = await h.run("no, the other one")
        let taskID = try #require(first.outcome?.taskID)
        #expect(try await stores.learning.feedback(taskID: taskID).map(\.signal) == [.correction])
        #expect(try await stores.learning.workflows().first?.failures == 1)

        _ = await h.run("open my github and find the 5th commit")
        let system = try #require(h.provider.captured.last).messages.map(\.text).joined(separator: "\n")
        #expect(system.contains("## What worked before"))
        #expect(system.contains("test.lookup(q) → test.open(repo)"))

        let export = try await stores.learning.exportTraces()
        let line = try #require(export.split(separator: "\n").first { $0.contains("find the 7th commit") })
        #expect(line.contains(#""feedback":["correction"]"#))
        #expect(line.contains(#""args":["repo"]"#) && !line.contains("nument-mac"))
    }

    @Test func learningOffRecordsNothing() async throws {
        let db = try OmiDatabase.inMemory()
        let stores = AgentStores(database: db)
        let h = try Harness.make(
            [.events(call("test.lookup", #"{"q":"repos"}"#)), .events(call("test.open", #"{"repo":"x"}"#, id: "c2")), .events(text("Done."))],
            tools: [Self.open], configure: { $0.learning = false }, stores: stores)
        _ = await h.run("open my github and find the 7th commit")
        #expect(try await stores.learning.workflows().isEmpty)
    }
}
