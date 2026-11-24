import Testing
@testable import OmiUI

@MainActor
struct OnboardingModelTests {
    @Test func sevenNumberedStepsBetweenSignInAndDone() {
        let m = OnboardingModel()
        #expect(m.step == .signIn)
        #expect(m.eyebrow == "Welcome to Nument")
        #expect(m.progress == 1)
        m.step = .consent
        #expect(m.eyebrow == "Step 1 of 7")
        m.step = .permissions
        #expect(m.eyebrow == "Step 4 of 7")
        #expect(m.progress == 4)
        m.step = .chrome
        #expect(m.eyebrow == "Step 7 of 7")
        m.step = .done
        #expect(m.eyebrow == "All set")
        #expect(m.progress == 7)
    }

    @Test func assistantNameFlowsIntoCopy() {
        let m = OnboardingModel()
        #expect(m.assistant == "Omi")
        #expect(m.enrollPhrases[0].hasPrefix("Hey Omi"))
        m.assistantName = "  Jarvis "
        #expect(m.assistant == "Jarvis")
        #expect(m.enrollPhrases[1] == "Jarvis, play some music.")
        #expect(m.line(for: .done).contains("Hey Jarvis"))
        m.assistantName = ""
        #expect(m.assistant == "Omi")
    }

    @Test func escapeGoesBackAndClosesOnTheFirstStep() {
        let m = OnboardingModel()
        var closed = false
        m.close = { closed = true }
        m.step = .language
        m.escape()
        #expect(m.step == .name)
        #expect(!m.forward)
        m.escape()
        #expect(m.step == .consent)
        #expect(!closed)
        m.escape()
        #expect(m.step == .signIn)
        m.escape()
        #expect(closed)
        #expect(m.step == .signIn)
        // After agreeing, Esc on the name step closes instead of going back to consent.
        closed = false
        m.consentAgreed = true
        m.step = .name
        m.escape()
        #expect(closed)
        #expect(m.step == .name)
    }

    @Test func stepChangesReportDirection() {
        let m = OnboardingModel()
        var seen: [OnboardingModel.Step] = []
        m.onStep = { seen.append($0) }
        m.next()
        #expect(m.forward)
        m.back()
        #expect(!m.forward)
        #expect(seen == [.consent, .signIn])
    }

    /// Omi's spoken lines stay short and friendly: at most 15 words, no dashes.
    @Test func narrationLinesAreShort() {
        let m = OnboardingModel()
        for (name, assistant) in [("", "Omi"), ("Abhigyan", "Jarvis")] {
            m.name = name
            m.assistantName = assistant
            for step in OnboardingModel.Step.allCases {
                let line = m.line(for: step)
                #expect(line.split(separator: " ").count <= 15, "\(step): \(line)")
                #expect(!line.contains("\u{2014}") && !line.contains("\u{2013}"), "\(step): \(line)")
            }
        }
    }

    @Test func requiredPermissionsExcludeScreenRecording() {
        let m = OnboardingModel()
        m.micAllowed = true; m.accessibilityAllowed = true
        #expect(!m.requiredPermissionsGranted)
        m.inputMonitoringAllowed = true
        #expect(m.requiredPermissionsGranted)
        #expect(!m.screenAllowed)
    }

    @Test func missingFontsFallBack() {
        #expect(!Paper.has("Definitely-Not-A-Font"))
        _ = Paper.ui(13, .medium)
        _ = Paper.title(26)
        _ = Paper.mono(11)
    }
}
