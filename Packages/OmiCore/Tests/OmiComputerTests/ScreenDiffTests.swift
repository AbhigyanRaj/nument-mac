import CoreGraphics
import Foundation
import OmiLLM
import Testing

@testable import OmiComputer

private func btn(_ id: String, _ label: String, x: Double, y: Double = 300, states: [String] = []) -> UIElement {
    UIElement(id: id, role: "button", label: label, states: states, frame: CGRect(x: x, y: y, width: 40, height: 40), order: y * 10_000 + x)
}

private func calc(display: String, clear: String = "All Clear", ids: [String] = ["a1", "a2", "a3", "a4"]) -> Observation {
    Observation(layer: .ax, app: "Calculator", pid: 42, windowTitle: "Calculator",
                windowFrame: CGRect(x: 0, y: 0, width: 230, height: 400),
                elements: [btn(ids[0], clear, x: 10), btn(ids[1], "1", x: 60), btn(ids[2], "2", x: 110), btn(ids[3], "Add", x: 160)],
                texts: [ScreenText(display, order: 1)])
}

@Suite struct ElementMatcherTests {
    @Test func keepsIdsWhenPositionalIdsShift() {
        let prev = calc(display: "0").elements
        // The fresh snapshot lists the same buttons with shifted positional ids plus one new element in front.
        var fresh = [UIElement(id: "a1", role: "textbox", label: "Memo", frame: CGRect(x: 10, y: 50, width: 200, height: 20))]
        fresh += calc(display: "0", ids: ["a2", "a3", "a4", "a5"]).elements
        let (els, renames) = ElementMatcher.reconcile(fresh, previous: prev)
        #expect(els.map(\.label) == ["Memo", "All Clear", "1", "2", "Add"])
        #expect(els.map(\.id) == ["a5", "a1", "a2", "a3", "a4"])
        #expect(renames["a2"] == "a1" && renames["a1"] == "a5")
        #expect(Set(els.map(\.id)).count == els.count)
    }

    @Test func relabeledButtonKeepsItsIdByFrame() {
        let (els, _) = ElementMatcher.reconcile(calc(display: "1", clear: "Clear").elements, previous: calc(display: "0").elements)
        #expect(els[0].id == "a1" && els[0].label == "Clear")
    }

    @Test func movedElementMatchesByLabel() {
        var moved = calc(display: "0").elements
        moved[3].frame = CGRect(x: 160, y: 360, width: 40, height: 40)
        let (els, renames) = ElementMatcher.reconcile(moved, previous: calc(display: "0").elements)
        #expect(els[3].id == "a4")
        #expect(renames.isEmpty)
    }
}

@Suite struct ScreenDiffTests {
    @Test func reportsChangedAddedRemovedAndTexts() {
        let old = calc(display: "0")
        var new = calc(display: "12", clear: "Clear")
        new.elements.removeLast()
        new.elements.append(btn("a9", "Equals", x: 210))
        let d = ScreenDiff.between(old, new)
        #expect(!d.windowChanged)
        #expect(d.changed.map(\.after.id) == ["a1"])
        #expect(d.added.map(\.id) == ["a9"])
        #expect(d.removed.map(\.id) == ["a4"])
        #expect(d.textsAdded == ["12"] && d.textsRemoved == ["0"])
        let text = d.render(header: new)
        #expect(text.contains("window \"Calculator\""))
        #expect(text.contains("~ a1 button \"Clear\"") && text.contains("was label \"All Clear\""))
        #expect(text.contains("+ a9 button \"Equals\"") && text.contains("- a4 button \"Add\""))
        #expect(text.contains("+ text \"12\""))
        // Unchanged buttons are not repeated.
        #expect(!text.contains("\"2\""))
    }

    @Test func focusOnlyMattersForFields() {
        let old = calc(display: "0")
        var new = old
        new.elements[1].states = ["focused"]
        #expect(ScreenDiff.between(old, new).isEmpty)
        #expect(ScreenDiff.between(old, new).render(header: new).contains("No visible change"))
    }

