import CoreGraphics
import Foundation
import OmiFoundation
import OmiLLM
import Testing

@testable import OmiComputer

@Suite struct PlannerParsingTests {
    @Test func parsesFencedBatchAndDropsUnknownOps() throws {
        let text = """
        ```json
        {"progress":"Filling question 3 of 10","status":"continue","message":"",
         "actions":[{"op":"type","id":"e12","text":"Aarav Mehta"},{"op":"teleport","id":"e1"},
                    {"op":"check","id":"e20","checked":"true"},{"op":"select","id":"e30","option":"M"},
                    {"op":"click_point","x":"512","y":300}]}
        ```
        """
        let p = try Planner.parse(text)
        #expect(p.progress == "Filling question 3 of 10")
        #expect(p.status == .continue)
        #expect(p.actions.map(\.op) == [.type, .check, .select, .clickPoint])
        #expect(p.actions[1].checked == true)
        #expect(p.actions[3].x == 512 && p.actions[3].y == 300)
    }

    @Test func toleratesProseAndMissingFields() throws {
        let p = try Planner.parse("Sure! {\"status\":\"ask_owner\",\"message\":\"What's your roll number?\"} hope that helps")
        #expect(p.status == .askOwner)
        #expect(p.actions.isEmpty)
        #expect(throws: PlannerError.self) { try Planner.parse("no json here") }
    }

    @Test func unknownStatusFallsBackToContinue() throws {
        #expect(try Planner.parse("{\"status\":\"thinking\",\"actions\":[]}").status == .continue)
    }

    @Test func validateFlagsIdsNotOnScreen() {
        let obs = Observation(layer: .dom, app: "Chrome", elements: [UIElement(id: "e1", role: "textbox", label: "Name")])
        let (valid, problems) = Planner.validate([
            ComputerAction(op: .type, id: "e1", text: "A"), ComputerAction(op: .click, id: "e9"),
            ComputerAction(op: .select, id: "e1"), ComputerAction(op: .key, keys: "cmd+l"), ComputerAction(op: .clickPoint, x: 3),
        ], against: obs)
        #expect(valid.map(\.op) == [.type, .key])
        #expect(problems.count == 3)
    }

    @Test func schemaRendersForBothProviders() {
        let gemini = Planner.schema.rendered(for: .gemini).serialized()
        let strict = Planner.schema.rendered(for: .openAIStrict).serialized()
        #expect(gemini.contains("click_point") && gemini.contains("ask_owner"))
        #expect(strict.contains("\"additionalProperties\":false"))
    }

    @Test func visionMessagesCarryTheScreenshot() {
        let shot = Screenshot(data: Data([0xFF, 0xD8, 0xFF, 0xE0]), mimeType: "image/jpeg", pixelSize: CGSize(width: 10, height: 10), frame: .zero)
        let obs = Observation(layer: .vision, app: "Figma", screenshot: shot)
        let msgs = Planner.messages(task: "t", facts: "- Name: A", history: [.init(ok: true, text: "click m1")], observation: obs)
        #expect(msgs[0].text.contains("Screenshot mode"))
        #expect(msgs[1].parts.contains { if case .image = $0 { return true } else { return false } })
        #expect(msgs[1].text.contains("✓ click m1") && msgs[1].text.contains("Owner's facts"))
        #expect(ImageMime.sniff(shot.data) == "image/jpeg")
    }
}

@Suite struct RiskClassifierTests {
    func el(_ role: String, _ label: String, context: String? = nil, secure: Bool = false) -> UIElement {
        UIElement(id: "e1", role: role, label: label, context: context, secure: secure)
    }

