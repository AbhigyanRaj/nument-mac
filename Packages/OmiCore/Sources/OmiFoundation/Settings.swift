import Foundation
import Observation

// MARK: - Keys (Appendix E)

/// Every settings key in the `com.nument.app` defaults suite.
public enum SettingsKeys {
    public static let schemaVersion = "settings.schemaVersion"
    public static let ownerName = "owner.name"
    /// What the assistant is called ("Omi" by default); the wake word follows it.
    public static let assistantName = "assistant.name"
    /// Tester build: the owner agreed to share usage analytics (setup's consent step). Required to use the app.
    public static let analyticsConsent = "privacy.analyticsConsent"
    public static let appearance = "ui.appearance"
    public static let quietMode = "ui.quietMode"
    public static let launchAtLogin = "app.launchAtLogin"
    public static let omiKey = "input.omiKey"
    public static let replyStyle = "ui.replyStyle"
    public static let followUpSeconds = "ui.followUpSeconds"
    public static let ttsVoiceEnglish = "voice.ttsVoice.en"
    public static let ttsVoiceHinglish = "voice.ttsVoice.hinglish"
    public static let voiceRate = "voice.rate"
    public static let voicePhononExpressiveness = "voice.phonon.expressiveness"
    public static let voicePocketExpressiveness = "voice.pocket.expressiveness"
    public static let voiceSupertonicSteps = "voice.supertonic.steps"
    public static let earconVolume = "voice.earconVolume"
    public static let bargeIn = "voice.bargeIn"
    public static let wakeMic = "audio.wakeMic"
    public static let listeningMode = "audio.listeningMode"
    public static let echoCancellation = "audio.echoCancellation"
    public static let voiceLabEnabled = "privacy.voiceLab"
    public static let useAirPodsMicWhileActive = "audio.useAirPodsMicWhileActive"
    public static let wakeHeyEnabled = "wake.hey.enabled"
    public static let wakePlainEnabled = "wake.plain.enabled"
    public static let wakeHeySensitivity = "wake.hey.sensitivity"
    public static let wakePlainSensitivity = "wake.plain.sensitivity"
    public static let voiceIDEnabled = "voiceid.enabled"
    public static let gestureKey = "input.gestureKey"
    public static let doubleTapWindowMs = "input.doubleTapWindowMs"
    public static let fasterSingleTap = "input.fasterSingleTap"
    public static let pasteDelayMs = "input.pasteDelayMs"
    public static let asrCloudFallback = "asr.cloudFallback"
    public static let dictationPolish = "dictation.polish"
    public static let dictationHindiScript = "dictation.hindiScript"
    public static let dictationLearn = "dictation.learnFromDictation"
    public static let dictationLevel = "dictation.level"
    public static let dictationTone = "dictation.tone"
    public static let llmDailyCapINR = "llm.dailyCapINR"
    public static let llmTaskCapINR = "llm.taskCapINR"
    public static let llmFxINRperUSD = "llm.fxINRperUSD"
    public static let llmUseRecommendedRouting = "llm.routing.useRecommended"
    public static let privacyLocalOnly = "privacy.localOnly"
    public static let privacyDebugPayloads = "privacy.debugPayloads"
    public static let privacyErrorReports = "privacy.errorReports"
    public static let privacyErrorReportsEndpoint = "privacy.errorReports.endpoint"
    public static let memoryEnabled = "memory.enabled"
    public static let memoryTranscriptRetentionDays = "memory.transcriptRetentionDays"
    public static let timelineEnabled = "timeline.enabled"
    public static let timelineRetentionDays = "timeline.retentionDays"
    public static let clipboardEnabled = "clipboard.enabled"
    public static let clipboardRetentionDays = "clipboard.retentionDays"
    public static let meetingsMode = "meetings.mode"
    public static let whatsappOpenChatsForSummary = "whatsapp.openChatsForSummary"
    public static let devBranchSafety = "dev.branchSafety"
    public static let devCodingEngine = "dev.codingEngine"
    public static let remindersBackend = "reminders.backend"
    public static let backupEnabled = "backup.enabled"
    public static let backupFolder = "backup.folder"
    public static let proactiveBriefEnabled = "proactive.brief.enabled"
    public static let proactiveBriefMinutes = "proactive.brief.minutes"
    public static let proactiveSpeak = "proactive.speak"
    public static let proactiveNudges = "proactive.nudges.enabled"
    public static let proactiveMaxNudgesPerHour = "proactive.nudges.maxPerHour"
    public static let proactiveQuietStart = "proactive.quiet.start"
    public static let proactiveQuietEnd = "proactive.quiet.end"
    public static let proactiveMemoryReview = "proactive.memoryReview"
    /// Labs (Settings → Labs): unfinished features, off by default.
    public static let labsComputerControl = "labs.computerControl"
    public static let labsShellAndCode = "labs.shellAndCode"
    public static let labsWhatsAppSend = "labs.whatsappSend"
    public static let labsGmail = "labs.gmail"
    public static let labsFileDelete = "labs.fileDelete"
    public static let labsProactive = "labs.proactive"
    public static let labsSpeakerBargeIn = "labs.speakerBargeIn"
    public static let featureFlagPrefix = "ff."

