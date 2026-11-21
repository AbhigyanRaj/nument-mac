import Testing
@testable import OmiUI

@MainActor
struct OnboardingModelTests {
    @Test func sixNumberedStepsBetweenWelcomeAndDone() {
        let m = OnboardingModel()
        #expect(m.eyebrow == "Welcome")
        #expect(m.progress == 1)   // Welcome shows the first segment, like the approved design
        m.step = .permissions
        #expect(m.eyebrow == "Step 3 of 6")
        #expect(m.progress == 3)
        m.step = .chrome
        #expect(m.eyebrow == "Step 6 of 6")
        m.step = .done
        #expect(m.eyebrow == "All set")
        #expect(m.progress == 6)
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
        #expect(m.step == .welcome)
        #expect(!closed)
        m.escape()
        #expect(closed)
        #expect(m.step == .welcome)
    }

    @Test func stepChangesReportDirection() {
        let m = OnboardingModel()
        var seen: [OnboardingModel.Step] = []
        m.onStep = { seen.append($0) }
        m.next()
        #expect(m.forward)
        m.back()
        #expect(!m.forward)
        #expect(seen == [.name, .welcome])
    }

    /// Omi's spoken lines stay short and friendly: at most 15 words, no dashes.
    @Test func narrationLinesAreShort() {
        let m = OnboardingModel()
        for name in ["", "Abhigyan"] {
            m.name = name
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
