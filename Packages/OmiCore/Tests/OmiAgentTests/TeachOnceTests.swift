import Foundation
import OmiFoundation
import OmiLLM
import OmiTools
import Testing

@testable import OmiAgent

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
private func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
private let chrome = "com.google.Chrome"
private let slack = "com.tinyspeck.slackmacgap"

@Suite struct TeachOnceBuilderTests {
    @Test func recordingBecomesToolStepsAndComputerSubGoals() {
        let events: [TeachEvent] = [
            .appActivated("Google Chrome", bundleID: chrome, at: at(0)),
            .url("https://mail.google.com/mail/u/0/#inbox", at: at(1)),
            .url("https://netbanking.example.com/accounts", at: at(4)),   // never recorded
            .appActivated("Slack", bundleID: slack, at: at(10)),
            .click("New message", app: "Slack", bundleID: slack, window: "Nument", at: at(12)),
            .click("To", role: "AXTextField", app: "Slack", bundleID: slack, at: at(13)),
            .typed("Rahul", field: "To", app: "Slack", bundleID: slack, at: at(15)),
            .key("return", app: "Slack", bundleID: slack, at: at(16)),
            .typed("Invoice for November is attached", field: "Message", role: "AXTextArea", app: "Slack", bundleID: slack, at: at(20)),
            .key("return", app: "Slack", bundleID: slack, at: at(21)),
            .click("Done", app: "Nument", bundleID: "com.nument.app", at: at(25)),   // Omi's own panel: dropped
        ]
        let skill = SkillBuilder.build(name: "Message Rahul about the invoice", events: events, now: t0)
        #expect(skill.id == "message-rahul-about-the-invoice")
        #expect(skill.steps.map(\.tool) == ["web.open_or_search", "computer.do"])
        #expect(skill.steps[0].args == ["query": "https://mail.google.com/mail/u/0/#inbox"])
        #expect(skill.steps[0].say == "Open mail.google.com")
        #expect(skill.steps[1].args["app"] == "Slack")
        #expect(skill.steps[1].args["task"] == "In Slack (window \"Nument\"): click the button \"New message\", "
            + "then type \"{{recipient}}\" in the \"To\" field, then press Return, then type \"{{message}}\" in the \"Message\" field, "
            + "then press Return")
        #expect(skill.parameters == [
            SkillParameter(name: "recipient", example: "Rahul", field: "To", required: true),
            SkillParameter(name: "message", example: "Invoice for November is attached", field: "Message", required: true),
        ])
        #expect(!skill.steps.contains { $0.args.values.contains { $0.contains("netbanking") || $0.contains("Done") } })
        #expect(skill.summary.contains("[recipient]"))
        #expect(skill.asPlannerHint.contains("skill.run(name: \"Message Rahul about the invoice\") with params recipient, message"))
    }

    @Test func terminalCommandsBecomeShellRun() {
        let events: [TeachEvent] = [
            .appActivated("Terminal", bundleID: "com.apple.Terminal", at: at(0)),
            .typed("cd ~/code/site && git pull", field: nil, role: "AXTextArea", app: "Terminal", bundleID: "com.apple.Terminal", at: at(3)),
            .key("return", app: "Terminal", bundleID: "com.apple.Terminal", at: at(4)),
        ]
        let skill = SkillBuilder.build(name: "update site", events: events, now: t0)
        #expect(skill.steps == [TaughtStep(tool: "shell.run", args: ["command": "cd ~/code/site && git pull"], say: "Run cd ~/code/site && git pull")])
        #expect(skill.parameters.isEmpty)
    }

    @Test func addressBarSearchBecomesAQueryInput() throws {
        let events: [TeachEvent] = [
            .appActivated("Google Chrome", bundleID: chrome, at: at(0)),
            .typed("flights to goa", field: "Address and search bar", app: "Google Chrome", bundleID: chrome, at: at(2)),
            .key("return", app: "Google Chrome", bundleID: chrome, at: at(3)),
            .url("https://www.google.com/search?q=flights+to+goa", at: at(4)),   // the page the typed search opened
        ]
        let skill = SkillBuilder.build(name: "flight search", events: events, now: t0)
        #expect(skill.steps == [TaughtStep(tool: "web.open_or_search", args: ["query": "{{query}}"], say: "Search the web for {{query}}")])
        #expect(skill.parameters == [SkillParameter(name: "query", example: "flights to goa", field: "Address and search bar", required: false)])

        let given = try SkillRunner.resolve(skill, values: ["Query": "hotels in goa"]).get()
        #expect(given.map(\.args) == [["query": "hotels in goa"]])
        let defaulted = try SkillRunner.resolve(skill, values: [:]).get()
        #expect(defaulted.first?.args["query"] == "flights to goa")
    }

    @Test func notesTypingBecomesNotesCreate() {
        let notes = "com.apple.Notes"
        let events: [TeachEvent] = [
            .appActivated("Notes", bundleID: notes, at: at(0)),
            .click("New Note", app: "Notes", bundleID: notes, at: at(1)),
            .typed("Groceries\nmilk, eggs", field: nil, role: "AXTextArea", app: "Notes", bundleID: notes, at: at(6)),
        ]
        let skill = SkillBuilder.build(name: "grocery note", events: events, now: t0)
        #expect(skill.steps == [TaughtStep(tool: "notes.create", args: ["title": "Groceries", "body": "milk, eggs"], say: "Create a note \"Groceries\"")])
    }

    @Test func menusShortcutsAndFilesKeepTheirOrder() {
        let events: [TeachEvent] = [
            .appActivated("Preview", bundleID: "com.apple.Preview", at: at(0)),
            .file("/Users/me/Documents/invoice.pdf", app: "Preview", bundleID: "com.apple.Preview", at: at(1)),
            .menu("File > Export as PDF…", app: "Preview", bundleID: "com.apple.Preview", at: at(3)),
            .key("cmd+shift+s", app: "Preview", bundleID: "com.apple.Preview", at: at(5)),
        ]
        let skill = SkillBuilder.build(name: "export invoice", events: events, now: t0)
        #expect(skill.steps.map(\.tool) == ["files.open", "computer.do"])
        #expect(skill.steps[0].args == ["path": "/Users/me/Documents/invoice.pdf", "app": "Preview"])
        #expect(skill.steps[1].args["task"] == "In Preview: choose File > Export as PDF… from the menu bar, then press Command+Shift+S")
    }

    @Test func secureAndTransientEventsAreDropped() {
        let events: [TeachEvent] = [
            .appActivated("Finder", bundleID: "com.apple.finder", at: at(0)),
            .appActivated("Slack", bundleID: slack, at: at(0.5)),   // Finder shown for half a second: passing through
            .typed("hunter2hunter2", field: "Password", role: "AXSecureTextField", app: "Slack", bundleID: slack, at: at(2)),
            .appActivated("1Password", bundleID: "com.1password.1password", at: at(4)),
            .typed("secret", field: "Search", app: "1Password", bundleID: "com.1password.1password", at: at(5)),
        ]
        let cleaned = SkillBuilder.clean(events)
        #expect(cleaned.map(\.app) == ["Slack"])
        let skill = SkillBuilder.build(name: "open slack", events: events, now: t0)
        #expect(skill.steps == [TaughtStep(tool: "apps.open", args: ["app": "Slack"], say: "Open Slack")])
    }
}