    /// Every key the app owns (excluding `settings.schemaVersion`), including `ff.*`.
    public static var all: [String] { SettingsSnapshot.fields.map(\.key) }

    /// Defensive filter: keys that look like they hold secrets are never exported.
    public static func looksSecret(_ key: String) -> Bool {
        let lower = key.lowercased()
        return ["secret", "token", "apikey", "api_key", "password", "credential", "privatekey"]
            .contains { lower.contains($0) }
    }
}

// MARK: - Value enums

public enum Appearance: String, CaseIterable, Sendable, Codable { case system, light, dark }
public enum ReplyStyle: String, CaseIterable, Sendable, Codable { case speakAndShow, showOnly }
public enum GestureKey: String, CaseIterable, Sendable, Codable { case control, option, rightOption, rightCommand, fn }
public enum HindiScript: String, CaseIterable, Sendable, Codable { case roman, devanagari, asTranscribed }
public enum MeetingsMode: String, CaseIterable, Sendable, Codable { case ask, always, never }
/// Dictation quality: fast = no AI call (on-device only), balanced = grammar clean-up (default), polished = full rewrite.
public enum DictationLevel: String, CaseIterable, Sendable, Codable { case fast, balanced, polished }
/// Tone for polished dictation; auto follows the app (casual in chat apps, formal in mail).
public enum DictationTone: String, CaseIterable, Sendable, Codable { case auto, casual, professional, formal, concise }
/// When the mic stays open for the wake word. Smart: only while the owner is at the Mac (not locked, idle or in a call).
public enum ListeningMode: String, CaseIterable, Sendable, Codable { case always, smart, keyOnly }
public enum RemindersBackend: String, CaseIterable, Sendable, Codable { case googleCalendar, appleReminders }

/// The coding agent `dev.code` hands work to (Settings → Terminal & coding; a name in the request wins).
public enum CodingEngine: String, CaseIterable, Sendable, Codable {
    case claude, codex, opencode
    public var displayName: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .opencode: "OpenCode"
        }
    }
    /// The engine stored in Settings (the default when unset or unknown). Safe off the main actor.
    public static var current: CodingEngine {
        OmiIdentifiers.defaults.string(forKey: SettingsKeys.devCodingEngine).flatMap(CodingEngine.init(rawValue:)) ?? .claude
    }
}

// MARK: - Setting values

/// A plist/JSON-compatible setting value.
public enum SettingValue: Sendable, Equatable, Codable {
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let v = try? c.decode(Bool.self) {
            self = .bool(v)
        } else if let v = try? c.decode(Int.self) {
            self = .int(v)
        } else if let v = try? c.decode(Double.self) {
            self = .double(v)
        } else {
            self = .string(try c.decode(String.self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .bool(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        }
    }

    /// Converts a raw `UserDefaults` value.
    init?(defaultsValue: Any) {
        if let s = defaultsValue as? String {
            self = .string(s)
        } else if let n = defaultsValue as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                self = .bool(n.boolValue)
            } else if CFNumberIsFloatType(n) {
                self = .double(n.doubleValue)
            } else {
                self = .int(n.intValue)
            }
        } else {
            return nil
        }
    }

    var defaultsValue: Any {
        switch self {
        case .bool(let v): return v
        case .int(let v): return v
        case .double(let v): return v
        case .string(let v): return v
        }
    }
}