    @Test func finalButtonsNeedConfirmation() {
        let click = ComputerAction(op: .click, id: "e1")
        #expect(RiskClassifier.classify(click, target: el("button", "Submit"), app: "Google Chrome") == .confirm(.submit, reason: "Submits"))
        #expect(RiskClassifier.classify(click, target: el("button", "Send"), app: "Slack").needsConfirmation)
        #expect(RiskClassifier.classify(click, target: el("button", "Confirm booking"), app: "Chrome") == .confirm(.pay, reason: "Pays, books or buys something"))
        #expect(RiskClassifier.classify(click, target: el("button", "Place order"), app: "Chrome").needsConfirmation)
        #expect(RiskClassifier.classify(click, target: el("link", "Clear form"), app: "Chrome") == .confirm(.delete, reason: "Deletes or removes something"))
        #expect(RiskClassifier.classify(click, target: el("button", "Post"), app: "Chrome") == .confirm(.post, reason: "Posts publicly"))
    }

    @Test func ordinaryActionsRunOnTheirOwn() {
        #expect(RiskClassifier.classify(ComputerAction(op: .click, id: "e1"), target: el("button", "Next"), app: "Chrome") == .autonomous)
        #expect(RiskClassifier.classify(ComputerAction(op: .click, id: "e1"), target: el("radio", "Send me updates"), app: "Chrome") == .autonomous)
        #expect(RiskClassifier.classify(ComputerAction(op: .check, id: "e1", checked: true), target: el("checkbox", "Music"), app: "Chrome") == .autonomous)
        #expect(RiskClassifier.classify(ComputerAction(op: .type, id: "e1", text: "Aarav"), target: el("textbox", "Full name"), app: "Chrome") == .autonomous)
        #expect(RiskClassifier.classify(ComputerAction(op: .scroll, direction: "down"), target: nil, app: "Chrome") == .autonomous)
        #expect(RiskClassifier.classify(ComputerAction(op: .openApp, name: "Spotify"), target: nil, app: "Finder") == .autonomous)
    }

    @Test func secretsAreNeverTyped() {
        let type = ComputerAction(op: .type, id: "e1", text: "hunter2")
        if case .refuse = RiskClassifier.classify(type, target: el("textbox", "Password", secure: true), app: "Chrome") {} else { Issue.record("secure field") }
        if case .refuse = RiskClassifier.classify(type, target: el("textbox", "One-time code (from SMS)"), app: "Chrome") {} else { Issue.record("otp label") }
        if case .refuse = RiskClassifier.classify(type, target: el("textbox", "CVV"), app: "Chrome") {} else { Issue.record("cvv") }
        let card = ComputerAction(op: .type, id: "e1", text: "4111 1111 1111 1111")
        if case .refuse = RiskClassifier.classify(card, target: el("textbox", "Notes"), app: "Chrome") {} else { Issue.record("card number") }
        #expect(RiskClassifier.looksLikeCardNumber("4111-1111-1111-1111"))
        #expect(!RiskClassifier.looksLikeCardNumber("4111 1111 1111 1112"))
        #expect(!RiskClassifier.looksLikeCardNumber("Call me at 9876543210"))
    }

    @Test func returnSendsInMessagingApps() {
        let type = ComputerAction(op: .type, id: "a3", text: "on my way", enter: true)
        #expect(RiskClassifier.classify(type, target: el("textarea", "Message #general"), app: "Slack") == .confirm(.send, reason: "Pressing Return sends the message"))
        #expect(RiskClassifier.classify(ComputerAction(op: .key, keys: "enter"), target: nil, app: "WhatsApp").needsConfirmation)
        #expect(RiskClassifier.classify(ComputerAction(op: .type, id: "a1", text: "ls -la", enter: true), target: nil, app: "Terminal") == .autonomous)
        #expect(RiskClassifier.classify(ComputerAction(op: .type, id: "a1", text: "rm -rf build", enter: true), target: nil, app: "Terminal").needsConfirmation)
    }

    @Test func securitySettingsAsk() {
        let toggle = ComputerAction(op: .check, id: "a1", checked: false)
        #expect(RiskClassifier.classify(toggle, target: el("switch", "FileVault"), app: "System Settings") == .confirm(.security, reason: "Changes a security setting"))
        #expect(RiskClassifier.classify(toggle, target: el("switch", "Dark mode"), app: "System Settings") == .autonomous)
        #expect(RiskClassifier.classify(ComputerAction(op: .key, keys: "cmd+delete"), target: nil, app: "Finder").needsConfirmation)
    }

