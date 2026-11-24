import Foundation
import Testing
@testable import OmiFoundation

@Suite struct OmiErrorTests {
    @Test func codesAreUniqueAndWellFormed() {
        let raw = OmiError.Code.allCases.map(\.rawValue)
        #expect(Set(raw).count == raw.count)
        let pattern = /^[A-Z]{2,4}-\d{3}$/
        for code in raw {
            #expect(code.wholeMatch(of: pattern) != nil, "bad code \(code)")
        }
    }

    @Test func appendixFCodesArePresent() {
        let required = [
            "AUD-001", "AUD-002", "WAK-001", "ASR-001", "ASR-002", "TTS-001", "LLM-001", "LLM-002", "LLM-003",
            "LLM-004", "LLM-005", "PRV-001", "TOOL-001", "TOOL-002", "TOOL-003", "WA-001", "CHR-001", "GGL-001",
            "GGL-002", "SH-001", "SH-002", "CC-001", "MEM-001", "DB-001", "BKP-001",
        ] + (1...9).map { "PERM-00\($0)" }
        for code in required {
            #expect(OmiError.Code(rawValue: code) != nil, "missing \(code)")
        }
    }

    @Test func everyCodeHasAPlainMessage() {
        for code in OmiError.Code.allCases {
            let message = code.userMessage()
            #expect(!message.isEmpty)
            #expect(!message.lowercased().contains("sorry"))
            #expect(!message.contains("{"), "unfilled placeholder in \(code.rawValue)")
            #expect(!message.contains("Something went wrong"))
        }
    }

    @Test func permissionCodesMapBothWays() {
        for kind in PermissionKind.allCases {
            #expect(kind.errorCode.permission == kind)
            #expect(kind.errorCode.rawValue.hasPrefix("PERM-"))
            #expect(kind.settingsURL.hasPrefix("x-apple.systempreferences:"))
        }
        #expect(OmiError.permission(.microphone).userMessage == "Turn on Microphone for Nument to hear you.")
        #expect(OmiError.permission(.automation, app: "Spotify").userMessage == "Turn on Automation for Nument to control Spotify.")
    }

    @Test func placeholdersAreFilled() {
        #expect(OmiError(.appNotAvailable, context: ["app": "WhatsApp"]).userMessage == "WhatsApp isn't open. Open it?")
        #expect(
            OmiError(.uiElementNotFound, context: ["app": "Notes", "thing": "the search box"]).userMessage
                == "I couldn't find the search box in Notes.")
        #expect(OmiError(.backupFailed, context: ["reason": "disk full"]).userMessage.contains("disk full"))
    }

    @Test func retryableAndSilentFlags() {
        #expect(OmiError(.llmRateLimited).isRetryable)
        #expect(OmiError(.llmTimeout).isRetryable)
        #expect(!OmiError(.llmAuthFailed).isRetryable)
        #expect(!OmiError(.shellRefused).isRetryable)
        #expect(OmiError(.voiceFailed).isSilent)
        #expect(OmiError(.memoryIndexRebuilding).isSilent)
        #expect(!OmiError(.micUnavailable).isSilent)
    }

    @Test func wrapMapsKnownErrorsAndHidesDetail() {
        #expect(OmiError.wrap(URLError(.notConnectedToInternet)).code == .offline)
        #expect(OmiError.wrap(URLError(.timedOut)).code == .llmTimeout)
        #expect(OmiError.wrap(OmiError(.shellRefused)).code == .shellRefused)
        struct Boom: Error {}
        let wrapped = OmiError.wrap(Boom())
        #expect(wrapped.code == .internalError)
        #expect(wrapped.underlying != nil)
        #expect(wrapped.description == "OmiError(INT-001)")
    }
}

@Suite struct BudgetTests {
    @Test func budgetsAreConsistent() {
        let names = Budgets.allLatency.map(\.name)
        #expect(Set(names).count == names.count)
        for budget in Budgets.allLatency {
            #expect(budget.p50 <= budget.p95, "\(budget.name)")
            #expect(budget.p50 > .zero)
        }
        for budget in Budgets.allResources {
            #expect(budget.target <= budget.limit)
        }
    }

    @Test func appendixIValues() {
        #expect(Budgets.tapToTing.p50 == .milliseconds(250) && Budgets.tapToTing.p95 == .milliseconds(350))
        #expect(Budgets.asrFinal.p95 == .milliseconds(800))
        #expect(Budgets.llmFirstToken.p95 == .milliseconds(1_500))
        #expect(Budgets.entityResolution.p50 == .milliseconds(15))
        #expect(Budgets.idleRAM.limit == 150)
        #expect(Budgets.activeRAM.target == 1_200)
    }

    @Test func stageMapping() {
        #expect(Budgets.budget(for: .tapToPanel) == Budgets.tapToTing)
        #expect(Budgets.budget(for: .tapToPanel, fasterSingleTap: true) == Budgets.tapToTingFast)
        #expect(PerfStage.asrFinal.budget == Budgets.asrFinal)
        #expect(PerfStage.toolCall("files.move").budget == nil)
        #expect(PerfStage.toolCall("files.move").name == "tool_call.files.move")
    }

    @Test func status() {
        let b = Budgets.recall
        #expect(b.status(p50: .milliseconds(50), p95: .milliseconds(100)) == .ok)
        #expect(b.status(p50: .milliseconds(90), p95: .milliseconds(100)) == .overTarget)
        #expect(b.status(p50: .milliseconds(50), p95: .milliseconds(200)) == .overLimit)
        #expect(Budgets.idleCPU.status(observed: 2.5) == .overTarget)
    }
}