public protocol SettingValueConvertible: Sendable, Equatable {
    init?(settingValue: SettingValue)
    var settingValue: SettingValue { get }
}

extension Bool: SettingValueConvertible {
    public init?(settingValue: SettingValue) {
        switch settingValue {
        case .bool(let v): self = v
        case .int(let v) where v == 0 || v == 1: self = v == 1
        case .string(let s) where ["true", "yes", "1"].contains(s.lowercased()): self = true
        case .string(let s) where ["false", "no", "0"].contains(s.lowercased()): self = false
        default: return nil
        }
    }
    public var settingValue: SettingValue { .bool(self) }
}

extension Int: SettingValueConvertible {
    public init?(settingValue: SettingValue) {
        switch settingValue {
        case .int(let v): self = v
        case .double(let v) where v.rounded() == v && abs(v) < 1e15: self = Int(v)
        case .string(let s): guard let v = Int(s) else { return nil }; self = v
        default: return nil
        }
    }
    public var settingValue: SettingValue { .int(self) }
}

extension Double: SettingValueConvertible {
    public init?(settingValue: SettingValue) {
        switch settingValue {
        case .double(let v): self = v
        case .int(let v): self = Double(v)
        case .string(let s): guard let v = Double(s) else { return nil }; self = v
        default: return nil
        }
    }
    public var settingValue: SettingValue { .double(self) }
}

extension String: SettingValueConvertible {
    public init?(settingValue: SettingValue) {
        guard case .string(let v) = settingValue else { return nil }
        self = v
    }
    public var settingValue: SettingValue { .string(self) }
}

extension SettingValueConvertible where Self: RawRepresentable, RawValue == String {
    public init?(settingValue: SettingValue) {
        guard case .string(let v) = settingValue, let value = Self(rawValue: v) else { return nil }
        self = value
    }
    public var settingValue: SettingValue { .string(rawValue) }
}

extension Appearance: SettingValueConvertible {}
extension ReplyStyle: SettingValueConvertible {}
extension GestureKey: SettingValueConvertible {}
extension HindiScript: SettingValueConvertible {}
extension MeetingsMode: SettingValueConvertible {}
extension DictationLevel: SettingValueConvertible {}
extension DictationTone: SettingValueConvertible {}
extension ListeningMode: SettingValueConvertible {}
extension RemindersBackend: SettingValueConvertible {}
extension CodingEngine: SettingValueConvertible {}

// MARK: - Snapshot

/// Immutable copy of every setting, safe to hand to actors (they never touch `UserDefaults`).
public struct SettingsSnapshot: Sendable, Equatable {
    public static let currentSchemaVersion = 2
    public static let defaultAssistantName = "Omi"
    public static let defaultBackupFolder = "~/Library/Mobile Documents/com~apple~CloudDocs/Nument Backups"