@Suite struct TeachParameterTests {
    @Test func detectsVaryingTextAndKeepsFixedText() {
        let events: [TeachEvent] = [
            .typed("github.com/nument/site", field: "Repository", app: "Linear", at: at(0)),       // a URL: fixed
            .typed("Priya Sharma", field: "Assignee", app: "Linear", at: at(1)),                 // looks like a name
            .typed("Q4 report", field: "Document", app: "Linear", at: at(2)),                    // owner said it varies
            .typed("Priya Sharma", field: "Reviewer", app: "Linear", at: at(3)),                 // same value: same input
            .typed("ship it", field: "Status note", app: "Linear", at: at(4)),                   // ordinary text: fixed
            .url("https://www.youtube.com/results?search_query=lofi+beats", at: at(5)),
        ]
        let params = SkillBuilder.detectParameters(events, vary: ["q4 report"])
        #expect(params.map(\.name) == ["name", "document", "query"])
        #expect(params.map(\.example) == ["Priya Sharma", "Q4 report", "lofi beats"])
        #expect(params.allSatisfy { !$0.required })
    }

    @Test func namesStayUniqueAndPlaceholdersMatchWholeWords() {
        let events: [TeachEvent] = [
            .typed("goa", field: "Search", app: "Maps", at: at(0)),
            .typed("Hi", field: "Search", app: "Maps", at: at(1)),
        ]
        let params = SkillBuilder.detectParameters(events)
        #expect(params.map(\.name) == ["query", "query2"])
        #expect(SkillBuilder.replaceValues("This trip to Goa, hi!", params) == "This trip to {{query}}, {{query2}}!")
    }

