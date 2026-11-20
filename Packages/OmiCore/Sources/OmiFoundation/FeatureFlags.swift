import Foundation

/// Feature flags (Step 3.5). Stored as `ff.<rawValue>` in the defaults suite, e.g.
/// `defaults write com.voicely.omi ff.speculativeLLM -bool YES`.
public enum FeatureFlag: String, CaseIterable, Sendable, Codable {
    case speculativeLLM
    case bargeIn
    case wakePlainOmi
    case voiceID
    case meetingNotes
    case clipboardHistory
    case timeline
    case dryRunRiskyTools
    case visionFallback
    case appleOnDeviceModel

    public var key: String { "ff.\(rawValue)" }

    public var defaultValue: Bool {
        switch self {
        case .speculativeLLM, .dryRunRiskyTools, .appleOnDeviceModel: return false
        case .bargeIn, .wakePlainOmi, .voiceID, .meetingNotes, .clipboardHistory, .timeline, .visionFallback:
            return true
        }
    }
}

/// Raw flag values as stored (debug overrides). Use `SettingsSnapshot.isEnabled(_:)` for the effective value,
/// which also respects the matching user setting.
public struct FeatureFlags: Sendable, Equatable, Codable {
    private var values: [FeatureFlag: Bool]

    public init(_ overrides: [FeatureFlag: Bool] = [:]) {
        values = overrides.filter { $0.value != $0.key.defaultValue }
    }

    public static let defaults = FeatureFlags()

    public subscript(flag: FeatureFlag) -> Bool {
        get { values[flag] ?? flag.defaultValue }
        set { values[flag] = newValue == flag.defaultValue ? nil : newValue }
    }

    public var enabled: Set<FeatureFlag> {
        Set(FeatureFlag.allCases.filter { self[$0] })
    }
}