    public var ownerName = ""
    public var assistantName = SettingsSnapshot.defaultAssistantName
    public var analyticsConsent = false
    public var appearance = Appearance.system
    public var quietMode = false
    public var launchAtLogin = true
    public var omiKey = GestureKey.option
    public var replyStyle = ReplyStyle.speakAndShow
    public var followUpSeconds = 8
    /// Empty until onboarding picks a voice.
    public var ttsVoiceEnglish = ""
    public var ttsVoiceHinglish = ""
    public var voiceRate = 1.05
    /// Per-voice options (Settings → Voice library, active voice only). 0.5 = the model's default.
    public var voicePhononExpressiveness = 0.5
    public var voicePocketExpressiveness = 0.5
    /// Supertonic flow-matching steps (3 fast, 5 balanced, 8 best = upstream default).
    public var voiceSupertonicSteps = 8
    public var earconVolume = 0.6
    public var bargeIn = true
    /// `builtIn`, `default`, or a device UID.
    public var wakeMic = "builtIn"
    public var listeningMode = ListeningMode.smart
    /// Echo cancellation when Omi speaks through speakers (so it never hears itself). Off = raw mic always.
    public var echoCancellation = false
    /// Keep the last 100 voice requests on this Mac for 7 days to measure accuracy (owner opt-in).
    public var voiceLabEnabled = true
    public var useAirPodsMicWhileActive = true
    public var wakeHeyEnabled = false
    public var wakePlainEnabled = false
    public var wakeHeySensitivity = 0.5
    public var wakePlainSensitivity = 0.5
    public var voiceIDEnabled = false
    public var gestureKey = GestureKey.control
    public var doubleTapWindowMs = 250
    public var fasterSingleTap = false
    public var pasteDelayMs = 80
    public var asrCloudFallback = true
    public var dictationPolish = true
    public var dictationHindiScript = HindiScript.roman
    public var dictationLearnFromDictation = true
    public var dictationLevel = DictationLevel.balanced
    public var dictationTone = DictationTone.auto
    public var llmDailyCapINR = 50.0
    public var llmTaskCapINR = 5.0
    public var llmFxINRperUSD = 88.0
    public var llmUseRecommendedRouting = true
    public var privacyLocalOnly = false
    public var privacyDebugPayloads = false
    /// Opt-in error reports (Settings → Privacy, onboarding). Off by default.
    public var privacyErrorReports = false
    /// Where reports would upload. Empty (the default) means nothing is ever sent; reports only queue locally.
    public var privacyErrorReportsEndpoint = ""
    public var memoryEnabled = true
    public var memoryTranscriptRetentionDays = 90
    public var timelineEnabled = true
    public var timelineRetentionDays = 30
    public var clipboardEnabled = true
    public var clipboardRetentionDays = 7
    public var meetingsMode = MeetingsMode.ask
    public var whatsappOpenChatsForSummary = false
    public var devBranchSafety = true
    public var devCodingEngine = CodingEngine.claude
    public var remindersBackend = RemindersBackend.googleCalendar
    public var backupEnabled = true
    public var backupFolder = SettingsSnapshot.defaultBackupFolder
    /// Proactive (Settings → Proactive): morning brief, nudges, quiet hours. Times are minutes after midnight.
    public var proactiveBriefEnabled = true
    public var proactiveBriefMinutes = 8 * 60
    public var proactiveSpeak = false
    public var proactiveNudges = true
    public var proactiveMaxNudgesPerHour = 3
    public var proactiveQuietStart = 22 * 60
    public var proactiveQuietEnd = 7 * 60
    public var proactiveMemoryReview = true
    /// Labs: still in development, off until the owner turns them on.
    public var labsComputerControl = false
    public var labsShellAndCode = false
    public var labsWhatsAppSend = false
    public var labsGmail = false
    public var labsFileDelete = false
    public var labsProactive = false
    /// Talking over Omi while it plays through the laptop speakers (needs echo cancellation). Headphones always work.
    public var labsSpeakerBargeIn = false
    public var featureFlags = FeatureFlags()

    public init() {}

    public static let defaults = SettingsSnapshot()

    /// The assistant's name, trimmed; "Omi" when empty.
    /// Premium-only settings off for a plan without them (wake word, morning brief and nudges, chosen voices, talking
    /// over Omi on speakers, Polished dictation).
    public func gated(allowing features: Set<String>) -> SettingsSnapshot {
        var s = self
        if !features.contains("wake_word") { s.wakeHeyEnabled = false; s.wakePlainEnabled = false }
        if !features.contains("proactive") { s.proactiveBriefEnabled = false; s.proactiveNudges = false; s.labsProactive = false }
        if !features.contains("extra_voices") { s.ttsVoiceEnglish = ""; s.ttsVoiceHinglish = "" }
        if !features.contains("speaker_bargein") { s.labsSpeakerBargeIn = false }
        if !features.contains("polished_dictation"), s.dictationLevel == .polished { s.dictationLevel = .balanced }
        return s
    }

    /// The level dictation actually uses (the older on/off polish switch off means fast).
    public var effectiveDictationLevel: DictationLevel { dictationPolish ? dictationLevel : .fast }

    public var assistantDisplayName: String {
        let t = assistantName.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? Self.defaultAssistantName : t
    }

    /// Effective flag: the `ff.*` value combined with the user-facing setting it depends on.
    public func isEnabled(_ flag: FeatureFlag) -> Bool {
        guard featureFlags[flag] else { return false }
        switch flag {
        case .bargeIn: return bargeIn
        case .wakePlainOmi: return wakePlainEnabled
        case .voiceID: return voiceIDEnabled
        case .meetingNotes: return meetingsMode != .never
        case .clipboardHistory: return clipboardEnabled
        case .timeline: return timelineEnabled
        case .visionFallback: return !privacyLocalOnly
        case .speculativeLLM, .dryRunRiskyTools, .appleOnDeviceModel: return true
        }
    }

