import Foundation
import OmiComputer
import OmiFoundation
import OmiLLM
import OmiMemory
import OmiPrivacy
import OmiResolve
import OmiSecrets
import OmiStore
import OmiTools
import Synchronization

/// A group of tools exposed together (Step 13.4). `core` is always present; others are pre-selected by keywords or
/// loaded by the model with `tools.load`.
public struct ToolPack: RawRepresentable, Hashable, Sendable, Codable, ExpressibleByStringLiteral, Comparable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }
    public static func < (a: ToolPack, b: ToolPack) -> Bool { a.rawValue < b.rawValue }

    public static let core: ToolPack = "core"
    public static let system: ToolPack = "system"
    public static let apps: ToolPack = "apps"
    public static let files: ToolPack = "files"
    public static let shell: ToolPack = "shell"
    public static let dev: ToolPack = "dev"
    public static let spotify: ToolPack = "spotify"
    public static let notes: ToolPack = "notes"
    public static let gmail: ToolPack = "gmail"
    public static let calendar: ToolPack = "calendar"
    /// Apple Shortcuts (`shortcuts` CLI).
    public static let shortcuts: ToolPack = "shortcuts"
    /// Reminders and watchers ("remind me at 6", "tell me when Rahul replies").
    public static let watch: ToolPack = "watch"
    /// Tools the rules engine can run but the model never sees (`system.now`).
    public static let hidden: ToolPack = "hidden"
}

/// A risk adjustment computed from the actual arguments (Step 13.6 / 27.1).
public struct DynamicRisk: Sendable, Equatable {
    public var level: OmiLLM.RiskLevel
    public var reason: String?
    /// The action must not run at all (`rm -rf ~`, fork bombs; error SH-001).
    public var refused: Bool

    public init(_ level: OmiLLM.RiskLevel, reason: String? = nil, refused: Bool = false) {
        self.level = level
        self.reason = reason
        self.refused = refused
    }

    public static func refuse(_ reason: String) -> DynamicRisk { DynamicRisk(.critical, reason: reason, refused: true) }
}

/// Card text for a pending action.
public struct PreviewText: Sendable, Equatable {
    public var title: String
    /// English spoken line ("Send this to Rahul?").
    public var spoken: String
    /// Hinglish spoken line ("Rahul ko bhej doon?"); falls back to `spoken`.
    public var spokenHinglish: String?
    public var editableField: String?

    public init(title: String, spoken: String, spokenHinglish: String? = nil, editableField: String? = nil) {
        self.title = title
        self.spoken = spoken
        self.spokenHinglish = spokenHinglish
        self.editableField = editableField
    }
}

/// What a precheck decided before the confirmation card.
public enum PrecheckResult: Sendable {
    /// Go ahead (arguments may be normalized, e.g. "maa" → "Mom ❤️", so the card shows the real target).
    case proceed(ToolArguments)
    /// Don't ask the owner; return this to the model (unknown or ambiguous recipient).
    case fail(ToolResult)
}

/// One tool the agent can call: spec for the model + executor + policy (Step 13 / Appendix A).
public struct ToolDefinition: Sendable {
    public typealias Executor = @Sendable (ToolArguments, ToolContext) async throws -> ToolResult
    /// Read-only check that runs before the confirmation card (never changes anything outside Omi).
    public typealias Precheck = @Sendable (ToolArguments, ToolContext) async -> PrecheckResult

    public let name: String
    public let description: String
    public let schema: JSONSchema
    /// Static base risk (Appendix A).
    public let risk: OmiLLM.RiskLevel
    public let timeout: Duration
    public let pack: ToolPack
    /// Changes something outside Omi (dry-run skips it; taint checks apply).
    public let sideEffects: Bool
    /// Sends text to other people (money words raise the risk).
    public let sendsContent: Bool
    /// Data class of the output (masking policy, Step 12.1).
    public let outputClass: DataClass
    /// Output contains content written by others → `<untrusted>` + taint source (Step 12.7).
    public let untrustedOutput: Bool
    public let dynamicRisk: (@Sendable (ToolArguments) -> DynamicRisk?)?
    public let preview: (@Sendable (ToolArguments) -> PreviewText)?
    public let precheck: Precheck?
    public let execute: Executor

