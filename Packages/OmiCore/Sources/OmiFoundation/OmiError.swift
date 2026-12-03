import Foundation

/// Permissions Omi can need (Step 3.8). Each maps to a `PERM-00x` error code.
public enum PermissionKind: String, CaseIterable, Sendable, Codable {
    case microphone, accessibility, inputMonitoring, automation, contacts, calendars, screenRecording, audioCapture,
        speechRecognition

    /// Name as shown in System Settings.
    public var displayName: String {
        switch self {
        case .microphone: return "Microphone"
        case .accessibility: return "Accessibility"
        case .inputMonitoring: return "Input Monitoring"
        case .automation: return "Automation"
        case .contacts: return "Contacts"
        case .calendars: return "Calendars"
        case .screenRecording: return "Screen Recording"
        case .audioCapture: return "audio recording"
        case .speechRecognition: return "Speech Recognition"
        }
    }

    /// What Omi can do with it (completes "Turn on X for Omi to …").
    public var ability: String {
        switch self {
        case .microphone: return "hear you"
        case .accessibility: return "type and use apps for you"
        case .inputMonitoring: return "notice the Control key"
        case .automation: return "control that app"
        case .contacts: return "find people by name"
        case .calendars: return "set reminders"
        case .screenRecording: return "see your screen"
        case .audioCapture: return "take meeting notes"
        case .speechRecognition: return "show your words as you speak"
        }
    }

    /// System Settings deep link (🔬 verify each on macOS 26).
    public var settingsURL: String {
        let base = "x-apple.systempreferences:com.apple.preference.security?"
        switch self {
        case .microphone: return base + "Privacy_Microphone"
        case .accessibility: return base + "Privacy_Accessibility"
        case .inputMonitoring: return base + "Privacy_ListenEvent"
        case .automation: return base + "Privacy_Automation"
        case .contacts: return base + "Privacy_Contacts"
        case .calendars: return base + "Privacy_Calendars"
        case .screenRecording: return base + "Privacy_ScreenCapture"
        case .audioCapture: return base + "Privacy_AudioCapture"
        case .speechRecognition: return base + "Privacy_SpeechRecognition"
        }
    }

    public var errorCode: OmiError.Code {
        switch self {
        case .microphone: return .permMicrophone
        case .accessibility: return .permAccessibility
        case .inputMonitoring: return .permInputMonitoring
        case .automation: return .permAutomation
        case .contacts: return .permContacts
        case .calendars: return .permCalendars
        case .screenRecording: return .permScreenRecording
        case .audioCapture: return .permAudioCapture
        case .speechRecognition: return .permSpeechRecognition
        }
    }
}

/// The one error type (Step 3.3, Appendix F). Codes are stable strings; never renumber.
public struct OmiError: Error, Sendable, Equatable, CustomStringConvertible {
    public enum Code: String, CaseIterable, Sendable, Codable {
        case micUnavailable = "AUD-001"
        case audioDeviceLost = "AUD-002"
        case permMicrophone = "PERM-001"
        case permAccessibility = "PERM-002"
        case permInputMonitoring = "PERM-003"
        case permAutomation = "PERM-004"
        case permContacts = "PERM-005"
        case permCalendars = "PERM-006"
        case permScreenRecording = "PERM-007"
        case permAudioCapture = "PERM-008"
        case permSpeechRecognition = "PERM-009"
        case wakeModelMissing = "WAK-001"
        case asrModelLoadFailed = "ASR-001"
        case transcriptionFailed = "ASR-002"
        case voiceFailed = "TTS-001"
        case llmAuthFailed = "LLM-001"
        case llmRateLimited = "LLM-002"
        case llmTimeout = "LLM-003"
        case offline = "LLM-004"
        case costCapReached = "LLM-005"
        case providerNotSet = "LLM-006"
        case providerMisconfigured = "LLM-007"
        case neverSendContent = "PRV-001"
        case appNotAvailable = "TOOL-001"
        case uiElementNotFound = "TOOL-002"
        case verificationFailed = "TOOL-003"
        case whatsAppUIChanged = "WA-001"
        case chromeNotConnected = "CHR-001"
        case googleSignInNeeded = "GGL-001"
        case googleAPIBlocked = "GGL-002"
        case shellRefused = "SH-001"
        case shellTimeout = "SH-002"
        case claudeCodeNotReady = "CC-001"
        case memoryIndexRebuilding = "MEM-001"
        case databaseRestored = "DB-001"
        case databaseReset = "DB-002"
        case backupFailed = "BKP-001"
        case keychainFailed = "SEC-001"
        /// Nument (managed AI): today's allowance is used up (proxy 402 daily_limit).
        case dailyLimitReached = "NUM-001"
        /// Nument's overall budget for today is spent (proxy 503 global_budget).
        case numentAtCapacity = "NUM-002"
        /// The tester's access was revoked or the device token is no longer valid (401/403).
        case accessEnded = "NUM-003"
        /// The owner's plan doesn't include this (proxy 402 premium_required).
        case premiumRequired = "NUM-004"
        /// This month's allowance is used up (proxy 402 monthly_limit).
        case monthlyLimitReached = "NUM-005"
        case internalError = "INT-001"

        /// Whether trying the same thing again later can succeed.
        public var retryable: Bool {
            switch self {
            case .audioDeviceLost, .asrModelLoadFailed, .transcriptionFailed, .voiceFailed, .llmRateLimited,
                .llmTimeout, .offline, .verificationFailed, .chromeNotConnected, .memoryIndexRebuilding,
                .backupFailed, .internalError:
                return true
            default:
                return false
            }
        }