    // MARK: Field table (single mapping used for defaults, export and import)

    struct Field: Sendable {
        let key: String
        let read: @Sendable (SettingsSnapshot) -> SettingValue
        /// Returns false if the value has the wrong type.
        let write: @Sendable (inout SettingsSnapshot, SettingValue) -> Bool
    }

    private static func field<T: SettingValueConvertible>(
        _ key: String, _ path: WritableKeyPath<SettingsSnapshot, T> & Sendable
    ) -> Field {
        Field(
            key: key,
            read: { $0[keyPath: path].settingValue },
            write: { snapshot, value in
                guard let typed = T(settingValue: value) else { return false }
                snapshot[keyPath: path] = typed
                return true
            })
    }

    private static func flagField(_ flag: FeatureFlag) -> Field {
        Field(
            key: flag.key,
            read: { .bool($0.featureFlags[flag]) },
            write: { snapshot, value in
                guard let typed = Bool(settingValue: value) else { return false }
                snapshot.featureFlags[flag] = typed
                return true
            })
    }

    static let fields: [Field] = {
        typealias K = SettingsKeys
        let base: [Field] = [
            field(K.ownerName, \.ownerName),
            field(K.assistantName, \.assistantName),
            field(K.analyticsConsent, \.analyticsConsent),
            field(K.appearance, \.appearance),
            field(K.quietMode, \.quietMode),
            field(K.launchAtLogin, \.launchAtLogin),
            field(K.omiKey, \.omiKey),
            field(K.replyStyle, \.replyStyle),
            field(K.followUpSeconds, \.followUpSeconds),
            field(K.ttsVoiceEnglish, \.ttsVoiceEnglish),
            field(K.ttsVoiceHinglish, \.ttsVoiceHinglish),
            field(K.voiceRate, \.voiceRate),
            field(K.voicePhononExpressiveness, \.voicePhononExpressiveness),
            field(K.voicePocketExpressiveness, \.voicePocketExpressiveness),
            field(K.voiceSupertonicSteps, \.voiceSupertonicSteps),
            field(K.earconVolume, \.earconVolume),
            field(K.bargeIn, \.bargeIn),
            field(K.listeningMode, \.listeningMode),
            field(K.echoCancellation, \.echoCancellation),
            field(K.voiceLabEnabled, \.voiceLabEnabled),
            field(K.wakeMic, \.wakeMic),
            field(K.useAirPodsMicWhileActive, \.useAirPodsMicWhileActive),
            field(K.wakeHeyEnabled, \.wakeHeyEnabled),
            field(K.wakePlainEnabled, \.wakePlainEnabled),
            field(K.wakeHeySensitivity, \.wakeHeySensitivity),
            field(K.wakePlainSensitivity, \.wakePlainSensitivity),
            field(K.voiceIDEnabled, \.voiceIDEnabled),
            field(K.gestureKey, \.gestureKey),
            field(K.doubleTapWindowMs, \.doubleTapWindowMs),
            field(K.fasterSingleTap, \.fasterSingleTap),
            field(K.pasteDelayMs, \.pasteDelayMs),
            field(K.asrCloudFallback, \.asrCloudFallback),
            field(K.dictationPolish, \.dictationPolish),
            field(K.dictationHindiScript, \.dictationHindiScript),
            field(K.dictationLearn, \.dictationLearnFromDictation),
            field(K.dictationLevel, \.dictationLevel),
            field(K.dictationTone, \.dictationTone),
            field(K.llmDailyCapINR, \.llmDailyCapINR),
            field(K.llmTaskCapINR, \.llmTaskCapINR),
            field(K.llmFxINRperUSD, \.llmFxINRperUSD),
            field(K.llmUseRecommendedRouting, \.llmUseRecommendedRouting),
            field(K.privacyLocalOnly, \.privacyLocalOnly),
            field(K.privacyDebugPayloads, \.privacyDebugPayloads),
            field(K.privacyErrorReports, \.privacyErrorReports),
            field(K.privacyErrorReportsEndpoint, \.privacyErrorReportsEndpoint),
            field(K.memoryEnabled, \.memoryEnabled),
            field(K.memoryTranscriptRetentionDays, \.memoryTranscriptRetentionDays),
            field(K.timelineEnabled, \.timelineEnabled),
            field(K.timelineRetentionDays, \.timelineRetentionDays),
            field(K.clipboardEnabled, \.clipboardEnabled),
            field(K.clipboardRetentionDays, \.clipboardRetentionDays),
            field(K.meetingsMode, \.meetingsMode),
            field(K.whatsappOpenChatsForSummary, \.whatsappOpenChatsForSummary),
            field(K.devBranchSafety, \.devBranchSafety),
            field(K.devCodingEngine, \.devCodingEngine),
            field(K.remindersBackend, \.remindersBackend),
            field(K.backupEnabled, \.backupEnabled),
            field(K.backupFolder, \.backupFolder),
            field(K.proactiveBriefEnabled, \.proactiveBriefEnabled),
            field(K.proactiveBriefMinutes, \.proactiveBriefMinutes),
            field(K.proactiveSpeak, \.proactiveSpeak),
            field(K.proactiveNudges, \.proactiveNudges),
            field(K.proactiveMaxNudgesPerHour, \.proactiveMaxNudgesPerHour),
            field(K.proactiveQuietStart, \.proactiveQuietStart),
            field(K.proactiveQuietEnd, \.proactiveQuietEnd),
            field(K.proactiveMemoryReview, \.proactiveMemoryReview),
            field(K.labsComputerControl, \.labsComputerControl),
            field(K.labsShellAndCode, \.labsShellAndCode),
            field(K.labsWhatsAppSend, \.labsWhatsAppSend),
            field(K.labsGmail, \.labsGmail),
            field(K.labsFileDelete, \.labsFileDelete),
            field(K.labsProactive, \.labsProactive),
            field(K.labsSpeakerBargeIn, \.labsSpeakerBargeIn),
        ]
        return base + FeatureFlag.allCases.map(flagField)
    }()