    @Test func windowChangeOrBigChangeIsNotWorthADiff() {
        let old = calc(display: "0")
        var other = old
        other.windowTitle = "Calculator Help"
        #expect(!ScreenDiff.between(old, other).worthSending)
        #expect(ScreenDiff.between(old, calc(display: "7")).worthSending)
    }

    @Test func conversationSendsDiffAfterFirstFullTurn() {
        var convo = Planner.Conversation()
        let first = calc(display: "0")
        let (m1, diff1) = Planner.nextTurn(task: "12+7", facts: "", history: [], observation: first, note: nil, conversation: &convo)
        #expect(!diff1)
        #expect(m1.count == 2 && m1[1].text.contains("Current screen"))
        // No reply recorded yet: the next turn can't be a diff.
        var probe = convo
        #expect(!Planner.nextTurn(task: "12+7", facts: "", history: [], observation: first, note: nil, conversation: &probe).isDiff)

        convo.recordReply("{\"status\":\"continue\",\"actions\":[]}")
        let history = [Planner.HistoryLine(ok: true, text: "click a2 (button \"1\")")]
        let (m2, diff2) = Planner.nextTurn(task: "12+7", facts: "", history: history, observation: calc(display: "1"), note: nil,
                                           conversation: &convo)
        #expect(diff2)
        #expect(m2.map(\.role) == [.system, .user, .assistant, .user])
        #expect(m2[3].text.contains("+ text \"1\"") && m2[3].text.contains("✓ click a2"))
        #expect(!m2[3].text.contains("Task:"))
    }

    @Test func visionTurnsAreNeverDiffs() {
        var convo = Planner.Conversation()
        let obs = Observation(layer: .vision, app: "Figma")
        _ = Planner.nextTurn(task: "t", facts: "", history: [], observation: obs, note: nil, conversation: &convo)
        #expect(convo.turns.isEmpty && convo.seen == nil)
    }
}

@Suite struct BatchGuardTests {
    let plan = calc(display: "0")

    @Test func proceedsWhenTargetIsStillThere() {
        let now = calc(display: "1", clear: "Clear")
        let a = ComputerAction(op: .click, id: "a3")
        #expect(BatchGuard.check(a, planned: plan.element("a3"), planObs: plan, now: now) == .proceed(a, now.element("a3")))
    }

    @Test func followsTheControlWhenItsIdMoved() {
        let now = calc(display: "1", ids: ["a1", "a7", "a8", "a9"])
        let verdict = BatchGuard.check(ComputerAction(op: .click, id: "a2"), planned: plan.element("a2"), planObs: plan, now: now)
        guard case .proceed(let a, let el) = verdict else { Issue.record("expected proceed"); return }
        #expect(a.id == "a7" && el?.label == "1")
    }

    @Test func stopsWhenTargetGoneOrRelabeled() {
        var now = calc(display: "1")
        now.elements[2].label = "Delete"
        let v = BatchGuard.check(ComputerAction(op: .click, id: "a3"), planned: plan.element("a3"), planObs: plan, now: now)
        guard case .stop(let why) = v else { Issue.record("expected stop"); return }
        #expect(why.contains("no longer on screen"))
    }