    public init(
        name: String, description: String, schema: JSONSchema, risk: OmiLLM.RiskLevel, timeout: Duration = .seconds(20),
        pack: ToolPack, sideEffects: Bool? = nil, sendsContent: Bool = false, outputClass: DataClass = .c0,
        untrustedOutput: Bool = false, dynamicRisk: (@Sendable (ToolArguments) -> DynamicRisk?)? = nil,
        preview: (@Sendable (ToolArguments) -> PreviewText)? = nil, precheck: Precheck? = nil, execute: @escaping Executor
    ) {
        self.name = name
        self.description = description
        self.schema = schema
        self.risk = risk
        self.timeout = timeout
        self.pack = pack
        self.sideEffects = sideEffects ?? (risk > .safe)
        self.sendsContent = sendsContent
        self.outputClass = outputClass
        self.untrustedOutput = untrustedOutput
        self.dynamicRisk = dynamicRisk
        self.preview = preview
        self.precheck = precheck
        self.execute = execute
    }

    /// What the model sees.
    public var spec: ToolSpec { ToolSpec(name: name, description: description, schema: schema, risk: risk) }

    public var exposedToModel: Bool { pack != .hidden }
}

// MARK: - Services the executors use

/// Gmail as the tools need it (`GmailClient` conforms; tests inject fakes).
public protocol MailService: Sendable {
    func inbox(query: String, max: Int) async throws -> [GmailClient.Message]
    func send(to: String, subject: String, body: String, threadID: String?, inReplyTo: String?) async throws -> String
}

extension GmailClient: MailService {}

/// Google Calendar as the tools need it (`CalendarClient` conforms).
public protocol CalendarService: Sendable {
    func agenda(from: Date, to: Date, calendar: String) async throws -> [CalendarClient.Event]
    func create(
        title: String, start: Date, end: Date, attendees: [String], addMeet: Bool, reminderMinutes: Int?, calendar: String
    ) async throws -> String
}

extension CalendarClient: CalendarService {}

/// One Claude Code run (Step 17.6): streams parsed events.
public protocol ClaudeCodeRunner: Sendable {
    func run(prompt: String, directory: String) -> AsyncThrowingStream<ClaudeCodeEvent, any Error>
}

/// Runs a shell command (ShellRunner by default; fakes in tests).
public protocol ShellExecuting: Sendable {
    func run(_ command: String, cwd: String?, timeout: Duration) async -> ShellCommandOutput
}

/// Output of one shell command.
public struct ShellCommandOutput: Sendable, Equatable {
    public var exitCode: Int32
    public var stdout: String
    public var stderr: String
    public var timedOut: Bool

    public init(exitCode: Int32, stdout: String, stderr: String = "", timedOut: Bool = false) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
    }
}

/// `ShellRunner` with the owner's login environment.
public struct LoginShellExecutor: ShellExecuting {
    public init() {}
    public func run(_ command: String, cwd: String?, timeout: Duration) async -> ShellCommandOutput {
        let out = await ShellRunner.run(command, cwd: cwd, env: LoginEnvironment.shared.value, timeout: timeout)
        return ShellCommandOutput(exitCode: out.exitCode, stdout: out.stdout, stderr: out.stderr, timedOut: out.timedOut)
    }
}

/// The owner's login-shell environment, captured once (PATH for Homebrew, Bun, nvm, `claude`).
final class LoginEnvironment: Sendable {
    static let shared = LoginEnvironment()
    private let cached = Mutex<[String: String]?>(nil)
    var value: [String: String] {
        if let v = cached.withLock({ $0 }) { return v }
        let env = ShellRunner.loginEnvironment()
        cached.withLock { $0 = env }
        return env
    }
}