    @Test func computerUseHintsCount() {
        let click = ComputerAction(op: .clickPoint, x: 500, y: 900)
        #expect(RiskClassifier.classify(click, target: nil, app: "Figma", hint: "Click the Publish button").needsConfirmation)
        #expect(RiskClassifier.classify(click, target: nil, app: "Figma", hint: "Click the layers panel") == .autonomous)
    }
}

@Suite struct GeometryTests {
    @Test func viewportOriginSkipsBrowserChrome() {
        let vp = Geometry.Viewport(screenX: 80, screenY: 60, outerWidth: 1280, outerHeight: 860, innerWidth: 1280, innerHeight: 774)
        #expect(vp.origin == CGPoint(x: 80, y: 146))
        #expect(Geometry.screenRect(client: CGRect(x: 10, y: 20, width: 100, height: 30), viewport: vp) == CGRect(x: 90, y: 166, width: 100, height: 30))
    }

    @Test func normalizedPointsMapIntoTheWindowAndClamp() {
        let frame = CGRect(x: 100, y: 50, width: 1000, height: 500)
        #expect(Geometry.screenPoint(normalizedX: 500, y: 500, in: frame) == CGPoint(x: 600, y: 300))
        #expect(Geometry.screenPoint(normalizedX: 0, y: 0, in: frame) == CGPoint(x: 100, y: 50))
        let edge = Geometry.screenPoint(normalizedX: 1200, y: -5, in: frame)
        #expect(edge.x < frame.maxX && edge.y == 50)
        let back = Geometry.normalized(CGPoint(x: 600, y: 300), in: frame)
        #expect(abs(back.x - 500) < 0.001 && abs(back.y - 500) < 0.001)
    }

    @Test func pixelRectsScaleWithTheScreenshot() {
        let win = CGRect(x: 100, y: 100, width: 1440, height: 900)
        let px = Geometry.pixelRect(screen: CGRect(x: 200, y: 190, width: 144, height: 45), windowFrame: win, pixelSize: CGSize(width: 1280, height: 800))
        #expect(abs(px.minX - 88.888) < 0.01 && abs(px.minY - 80) < 0.01 && abs(px.width - 128) < 0.01 && abs(px.height - 40) < 0.01)
        let p = Geometry.screenPoint(pixel: CGPoint(x: 640, y: 400), windowFrame: win, pixelSize: CGSize(width: 1280, height: 800))
        #expect(p == CGPoint(x: 820, y: 550))
        #expect(Geometry.fit(CGSize(width: 2880, height: 1800), maxSide: 1280) == CGSize(width: 1280, height: 800))
        #expect(Geometry.fit(CGSize(width: 800, height: 600), maxSide: 1280) == CGSize(width: 800, height: 600))
    }
}

@Suite struct SetOfMarksTests {
    @Test func marksOnlyVisibleInteractiveElements() {
        let win = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let els = [
            UIElement(id: "e1", role: "button", label: "Submit", frame: CGRect(x: 100, y: 700, width: 80, height: 30), order: 2),
            UIElement(id: "e2", role: "textbox", label: "Name", frame: CGRect(x: 100, y: 100, width: 300, height: 30), order: 1),
            UIElement(id: "e3", role: "button", label: "Below", frame: CGRect(x: 100, y: 900, width: 80, height: 30), order: 3),
            UIElement(id: "e4", role: "text", label: "Hello", frame: CGRect(x: 10, y: 10, width: 80, height: 30), order: 0),
            UIElement(id: "e5", role: "button", label: "Tiny", frame: CGRect(x: 10, y: 10, width: 2, height: 2), order: 0),
        ]
        let marks = SetOfMarks.marks(for: els, windowFrame: win, pixelSize: CGSize(width: 500, height: 400))
        #expect(marks.map(\.id) == ["m1", "m2"])
        #expect(marks.map(\.element.id) == ["e2", "e1"])
        #expect(marks[0].pixelRect == CGRect(x: 50, y: 50, width: 150, height: 15))
    }