    private static let fieldsByKey: [String: Field] = Dictionary(
        uniqueKeysWithValues: fields.map { ($0.key, $0) })

    /// All values keyed by settings key.
    public var values: [String: SettingValue] {
        Dictionary(uniqueKeysWithValues: Self.fields.map { ($0.key, $0.read(self)) })
    }

    /// Value for one key (nil for unknown keys).
    public func value(forKey key: String) -> SettingValue? {
        Self.fieldsByKey[key]?.read(self)
    }

    /// Sets one key. Returns false for unknown keys or values of the wrong type.
    @discardableResult
    public mutating func setValue(_ value: SettingValue, forKey key: String) -> Bool {
        guard let field = Self.fieldsByKey[key] else { return false }
        return field.write(&self, value)
    }

    /// Builds a snapshot from a value lookup; missing or invalid values keep their defaults.
    public static func load(_ lookup: (String) -> SettingValue?) -> SettingsSnapshot {
        var snapshot = SettingsSnapshot()
        for field in fields {
            if let value = lookup(field.key) { _ = field.write(&snapshot, value) }
        }
        return snapshot
    }
}

// MARK: - Export / import

/// JSON document for Settings → General → Export. Never contains secrets (they live in the Keychain).
public struct SettingsExport: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var settings: [String: SettingValue]

    public init(snapshot: SettingsSnapshot) {
        schemaVersion = SettingsSnapshot.currentSchemaVersion
        settings = snapshot.values.filter { !SettingsKeys.looksSecret($0.key) }
    }

    public func jsonData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> SettingsExport {
        try JSONDecoder().decode(SettingsExport.self, from: data)
    }
}

/// A renamed key, applied when stored `settings.schemaVersion` is below `version`.
public struct SettingsKeyRename: Sendable, Equatable {
    public let from: String
    public let to: String
    public let version: Int

    public init(from: String, to: String, version: Int) {
        self.from = from
        self.to = to
        self.version = version
    }
}

public enum SettingsMigrations {
    /// Append-only list of key renames. Empty at schema version 1.
    public static let renames: [SettingsKeyRename] = []
    /// Keys whose stored value is cleared once when upgrading past `version`, so a changed default applies to
    /// existing installs too. v2 (Nument 1.1): wake word, echo cancellation and voice ID moved to Labs (off);
    /// learning words from dictation turned on.
    public static let resets: [(version: Int, keys: [String])] = [
        (2, [SettingsKeys.wakeHeyEnabled, SettingsKeys.wakePlainEnabled, SettingsKeys.echoCancellation,
             SettingsKeys.voiceIDEnabled, SettingsKeys.dictationLearn]),
    ]
}

