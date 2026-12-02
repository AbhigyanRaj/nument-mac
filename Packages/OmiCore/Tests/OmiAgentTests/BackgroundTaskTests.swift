import Foundation
import OmiLLM
import Testing

@testable import OmiAgent

@Suite struct BackgroundTaskTests {
    @Test func longTaskRunsInTheBackgroundAndReportsItsAnswer() async throws {
        let worker = try Harness.make(
            [.events(call("test.lookup", #"{"q":"commits"}"#)), .events(text("The 7th commit is Fix mic."))],
            configure: { $0 = $0.backgroundWorker() })
        let runner = BackgroundTasks()
        await runner.setFactory { worker.runtime }
        var services = ToolServices(claudeCode: nil)
        services.backgroundTasks = runner
        let main = try Harness.make([.events(call("task.start", #"{"goal":"open my GitHub, open nument-mac and tell me the 7th commit"}"#))],
                                    services: services)

        let events = await main.run("open my github, open nument mac and tell me the 7th commit")
        #expect(events.spoken == "On it. I'll tell you when it's done.")
        #expect(main.provider.callCount == 1)

        var finished: BackgroundTasks.Info?
        for await update in runner.updates {
            if case .finished(let info) = update { finished = info; break }
        }
        #expect(finished?.status == .done)
        #expect(finished?.result == "The 7th commit is Fix mic.")
        #expect(worker.log.names() == ["test.lookup"])
        #expect(worker.provider.captured.first?.job == .hard)
        #expect(worker.provider.captured.first?.messages.last?.text.hasPrefix("Background task: open my GitHub") == true)
    }

    @Test func statusAndCancel() async throws {
        let worker = try Harness.make([.events(call("test.slow", #"{}"#)), .events(text("Done."))], configure: { $0 = $0.backgroundWorker() })
        let runner = BackgroundTasks()
        await runner.setFactory { worker.runtime }
        guard case .success(let info) = await runner.start(goal: "tidy my downloads", live: LiveContext()) else {
            Issue.record("didn't start")
            return
        }
        #expect(await runner.running.map(\.id) == [info.id])
        let stopped = await runner.cancel()
        #expect(stopped?.status == .cancelled)
        #expect(await runner.running.isEmpty)
    }

    @Test func workersCannotNestTasks() async throws {
        let h = try Harness.make([.events(call("task.start", #"{"goal":"x"}"#)), .events(text("ok"))])
        _ = await h.run("do a long thing")
        let second = try #require(h.provider.captured.last)
        #expect(toolResults(second).first?.contains("already working on this") == true)
    }
}