    @Test func drawingKeepsTheImageSize() throws {
        let ctx = try #require(CGContext(data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let img = try #require(ctx.makeImage())
        let mark = SetOfMarks.Mark(id: "m1", element: UIElement(id: "e1", role: "button", label: "OK"), pixelRect: CGRect(x: 20, y: 20, width: 40, height: 20))
        let out = try #require(SetOfMarks.draw(img, marks: [mark], grid: true))
        #expect(out.width == 200 && out.height == 100)
        #expect(ScreenCapture.jpeg(out).map { ImageMime.sniff($0) } == "image/jpeg")
    }
}

@Suite struct CUAParserTests {
    @Test func mapsBothVocabularies() {
        #expect(CUAParser.action(name: "click_at", args: ["x": 120, "y": 340]) == .click(x: 120, y: 340, count: 1, right: false))
        #expect(CUAParser.action(name: "double_click", args: ["x": 1, "y": 2]) == .click(x: 1, y: 2, count: 2, right: false))
        #expect(CUAParser.action(name: "type_text_at", args: ["x": 5, "y": 6, "text": "hi"]) == .type(text: "hi", x: 5, y: 6, enter: true, clear: true))
        #expect(CUAParser.action(name: "type", args: ["text": "hi"]) == .type(text: "hi", x: nil, y: nil, enter: false, clear: false))
        #expect(CUAParser.action(name: "key_combination", args: ["keys": "Control+A"]) == .key("cmd+a"))
        #expect(CUAParser.action(name: "hotkey", args: ["keys": ["Control", "Shift", "T"]]) == .key("cmd+shift+t"))
        #expect(CUAParser.action(name: "press_key", args: ["key": "Enter"]) == .key("enter"))
        #expect(CUAParser.action(name: "press_key", args: ["key": "ArrowDown"]) == .key("down"))
        #expect(CUAParser.action(name: "scroll_document", args: ["direction": "down"]) == .scroll(x: nil, y: nil, direction: "down", pixels: 600))
        #expect(CUAParser.action(name: "drag_and_drop", args: ["x": 1, "y": 2, "destination_x": 3, "destination_y": 4]) == .drag(fromX: 1, fromY: 2, toX: 3, toY: 4))
        #expect(CUAParser.action(name: "drag_and_drop", args: ["start_x": 1, "start_y": 2, "end_x": 3, "end_y": 4]) == .drag(fromX: 1, fromY: 2, toX: 3, toY: 4))
        #expect(CUAParser.action(name: "navigate", args: ["url": "https://x.com"]) == .navigate("https://x.com"))
        #expect(CUAParser.action(name: "fly", args: [:]) == .unsupported("fly"))
    }

    @Test func readsCallsWithSafetyDecisions() throws {
        let content = try JSONValue.parse("""
        {"role":"model","parts":[{"text":"ok"},{"functionCall":{"name":"click","id":"c1","args":{"x":60,"y":100,"intent":"Click Submit",
         "safety_decision":{"decision":"require_confirmation","explanation":"Submits a form"}}},"thoughtSignature":"sig"}]}
        """)
        let calls = CUAParser.calls(in: content)
        #expect(calls.count == 1)
        #expect(calls[0].id == "c1" && calls[0].needsConfirmation && calls[0].intent == "Click Submit")
        #expect(CUAParser.text(in: content) == "ok")
    }

    @Test func sessionKeepsOnlyRecentScreenshots() {
        let shot = Screenshot(data: Data([1, 2, 3]), mimeType: "image/png", pixelSize: CGSize(width: 1, height: 1), frame: .zero)
        var s = CUASession(model: ModelIDForTests.flash, task: "t", facts: "", browser: false, keepScreenshots: 2)
        s.start(task: "t", screenshot: shot)
        let call = CUACall(id: "1", name: "click", action: .click(x: 1, y: 1, count: 1, right: false), intent: nil, needsConfirmation: false, safetyExplanation: nil)
        for _ in 0..<3 {
            s.appendModel(["role": "model", "parts": [["functionCall": ["name": "click", "args": [:]]]]])
            s.appendResults([(call, nil, false)], url: nil, screenshot: shot)
        }
        let body = s.body().serialized()
        #expect(body.components(separatedBy: "\"data\":\"AQID\"").count - 1 == 2)
        #expect(body.contains("excludedPredefinedFunctions"))
        #expect(body.contains("\"environment\":\"ENVIRONMENT_BROWSER\""))
    }
}