    @Test func runnerFillsEncodesAndAsksForMissingInputs() throws {
        let skill = TaughtSkill(
            id: "x", name: "x", keywords: [],
            steps: [TaughtStep(tool: "web.open_or_search", args: ["query": "https://x.com/search?q={{query}}"], say: "Search X for {{query}}"),
                    TaughtStep(tool: "computer.do", args: ["task": "type \"{{recipient}}\" in the \"To\" field"], say: "Message")],
            parameters: [SkillParameter(name: "query", example: "swift", required: false),
                         SkillParameter(name: "recipient", example: "Rahul", required: true)],
            createdAt: t0)
        #expect(throws: SkillRunner.MissingInputs(names: ["recipient"])) { try SkillRunner.resolve(skill, values: [:]).get() }
        let calls = try SkillRunner.resolve(skill, values: ["query": "a b", "recipient": "Priya"]).get()
        #expect(calls[0].args["query"] == "https://x.com/search?q=a%20b")
        #expect(calls[0].say == "Search X for a b")
        #expect(calls[1].args["task"] == "type \"Priya\" in the \"To\" field")

        #expect(SkillRunner.parseParams(.string("recipient: Priya; query = cats"), for: skill) == ["recipient": "Priya", "query": "cats"])
        #expect(SkillRunner.parseParams(.string(#"{"recipient": "Priya"}"#), for: skill) == ["recipient": "Priya"])
        let one = TaughtSkill(id: "y", name: "y", keywords: [], steps: [], parameters: [SkillParameter(name: "query", example: "a")], createdAt: t0)
        #expect(SkillRunner.parseParams(.string("lofi beats"), for: one) == ["query": "lofi beats"])
    }

    @Test func typedTextIsTheNewPartOfTheField() {
        #expect(SkillBuilder.typedText(before: "", after: "hello") == "hello")
        #expect(SkillBuilder.typedText(before: "$ ls\nout\n$ ", after: "$ ls\nout\n$ git pull") == "git pull")
        #expect(SkillBuilder.typedText(before: "old query", after: "new query") == "new query")
        #expect(SkillBuilder.typedText(before: "same", after: "same") == "")
    }
}

@Suite struct SkillBookTests {
    @Test func savesLoadsAndMatchesByNameOrKeywords() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("omi-skills-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let skill = SkillBuilder.build(name: "send invoice", events: [
            .appActivated("Slack", bundleID: slack, at: at(0)),
            .click("New message", app: "Slack", bundleID: slack, at: at(1)),
        ], now: t0)
        let book = SkillBook(folder: dir)
        let url = try #require(try await book.save(skill))
        #expect(url.lastPathComponent == "send-invoice.json")

        let reopened = SkillBook(folder: dir)
        #expect(await reopened.all().map(\.name) == ["send invoice"])
        #expect(await reopened.match("hey omi, send invoice to Rahul")?.id == "send-invoice")
        #expect(await reopened.match("invoice send karo")?.id == "send-invoice")
        #expect(await reopened.match("play some music") == nil)
        #expect(await reopened.plannerHint(for: "send invoice please").contains("skill.run"))

        await reopened.recordRun("send-invoice", ok: true)
        #expect(await SkillBook(folder: dir).skill(named: "Send Invoice")?.runs == 1)

        let off = SkillBook(folder: nil)
        #expect(!off.isEnabled)
        #expect(try await off.save(skill) == nil)
    }
}

