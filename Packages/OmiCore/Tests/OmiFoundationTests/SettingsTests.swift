import Foundation
import Testing
@testable import OmiFoundation

/// A throwaway defaults suite per test.
final class TestDefaults {
    let name = "com.voicely.omi.tests.\(UUID().uuidString)"
    let defaults: UserDefaults

    init() throws {
        defaults = try #require(UserDefaults(suiteName: name))
    }

    deinit {
        defaults.removePersistentDomain(forName: name)
    }
}

@MainActor
@Suite struct SettingsTests {
    @Test func defaultsMatchAppendixE() throws {
        let td = try TestDefaults()
        let s = SettingsStore(defaults: td.defaults).snapshot
        #expect(s == SettingsSnapshot.defaults)
        #expect(s.followUpSeconds == 8)
        #expect(s.voiceRate == 1.05)
        #expect(s.wakeMic == "builtIn")
        #expect(s.doubleTapWindowMs == 250)
        #expect(s.llmDailyCapINR == 50 && s.llmTaskCapINR == 5 && s.llmFxINRperUSD == 88)
        #expect(s.memoryTranscriptRetentionDays == 90)
        #expect(s.timelineRetentionDays == 30 && s.clipboardRetentionDays == 7)
        #expect(s.gestureKey == .control && s.replyStyle == .speakAndShow && s.meetingsMode == .ask)
        #expect(s.remindersBackend == .googleCalendar && s.dictationHindiScript == .roman)
        #expect(td.defaults.integer(forKey: SettingsKeys.schemaVersion) == SettingsSnapshot.currentSchemaVersion)
    }

    @Test func keysAreUniqueAndIncludeFlags() {
        let keys = SettingsKeys.all
        #expect(Set(keys).count == keys.count)
        #expect(keys.contains("ff.speculativeLLM"))
        #expect(keys.contains("wake.plain.sensitivity"))
        #expect(keys.count == 71 + FeatureFlag.allCases.count)   // +assistantName, +analyticsConsent, +omiKey, +3 per-voice options, +8 proactive, +listening mode, +voice lab, +codingEngine, +2 error reports
        #expect(keys.contains("privacy.errorReports") && SettingsSnapshot().privacyErrorReports == false)
        #expect(SettingsSnapshot().privacyErrorReportsEndpoint.isEmpty)
        #expect(keys.contains("proactive.brief.minutes"))
    }

    @Test func roundTripThroughDefaults() throws {
        let td = try TestDefaults()
        let store = SettingsStore(defaults: td.defaults)
        store.update {
            $0.ownerName = "Abhi"
            $0.appearance = .dark
            $0.followUpSeconds = 12
            $0.voiceRate = 1.2
            $0.gestureKey = .rightOption
            $0.featureFlags[.speculativeLLM] = true
            $0.backupFolder = "/tmp/backups"
        }
        let reopened = SettingsStore(defaults: td.defaults).snapshot
        #expect(reopened == store.snapshot)
        #expect(reopened.ownerName == "Abhi")
        #expect(reopened.appearance == .dark)
        #expect(reopened.featureFlags[.speculativeLLM])
        // Only changed keys are written.
        #expect(td.defaults.object(forKey: SettingsKeys.quietMode) == nil)
        #expect(td.defaults.string(forKey: SettingsKeys.appearance) == "dark")
    }

    @Test func externalDefaultsWriteIsPickedUp() throws {
        let td = try TestDefaults()
        let store = SettingsStore(defaults: td.defaults)
        #expect(!store.isEnabled(.speculativeLLM))
        td.defaults.set(true, forKey: "ff.speculativeLLM")  // like `defaults write … -bool YES`
        td.defaults.set("7", forKey: SettingsKeys.followUpSeconds)  // strings are coerced
        td.defaults.set("purple", forKey: SettingsKeys.appearance)  // invalid → default
        store.reload()
        #expect(store.isEnabled(.speculativeLLM))
        #expect(store.snapshot.followUpSeconds == 7)
        #expect(store.snapshot.appearance == .system)
    }

    @Test func exportExcludesSecretsAndImportRoundTrips() throws {
        let td = try TestDefaults()
        td.defaults.set("sk-live-123", forKey: "provider.et-openai.apiKey")
        td.defaults.set("tok", forKey: "bridge.token")
        let store = SettingsStore(defaults: td.defaults)
        store.update {
            $0.ownerName = "Abhi"
            $0.clipboardRetentionDays = 3
            $0.featureFlags[.dryRunRiskyTools] = true
        }
        let data = try store.exportJSON()
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(!json.contains("sk-live-123"))
        #expect(!json.contains("apiKey"))
        #expect(!json.contains("bridge.token"))
        #expect(json.contains("\"owner.name\" : \"Abhi\""))

        let other = try TestDefaults()
        let imported = SettingsStore(defaults: other.defaults)
        let skipped = try imported.importJSON(data)
        #expect(skipped.isEmpty)
        #expect(imported.snapshot == store.snapshot)
    }