        /// Silent codes fall back quietly; the UI shows nothing (TTS → text only, recall → keyword search).
        public var isSilent: Bool {
            self == .voiceFailed || self == .memoryIndexRebuilding
        }

        /// The permission behind a `PERM-00x` code.
        public var permission: PermissionKind? {
            PermissionKind.allCases.first { $0.errorCode == self }
        }

        /// Plain sentence + what to do (Appendix K). `context` fills `{App}`, `{thing}`, `{reason}`, `{permission}`.
        public func userMessage(_ context: [String: String] = [:]) -> String {
            func value(_ key: String, _ fallback: String) -> String {
                if let v = context[key], !v.isEmpty { return v }
                return fallback
            }
            if let permission {
                let name = value("permission", permission.displayName)
                let ability = permission == .automation ? "control \(value("app", "that app"))" : permission.ability
                return "Turn on \(name) for Nument to \(ability)."
            }
            switch self {
            case .micUnavailable:
                return "I can't hear you, no microphone is available. Check Settings → Voice → Microphone."
            case .audioDeviceLost: return "Audio device changed. Try again."
            case .wakeModelMissing: return "Wake word is off until its model downloads."
            case .asrModelLoadFailed: return "Speech recognition is restarting. Try again in a moment."
            case .transcriptionFailed: return "I didn't catch that. Try again?"
            case .voiceFailed: return "Text only for this reply."
            case .llmAuthFailed: return "You're signed out of Nument. Sign in again from the menu bar icon."
            case .providerNotSet: return "Sign in to Nument to use me. Open the menu bar icon to finish setup."
            case .providerMisconfigured: return "Nument's AI service had a problem with that. Try again in a minute."
            case .dailyLimitReached: return "You've used today's Nument allowance. It resets at 12:00 AM."
            case .numentAtCapacity: return "Nument is at capacity today. Try again later."
            case .premiumRequired: return "That's part of Nument Premium. The details are in Settings, Plan."
            case .monthlyLimitReached:
                return "You've used this month's Nument allowance. Dictation still works, and Premium has a bigger allowance."
            case .accessEnded: return "Your access to Nument has ended. Contact the Nument team."
            case .llmRateLimited: return "The AI service is busy. Try again in a minute."
            case .llmTimeout: return "That took too long. Try again?"
            case .offline: return "You're offline. I can still do local things like apps, music and dictation."
            case .costCapReached:
                return "Today's AI budget is used up. I can still do local things like apps, music and dictation."
            case .neverSendContent: return "That chat is private in your settings, so I won't read it."
            case .appNotAvailable: return "\(value("app", "That app")) isn't open. Open it?"
            case .uiElementNotFound:
                return "I couldn't find \(value("thing", "that")) in \(value("app", "the app"))."
            case .verificationFailed: return "I did it, but couldn't confirm it worked. Want me to check?"
            case .whatsAppUIChanged:
                return "WhatsApp looks different after an update. I've noted it; sending by link instead."
            case .chromeNotConnected: return "Chrome isn't connected in that profile. Settings → Chrome."
            case .googleSignInNeeded: return "Sign in to Google again in Settings → Google."
            case .googleAPIBlocked: return "Your college account blocks API access, so I'll use Gmail in Chrome."
            case .shellRefused: return "I won't run that, it could damage your Mac."
            case .shellTimeout:
                return "That command is still running after a minute. Keep it going in the background?"
            case .claudeCodeNotReady: return "Claude Code isn't ready. Run `claude` once in Terminal."
            case .memoryIndexRebuilding: return "Memory search is rebuilding. Results may be less precise."
            case .databaseRestored: return "I had to restore my memory from yesterday's backup."
            case .databaseReset: return "My memory file was damaged and no backup was found, so I started fresh."
            case .backupFailed: return "Backup failed: \(value("reason", "unknown reason")). I'll retry tonight."
            case .keychainFailed: return "I couldn't reach the Keychain. Unlock your Mac and try again."
            case .internalError: return "That didn't work. Try again?"
            case .permMicrophone, .permAccessibility, .permInputMonitoring, .permAutomation, .permContacts,
                .permCalendars, .permScreenRecording, .permAudioCapture, .permSpeechRecognition:
                return "Turn on the permission for Nument in System Settings."
            }
        }
    }

    public let code: Code
    /// Developer detail, never shown raw to the user and logged only as private.
    public let underlying: String?
    /// Values for message placeholders (`app`, `thing`, `reason`, `permission`).
    public let context: [String: String]

    public init(_ code: Code, underlying: String? = nil, context: [String: String] = [:]) {
        self.code = code
        self.underlying = underlying
        self.context = context
    }

    public init(_ code: Code, underlying error: any Error, context: [String: String] = [:]) {
        self.init(code, underlying: String(describing: error), context: context)
    }

    public static func permission(_ kind: PermissionKind, app: String? = nil) -> OmiError {
        OmiError(kind.errorCode, context: app.map { ["app": $0] } ?? [:])
    }

    public var isRetryable: Bool { code.retryable }
    public var isSilent: Bool { code.isSilent }
    public var userMessage: String { code.userMessage(context) }

    /// Code only — safe for logs.
    public var description: String { "OmiError(\(code.rawValue))" }

    /// Wraps any error: passes `OmiError` through, maps cancellation and URL errors, else `INT-001`.
    public static func wrap(_ error: any Error, default code: Code = .internalError) -> OmiError {
        if let omi = error as? OmiError { return omi }
        if let url = error as? URLError {
            switch url.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                return OmiError(.offline, underlying: url)
            case .timedOut: return OmiError(.llmTimeout, underlying: url)
            default: break
            }
        }
        return OmiError(code, underlying: error)
    }
}