/// Recorder stand-in: returns a canned recording.
private actor FakeRecorder: TeachRecording {
    let recording: [TeachEvent]
    var active = false
    init(_ recording: [TeachEvent]) { self.recording = recording }
    func begin() -> TeachStartResult {
        if active { return .alreadyRecording }
        active = true
        return .started(keyboard: true)
    }
    func end() -> [TeachEvent]? {
        guard active else { return nil }
        active = false
        return recording
    }
    func discard() { active = false }
    func isActive() -> Bool { active }
}

/// Uses the global `TeachSetup`, so these run one at a time.
@Suite(.serialized) struct TeachToolsTests {
    @Test func startFinishListAndRunThroughTheTools() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("omi-skills-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir); TeachSetup.install(book: nil, recorder: nil) }
        let log = Mutex<[String]>([])
        let web = ToolDefinition(name: "web.open_or_search", description: "fake", schema: .object([.init("query", .string())]),
                                 risk: .safe, pack: .core, sideEffects: true) { args, _ in
            log.withLock { $0.append("web:" + (args.string("query") ?? "")) }
            return .ok("Opened.")
        }
        let apps = ToolDefinition(name: "apps.open", description: "fake", schema: .object([.init("app", .string())]),
                                  risk: .reversible, pack: .core) { args, _ in
            log.withLock { $0.append("app:" + (args.string("app") ?? "")) }
            return .ok("Opened \(args.string("app") ?? "").")
        }
        let registry = ToolRegistry([web, apps] + TeachPack.all)
        let recorder = FakeRecorder([
            .appActivated("Google Chrome", bundleID: chrome, at: at(0)),
            .typed("flights to goa", field: "Address and search bar", app: "Google Chrome", bundleID: chrome, at: at(2)),
            .key("return", app: "Google Chrome", bundleID: chrome, at: at(3)),
            .appActivated("Spotify", bundleID: "com.spotify.client", at: at(9)),
        ])
        TeachSetup.install(book: SkillBook(folder: dir), recorder: recorder, registry: { registry })
        let ctx = ToolContext(services: ToolServices(claudeCode: nil))

        let started = try await TeachPack.start.execute(ToolArguments(), ctx)
        #expect(started.ok && started.summary.hasPrefix("Watching."))
        let finished = try await TeachPack.finish.execute(ToolArguments(["name": "goa trip"]), ctx)
        #expect(finished.ok)
        #expect(finished.summary.contains("1. Search the web for [query]"))
        #expect(finished.summary.contains("2. Open Spotify"))
        let again = try await TeachPack.finish.execute(ToolArguments(["name": "goa trip"]), ctx)
        #expect(!again.ok)   // not watching any more

        let listed = try await TeachPack.list.execute(ToolArguments(), ctx)
        #expect(listed.summary.contains("goa trip: 2 steps, asks for query"))

        let ran = try await TeachPack.run.execute(ToolArguments(["name": "goa trip", "params": "query: hotels in goa"]), ctx)
        #expect(ran.ok)
        #expect(log.withLock { $0 } == ["web:hotels in goa", "app:Spotify"])

        let unknown = try await TeachPack.run.execute(ToolArguments(["name": "book a cab"]), ctx)
        #expect(!unknown.ok && unknown.summary.contains("goa trip"))
    }

    @Test func toolsSayWhenTeachingIsOff() async throws {
        defer { TeachSetup.install(book: nil, recorder: nil) }
        TeachSetup.install(book: SkillBook(folder: nil), recorder: FakeRecorder([]))
        let ctx = ToolContext(services: ToolServices(claudeCode: nil))
        let r = try await TeachPack.start.execute(ToolArguments(), ctx)
        #expect(!r.ok)
        #expect(await TeachSetup.plannerHint(for: "anything") == "")
    }
}
