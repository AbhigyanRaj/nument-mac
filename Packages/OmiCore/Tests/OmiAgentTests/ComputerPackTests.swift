import Foundation
import OmiComputer
import OmiLLM
import Testing

@testable import OmiAgent

@Suite struct ComputerPackTests {
    @Test func screenWordsPreselectTheComputerPack() {
        #expect(ToolRegistry.preselect(text: "fill the hackathon form on my screen").contains(.computer))
        #expect(ToolRegistry.preselect(text: "turn on do not disturb in system settings").contains(.computer))
        #expect(ToolRegistry.preselect(text: "post this in the slack channel").contains(.computer))
        #expect(!ToolRegistry.preselect(text: "how are you doing today").contains(.computer))
    }

    @Test func toolsAreRegisteredAndLoadable() {
        let reg = ToolRegistry.standard()
        #expect(reg.definition("computer.do")?.pack == .computer)
        #expect(reg.definition("screen.read")?.risk == .safe)
        #expect(CoreTools.loadablePacks.contains("computer"))
        #expect(reg.specs(for: [.computer]).contains { $0.name == "computer.do" })
    }

    @Test func resultsMapToToolResults() {
        #expect(ComputerPack.result(.init(status: .done, message: "Submitted.")).ok)
        let ask = ComputerPack.result(.init(status: .askOwner, message: "What's your roll number?"))
        #expect(!ask.ok && ask.summary.contains("roll number") && ask.summary.contains("call computer.do again"))
        let declined = ComputerPack.result(.init(status: .declined, message: "Okay, I didn't submit it."))
        #expect(declined.ok && declined.verification != .verified)
        #expect(!ComputerPack.result(.init(status: .blocked, message: "Type the password yourself.")).ok)
    }

    @Test func confirmationsUseTheTurnHandler() async {
        let seen = SeenPreviews()
        let ctx = ToolContext(services: ToolServices(), confirmations: ClosureConfirmationHandler { p in
            await seen.add(p)
            return .approved(edited: nil, by: .voice)
        })
        let confirm = ComputerPack.confirmer(ctx)
        let ok = await confirm(ComputerConfirmation(category: .submit, title: "Submit on Hackathon form", spoken: "Submit with these 2 answers?",
                                                    fields: [.init("Full name", "Aarav"), .init("Year", "Third year")], reason: "Submits"))
        #expect(ok)
        let p = await seen.all.first
        #expect(p?.tool == "computer.do" && p?.fields.count == 2 && p?.spokenPrompt == "Submit with these 2 answers?")
        let reject = ComputerPack.confirmer(ToolContext(services: ToolServices()))
        #expect(await reject(ComputerConfirmation(category: .send, title: "Send", spoken: "Send?", fields: [], reason: "")) == false)
    }
}

actor SeenPreviews {
    var all: [ActionPreview] = []
    func add(_ p: ActionPreview) { all.append(p) }
}