enum ModelIDForTests {
    static var flash: ModelID { ModelID("gemini-3.5-flash") }
}

@Suite struct SkillCacheTests {
    @Test func replaysSameIntentOnSameHostOnly() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("skills-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let cache = SkillCache(url: url)
        let name = UIElement(id: "e1", role: "textbox", label: "Full name", context: nil)
        let steps = [SkillStep(ComputerAction(op: .type, id: "e1", text: "Aarav Mehta"), target: name),
                     SkillStep(ComputerAction(op: .click, id: "e9"), target: UIElement(id: "e9", role: "button", label: "Submit"))]
        cache.record(Skill(app: "Google Chrome", host: "docs.google.com", task: "Fill the hackathon form and submit it", steps: steps))
        #expect(cache.lookup(app: "Google Chrome", host: "docs.google.com", task: "fill the hackathon form and submit it please") != nil)
        #expect(cache.lookup(app: "Google Chrome", host: "forms.office.com", task: "Fill the hackathon form and submit it") == nil)
        #expect(cache.lookup(app: "Google Chrome", host: "docs.google.com", task: "Send the report to Priya") == nil)
        // Persisted and reloaded.
        #expect(SkillCache(url: url).all.count == 1)
        // Three failures retire a skill.
        let s = try #require(cache.all.first)
        for _ in 0..<3 { cache.markFailure(s) }
        #expect(cache.lookup(app: "Google Chrome", host: "docs.google.com", task: "Fill the hackathon form and submit it") == nil)
    }

    @Test func taskSpecificTextOnlyReplaysForTheSameTask() {
        let cache = SkillCache(url: nil)
        let box = UIElement(id: "a1", role: "textarea", label: "Message #general")
        cache.record(Skill(app: "Slack", host: nil, task: "post hello team in general",
                           steps: [SkillStep(ComputerAction(op: .type, id: "a1", text: "hello team", enter: true), target: box)]))
        #expect(cache.lookup(app: "Slack", host: nil, task: "post hello team in general") != nil)
        #expect(cache.lookup(app: "Slack", host: nil, task: "post hello team in general now", threshold: 0.7) == nil)
    }

    @Test func coordinateStepsAreNotCached() {
        let cache = SkillCache(url: nil)
        cache.record(Skill(app: "Figma", host: nil, task: "x", steps: [SkillStep(ComputerAction(op: .clickPoint, x: 1, y: 2), target: nil)]))
        #expect(cache.all.isEmpty)
    }

    @Test func descriptorsResolveByRoleLabelAndContext() {
        let els = [
            UIElement(id: "e1", role: "radio", label: "Yes", context: "Attending?"),
            UIElement(id: "e2", role: "radio", label: "Yes", context: "Need a laptop?"),
            UIElement(id: "e3", role: "textbox", label: "Full name *"),
        ]
        #expect(TargetDescriptor(role: "radio", label: "Yes", context: "Need a laptop?").resolve(in: els)?.id == "e2")
        #expect(TargetDescriptor(role: "textbox", label: "full name").resolve(in: els)?.id == "e3")
        #expect(TargetDescriptor(role: "radio", label: "Yes", context: "Other").resolve(in: els) == nil)
        #expect(TargetDescriptor(role: "button", label: "Yes").resolve(in: els) == nil)
    }
}