    @Test func stopsWhenWindowOrAppChanges() {
        var now = calc(display: "0")
        now.windowTitle = "Save As"
        #expect(BatchGuard.check(ComputerAction(op: .click, id: "a2"), planned: plan.element("a2"), planObs: plan, now: now)
            == .stop("the window changed to \"Save As\""))
        var other = calc(display: "0")
        other.app = "Notes"
        if case .proceed = BatchGuard.check(ComputerAction(op: .key, keys: "enter"), planned: nil, planObs: plan, now: other) {
            Issue.record("another app in front must stop the batch")
        }
    }

    @Test func stopsWhenTargetBecameDisabled() {
        var now = calc(display: "0")
        now.elements[1].states = ["disabled"]
        if case .proceed = BatchGuard.check(ComputerAction(op: .click, id: "a2"), planned: plan.element("a2"), planObs: plan, now: now) {
            Issue.record("disabled target must stop the batch")
        }
    }

    @Test func idlessActionsOnlyNeedTheSameWindow() {
        let a = ComputerAction(op: .key, keys: "enter")
        #expect(BatchGuard.check(a, planned: nil, planObs: plan, now: calc(display: "3")) == .proceed(a, nil))
    }

    @Test func hardStopsDropTheRest() {
        #expect(BatchGuard.hardStop(ComputerAction(op: .openApp, name: "Notes")))
        #expect(BatchGuard.hardStop(ComputerAction(op: .clickPoint, x: 1, y: 1)))
        #expect(!BatchGuard.hardStop(ComputerAction(op: .click, id: "a1")))
        #expect(BatchGuard.needsRecheck(ComputerAction(op: .click, id: "a1"), plan.element("a1")))
    }
}

@Suite struct VerifierTests {
    @Test func readsCalculatorDisplayText() {
        let obs = calc(display: "\u{200E}19")
        let v = Verifier.check(PlanExpectation(text: "19"), in: obs)
        #expect(v.ok && v.observed == "\u{200E}19")
        #expect(!Verifier.check(PlanExpectation(text: "1"), in: obs).ok)   // numbers match whole
        #expect(Verifier.check(PlanExpectation(text: "1,234"), in: calc(display: "1234")).ok)
    }

    @Test func elementValueAndOCRFallback() {
        var obs = calc(display: "0")
        obs.elements.append(UIElement(id: "a5", role: "textbox", label: "To", value: "aarav@x.com"))
        #expect(Verifier.check(PlanExpectation(id: "a5", text: "aarav"), in: obs).ok)
        let miss = Verifier.check(PlanExpectation(id: "a5", text: "meera"), in: obs)
        #expect(!miss.ok && miss.observed == "aarav@x.com")
        #expect(Verifier.check(PlanExpectation(text: "42"), in: obs, ocr: ["Result 42"]).ok)
    }

    @Test func doneMessageAddsTheRealValueOnce() {
        let v = VerificationResult(ok: true, observed: "\u{200E}19", source: "screen")
        #expect(Verifier.doneMessage("Calculated 12 + 7.", verified: v) == "Calculated 12 + 7. The screen shows 19.")
        #expect(Verifier.doneMessage("The answer is 19.", verified: v) == "The answer is 19.")
        #expect(Verifier.doneMessage("", verified: nil) == "Done.")
    }

    @Test func plannerParsesExpectation() throws {
        let p = try Planner.parse("{\"status\":\"done\",\"actions\":[{\"op\":\"click\",\"id\":\"a2\"}],\"expect\":{\"id\":null,\"text\":19}}")
        #expect(p.expect == PlanExpectation(id: nil, text: "19"))
        #expect(try Planner.parse("{\"status\":\"continue\",\"expect\":null}").expect == nil)
        #expect(Planner.schema.rendered(for: .openAIStrict).serialized().contains("expect"))
    }

    @Test func thinAXIgnoresWindowControls() {
        let lights = ["close", "minimize", "zoom", "full screen"].enumerated().map {
            btn("a\($0.offset + 1)", $0.element, x: Double($0.offset) * 20, y: 5, states: ["window-control"])
        }
        var obs = Observation(layer: .ax, app: "Canvas", windowFrame: CGRect(x: 0, y: 0, width: 1200, height: 800), elements: lights)
        #expect(obs.isThinAX)
        obs.elements += calc(display: "0").elements
        obs.texts = [ScreenText("a"), ScreenText("b")]
        #expect(!obs.isThinAX)
    }
}