/// External services and resolvers the executors use. Everything is optional: a missing service gives the model an
/// honest "not connected" result.
public struct ToolServices: Sendable {
    public var apps: (@Sendable () async -> AppResolver?)?
    public var projects: (@Sendable () async -> ProjectResolver?)?
    public var people: PersonResolutionService?
    public var gmail: (@Sendable () async -> (any MailService)?)?
    public var calendar: (@Sendable () async -> (any CalendarService)?)?
    public var shell: any ShellExecuting
    public var claudeCode: (any ClaudeCodeRunner)?
    public var memory: MemoryStore?
    public var recall: Recall?
    public var secrets: (any SecretStore)?
    public var whatsapp: (@Sendable () async -> (any WhatsAppService)?)?
    public var chrome: ChromeTools?
    public var timeline: TimelineStore?
    public var lexicon: RelationshipLexicon?
    public var meetings: MeetingStore?
    /// Questions about a meeting (`meetings.ask`); set by the app (needs the LLM).
    public var meetingQA: MeetingQA?
    /// Web search through the Nument server (`web.search`): query, kind → text block of results. nil → not available.
    public var webSearch: (@Sendable (_ query: String, _ kind: String?) async throws -> String)?
    /// Watchers and reminders (`watch.*` tools; the app's ProactiveEngine polls them).
    public var watchers: ProactiveStore?
    /// Computer-use agent for `computer.do` / `screen.read` (nil → those tools say it isn't set up).
    public var computer: ComputerAgent?
    /// The Mac's own Calendar and Reminders (EventKit). nil outside the app (no usage strings) → those tools say so.
    public var localCalendar: AppleEventKit?
    /// Opens a coding agent in a visible Terminal window (`dev.code`); evals inject a fake.
    public var coding: any CodingHandoff
    /// Long multi-step tasks running in the background (`task.start`); nil inside a worker (no nesting).
    public var backgroundTasks: BackgroundTasks?

    public init(
        apps: (@Sendable () async -> AppResolver?)? = nil, projects: (@Sendable () async -> ProjectResolver?)? = ProjectDiscovery.cached,
        people: PersonResolutionService? = nil, gmail: (@Sendable () async -> (any MailService)?)? = nil,
        calendar: (@Sendable () async -> (any CalendarService)?)? = nil, shell: any ShellExecuting = LoginShellExecutor(),
        claudeCode: (any ClaudeCodeRunner)? = ProcessClaudeCodeRunner(), memory: MemoryStore? = nil, recall: Recall? = nil,
        secrets: (any SecretStore)? = nil, whatsapp: (@Sendable () async -> (any WhatsAppService)?)? = nil,
        chrome: ChromeTools? = nil, timeline: TimelineStore? = nil, lexicon: RelationshipLexicon? = nil,
        meetings: MeetingStore? = nil, watchers: ProactiveStore? = nil, computer: ComputerAgent? = nil,
        localCalendar: AppleEventKit? = AppleEventKit.shared, coding: any CodingHandoff = TerminalCodingHandoff()
    ) {
        self.localCalendar = localCalendar
        self.coding = coding
        self.watchers = watchers
        self.meetings = meetings
        self.computer = computer
        self.whatsapp = whatsapp
        self.chrome = chrome
        self.timeline = timeline
        self.lexicon = lexicon
        self.apps = apps
        self.projects = projects
        self.people = people
        self.gmail = gmail
        self.calendar = calendar
        self.shell = shell
        self.claudeCode = claudeCode
        self.memory = memory
        self.recall = recall
        self.secrets = secrets
    }
}

/// Everything an executor may use for one call.
public struct ToolContext: Sendable {
    public var services: ToolServices
    /// Session token table (references → entity IDs; unmasking).
    public var mask: MaskSession
    /// Evals: side-effecting tools return a dry-run result instead of acting.
    public var dryRun: Bool
    public var clock: any OmiClock
    public var confirmations: any ConfirmationHandler
    public var taskID: String?
    public var prompts: PromptLibrary?
    public var ownerName: String
    /// Progress lines for the panel ("Editing auth.ts").
    public var progress: @Sendable (String) -> Void
    /// The screen when the turn began (a background task starts from it).
    public var live = LiveContext()

    public init(
        services: ToolServices, mask: MaskSession = MaskSession(), dryRun: Bool = false, clock: any OmiClock = SystemClock(),
        confirmations: any ConfirmationHandler = RejectingConfirmationHandler(), taskID: String? = nil,
        prompts: PromptLibrary? = nil, ownerName: String = "the owner", progress: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.services = services
        self.mask = mask
        self.dryRun = dryRun
        self.clock = clock
        self.confirmations = confirmations
        self.taskID = taskID
        self.prompts = prompts
        self.ownerName = ownerName
        self.progress = progress
    }
}