@Suite struct ObservationTests {
    @Test func rendersGroupsSecretsAndOffscreen() {
        var obs = Observation(layer: .dom, app: "Google Chrome", windowTitle: "Form", url: "https://docs.google.com/forms/x", elements: [
            UIElement(id: "e1", role: "textbox", label: "Full name", required: true, order: 10),
            UIElement(id: "e2", role: "radio", label: "Third year", context: "Year of study", states: ["checked"], required: true, order: 20),
            UIElement(id: "e3", role: "radio", label: "Fourth year", context: "Year of study", required: true, order: 21),
            UIElement(id: "e4", role: "textbox", label: "Password", secure: true, order: 30),
            UIElement(id: "e5", role: "combobox", label: "Size", value: "Choose", options: ["S", "M"], inViewport: false, order: 40),
        ], texts: [ScreenText("Year of study", heading: true, order: 19), ScreenText("This is a required question", alert: true, order: 22)])
        obs.scroll = (0, 3000, 800)
        let r = obs.render()
        #expect(r.contains("e1 textbox \"Full name\" = \"\" *required"))
        #expect(r.contains("## Year of study *required"))
        #expect(r.contains("  e2 radio \"Third year\" (checked)"))
        #expect(r.contains("[SECRET: never type]"))
        #expect(r.contains("options: S | M") && r.contains("(offscreen)"))
        #expect(r.contains("! This is a required question"))
        #expect(!r.contains("# Year of study\n"))
        #expect(r.contains("more below"))
    }

    @Test func domSnapshotMapsToScreenFrames() throws {
        let json = """
        {"title":"T","url":"file:///f.html","viewport":{"screenX":80,"screenY":60,"outerWidth":1280,"outerHeight":860,"innerWidth":1280,
         "innerHeight":774,"dpr":2,"scrollY":0,"scrollHeight":2000},
         "elements":[{"ref":"e3","role":"textbox","name":"Email","context":"Contact","value":"","required":true,"inViewport":true,
                      "rect":{"x":10,"y":20,"w":300,"h":30},"docY":20}],
         "texts":[{"text":"Hello","heading":true,"inViewport":true,"docY":5}]}
        """
        let snap = try JSONDecoder().decode(DOMSnapshot.self, from: Data(json.utf8))
        let obs = DOMPerceiver.observation(snap, app: "Google Chrome")
        #expect(obs.elements[0].frame == CGRect(x: 90, y: 166, width: 300, height: 30))
        #expect(obs.elements[0].required && obs.elements[0].context == "Contact")
        #expect(obs.texts[0].heading)
        #expect(obs.scroll?.height == 2000)
    }

    @Test func signatureChangesWithValues() {
        let a = Observation(layer: .ax, app: "X", elements: [UIElement(id: "a1", role: "textbox", label: "N", value: "")])
        var b = a
        b.elements[0].value = "hi"
        #expect(a.signature != b.signature)
    }
}

@Suite struct InputAndBatchTests {
    @Test func keyCombosParse() {
        #expect(InputSynth.parse("cmd+shift+t")?.code == 17)
        #expect(InputSynth.parse("cmd+shift+t")?.flags == [.maskCommand, .maskShift])
        #expect(InputSynth.parse("enter")?.code == 36)
        #expect(InputSynth.parse("page_down")?.code == 121)
        #expect(InputSynth.parse("ArrowDown")?.code == 125)
        #expect(InputSynth.parse("hyper+q") == nil)
        #expect(InputSynth.parse("cmd+") == nil)
    }

    @Test func batchesEndAfterScreenChanges() {
        #expect(ComputerAgent.endsBatch(ComputerAction(op: .click, id: "e1"), UIElement(id: "e1", role: "button", label: "Next")))
        #expect(!ComputerAgent.endsBatch(ComputerAction(op: .click, id: "e1"), UIElement(id: "e1", role: "radio", label: "Yes")))
        #expect(!ComputerAgent.endsBatch(ComputerAction(op: .type, id: "e1", text: "x"), nil))
        #expect(ComputerAgent.endsBatch(ComputerAction(op: .type, id: "e1", text: "x", enter: true), nil))
        #expect(ComputerAgent.endsBatch(ComputerAction(op: .openApp, name: "Slack"), nil))
    }