    @Test func importSkipsUnknownSecretAndMistypedKeys() throws {
        let td = try TestDefaults()
        let store = SettingsStore(defaults: td.defaults)
        let payload = """
            {"schemaVersion": 1, "settings": {
              "ui.followUpSeconds": 10, "voice.rate": 1, "ui.quietMode": "yes",
              "ui.appearance": 3, "made.up": true, "provider.x.apiKey": "secret"
            }}
            """
        let skipped = try store.importJSON(Data(payload.utf8))
        #expect(Set(skipped) == ["ui.appearance", "made.up", "provider.x.apiKey"])
        #expect(store.snapshot.followUpSeconds == 10)
        #expect(store.snapshot.voiceRate == 1.0)
        #expect(store.snapshot.quietMode)
        #expect(td.defaults.object(forKey: "provider.x.apiKey") == nil)
    }

    @Test func renamedKeysMigrate() throws {
        let td = try TestDefaults()
        td.defaults.set("Old Name", forKey: "owner.displayName")
        td.defaults.set(0, forKey: SettingsKeys.schemaVersion)
        let store = SettingsStore(
            defaults: td.defaults, schemaVersion: 2,
            renames: [SettingsKeyRename(from: "owner.displayName", to: SettingsKeys.ownerName, version: 2)])
        #expect(store.snapshot.ownerName == "Old Name")
        #expect(td.defaults.object(forKey: "owner.displayName") == nil)
        #expect(td.defaults.integer(forKey: SettingsKeys.schemaVersion) == 2)
    }

    @Test func v2MovesUnfinishedVoiceFeaturesToLabs() throws {
        let td = try TestDefaults()
        td.defaults.set(1, forKey: SettingsKeys.schemaVersion)
        td.defaults.set(true, forKey: SettingsKeys.wakeHeyEnabled)
        td.defaults.set(true, forKey: SettingsKeys.echoCancellation)
        td.defaults.set(true, forKey: SettingsKeys.quietMode)
        let store = SettingsStore(defaults: td.defaults)
        #expect(!store.snapshot.wakeHeyEnabled)
        #expect(!store.snapshot.echoCancellation)
        #expect(store.snapshot.quietMode)          // untouched keys keep the owner's choice
        #expect(store.snapshot.dictationLearnFromDictation)
        #expect(!store.snapshot.labsComputerControl)
        // Choices made after the upgrade stick.
        store.update { $0.wakeHeyEnabled = true }
        #expect(SettingsStore(defaults: td.defaults).snapshot.wakeHeyEnabled)
    }

    @Test func resetAllRestoresDefaults() throws {
        let td = try TestDefaults()
        let store = SettingsStore(defaults: td.defaults)
        store.update { $0.quietMode = true }
        store.resetAll()
        #expect(store.snapshot == .defaults)
    }

    @Test func snapshotIsSendableAcrossActors() async throws {
        let td = try TestDefaults()
        let store = SettingsStore(defaults: td.defaults)
        store.update { $0.pasteDelayMs = 120 }
        let snapshot = store.snapshot
        let value = await Task.detached { snapshot.pasteDelayMs }.value
        #expect(value == 120)
    }
}

@Suite struct FeatureFlagTests {
    @Test func defaultsAndEffectiveValues() {
        var s = SettingsSnapshot()
        #expect(!s.isEnabled(.speculativeLLM))
        #expect(!s.isEnabled(.appleOnDeviceModel))
        #expect(s.isEnabled(.bargeIn))
        s.bargeIn = false
        #expect(!s.isEnabled(.bargeIn))  // user setting wins over the flag
        s.meetingsMode = .never
        #expect(!s.isEnabled(.meetingNotes))
        s.clipboardEnabled = false
        #expect(!s.isEnabled(.clipboardHistory))
        s.featureFlags[.timeline] = false
        #expect(!s.isEnabled(.timeline))
    }

    @Test func flagsEqualityIgnoresExplicitDefaults() {
        var a = FeatureFlags()
        a[.bargeIn] = true
        #expect(a == FeatureFlags())
        #expect(FeatureFlags([.speculativeLLM: true]).enabled.contains(.speculativeLLM))
    }
}