// MARK: - Store

/// Observable settings backed by the `com.nument.app` defaults suite. Main-actor only; actors get `snapshot`.
@MainActor
@Observable
public final class SettingsStore {
    /// The stored values, before plan gating. Mutate through `update(_:)`.
    public private(set) var raw: SettingsSnapshot
    /// Features of the signed-in plan (nil = everything: admin, dev builds, tests).
    public private(set) var planFeatures: Set<String>?
    /// Current values as the app should use them: Premium-only settings read as off on Free, without touching what
    /// the owner chose (it comes back when Premium does).
    public var snapshot: SettingsSnapshot { planFeatures.map { raw.gated(allowing: $0) } ?? raw }

    public func applyPlan(_ features: Set<String>?) {
        if planFeatures != features { planFeatures = features }
    }

    @ObservationIgnored private let defaults: UserDefaults

    /// - Parameters:
    ///   - defaults: Defaults to `UserDefaults(suiteName: "com.nument.app")`.
    ///   - renames: Key renames to migrate (tests inject their own).
    public init(
        defaults: UserDefaults? = nil, schemaVersion: Int = SettingsSnapshot.currentSchemaVersion,
        renames: [SettingsKeyRename] = SettingsMigrations.renames
    ) {
        let store = defaults ?? OmiIdentifiers.defaults
        self.defaults = store
        Self.migrate(store, to: schemaVersion, renames: renames)
        raw = Self.read(store)
    }

    public var featureFlags: FeatureFlags { snapshot.featureFlags }

    public func isEnabled(_ flag: FeatureFlag) -> Bool { snapshot.isEnabled(flag) }

    /// Applies a change and persists only the keys that changed.
    public func update(_ change: (inout SettingsSnapshot) -> Void) {
        var next = raw
        change(&next)
        guard next != raw else { return }
        let old = raw.values
        for (key, value) in next.values where old[key] != value {
            defaults.set(value.defaultsValue, forKey: key)
        }
        raw = next
    }

    /// Re-reads defaults (e.g. after `defaults write` from Terminal).
    public func reload() {
        let fresh = Self.read(defaults)
        if fresh != raw { raw = fresh }
    }

    /// Removes every stored value so defaults apply again.
    public func resetAll() {
        for key in SettingsKeys.all { defaults.removeObject(forKey: key) }
        reload()
    }

    public func exportJSON() throws -> Data {
        try SettingsExport(snapshot: raw).jsonData()
    }

    /// Imports an export. Unknown keys, secret-looking keys and wrongly typed values are skipped.
    /// Returns the keys that were skipped.
    @discardableResult
    public func importJSON(_ data: Data) throws -> [String] {
        let export = try SettingsExport.decode(data)
        var skipped: [String] = []
        update { snapshot in
            for (key, value) in export.settings.sorted(by: { $0.key < $1.key }) {
                if SettingsKeys.looksSecret(key) || !snapshot.setValue(value, forKey: key) {
                    skipped.append(key)
                }
            }
        }
        return skipped
    }

    // MARK: Private

    private static func read(_ defaults: UserDefaults) -> SettingsSnapshot {
        SettingsSnapshot.load { key in
            defaults.object(forKey: key).flatMap(SettingValue.init(defaultsValue:))
        }
    }

    private static func migrate(_ defaults: UserDefaults, to version: Int, renames: [SettingsKeyRename]) {
        let stored = defaults.object(forKey: SettingsKeys.schemaVersion) as? Int ?? 0
        guard stored < version else { return }
        for rename in renames where rename.version > stored && rename.version <= version {
            if let value = defaults.object(forKey: rename.from) {
                if defaults.object(forKey: rename.to) == nil {
                    defaults.set(value, forKey: rename.to)
                }
                defaults.removeObject(forKey: rename.from)
            }
        }
        // Fresh installs (no stored version) have nothing to reset.
        if stored > 0 {
            for reset in SettingsMigrations.resets where reset.version > stored && reset.version <= version {
                for key in reset.keys { defaults.removeObject(forKey: key) }
            }
        }
        defaults.set(version, forKey: SettingsKeys.schemaVersion)
    }
}