    @Test func domOpsCoverFieldActions() {
        let e = UIElement(id: "e4", role: "textbox", label: "Name")
        #expect(ActionExecutor.domOp(ComputerAction(op: .type, id: "e4", text: "A"), element: e)?["op"] as? String == "type")
        #expect(ActionExecutor.domOp(ComputerAction(op: .select, id: "e4", option: "M"), element: e)?["option"] as? String == "M")
        #expect(ActionExecutor.domOp(ComputerAction(op: .scroll, direction: "down"), element: nil)?["op"] as? String == "scroll")
        #expect(ActionExecutor.domOp(ComputerAction(op: .key, keys: "cmd+l"), element: nil) == nil)
        #expect(ActionExecutor.domOp(ComputerAction(op: .click, id: "a4"), element: UIElement(id: "a4", role: "button", label: "x")) == nil)
    }

    @Test func blockedSoundingTextIsBlocked() {
        #expect(ComputerAgent.soundsBlocked("I cannot log you in because I am not allowed to type passwords."))
        #expect(!ComputerAgent.soundsBlocked("Booked the Pro plan."))
    }
}

@Suite struct ConfirmRaceTests {
    @Test func unansweredCardTimesOutAsNo() async {
        let t = ContinuousClock.now
        let r = await ConfirmRace.run(timeout: .milliseconds(80)) {
            // A card that ignores cancellation and answers late.
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { c.resume() }
            }
            return true
        }
        #expect(r == false)
        #expect(ContinuousClock.now - t < .seconds(2))
    }

    @Test func answerWins() async {
        #expect(await ConfirmRace.run(timeout: .seconds(5)) { true })
    }
}

@Suite struct AppTargetingTests {
    @Test func windowRecipes() {
        #expect(AppTargeting.windowRecipe(bundleID: "com.apple.finder") == .reopen)
        #expect(AppTargeting.windowRecipe(bundleID: "com.apple.Terminal") == .reopen)
        #expect(AppTargeting.windowRecipe(bundleID: "com.google.Chrome", chromeProfile: "Profile 2") == .chromeNewWindow(profileDirectory: "Profile 2"))
        #expect(AppTargeting.chromeNewWindowArguments(profileDirectory: "Profile 2")
                == ["-na", "Google Chrome", "--args", "--new-window", "--profile-directory=Profile 2"])
        #expect(AppTargeting.chromeNewWindowArguments(profileDirectory: nil) == ["-na", "Google Chrome", "--args", "--new-window"])
        #expect(AppTargeting.newWindowScript(bundleID: "com.apple.finder")?.contains("make new Finder window") == true)
        #expect(AppTargeting.newWindowScript(bundleID: "com.apple.Terminal")?.contains("do script") == true)
        #expect(AppTargeting.newWindowScript(bundleID: "com.example.app") == nil)
    }
}

@Suite struct ComputerErrorMessageTests {
    @Test func errorsBecomeSentences() {
        #expect(ComputerAgent.failureMessage(OmiError(.llmRateLimited)) == "The AI service is busy. Try again in a minute.")
        #expect(ComputerAgent.failureMessage(LLMError.http(status: 503, message: nil, retryAfter: nil)) == "The AI service is busy. Try again in a minute.")
        #expect(ComputerAgent.failureMessage(PlannerError.unparseable("{")) == ComputerAgent.blockedPlanMessage)
        #expect(ComputerAgent.failureMessage(ComputerError.noWindow("Finder")) == "Finder has no open window.")
        #expect(!ComputerAgent.failureMessage(OmiError(.llmRateLimited)).contains("LLM-002"))
    }

    @Test func retryableErrors() {
        #expect(ComputerAgent.isRetryable(OmiError(.llmRateLimited)))
        #expect(ComputerAgent.isRetryable(LLMError.timeout(.firstToken)))
        #expect(!ComputerAgent.isRetryable(OmiError(.costCapReached)))
        #expect(!ComputerAgent.isRetryable(OmiError(.llmAuthFailed)))
        #expect(!ComputerAgent.isRetryable(PlannerError.unparseable("x")))
    }
}
