import Foundation
import OmiAccount
import OmiFoundation
import Sparkle

/// In-app updates (Sparkle 2). Checks once a day on its own; the tester clicks Update to install (no silent installs).
/// Feed: SUFeedURL in Info.plist (api.nument.in/v1/updates/appcast.xml), or the configured API base for test servers.
/// Updates are EdDSA-signed with the key whose public half is SUPublicEDKey.
@MainActor
final class Updater {
    private let delegate = UpdaterDelegate()
    private let controller: SPUStandardUpdaterController?

    init() {
        // Dev builds outside /Applications, demo runs and tests don't check for updates.
        let enabled = Bundle.main.bundlePath.hasSuffix(".app") && ProcessInfo.processInfo.environment["OMI_DEMO_STATE"] == nil
            && Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") != nil
        controller = enabled ? SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: delegate, userDriverDelegate: nil) : nil
        if let updater = controller?.updater {
            updater.automaticallyChecksForUpdates = true
            updater.automaticallyDownloadsUpdates = false
            updater.updateCheckInterval = 24 * 3600
        }
        Self.recordInstalledUpdate()
    }

    var canCheck: Bool { controller?.updater.canCheckForUpdates ?? false }

    /// Menu / Settings: "Check for Updates…" (shows Sparkle's window, the tester decides).
    func checkForUpdates() {
        Telemetry.record("update_check", ["manual": true])
        controller?.checkForUpdates(nil)
    }

    private static let lastVersionKey = "updates.lastRunVersion"

    /// First launch of a new version: `update_installed` (from → to). Recorded once analytics is on.
    static func recordInstalledUpdate() {
        let info = Bundle.main.infoDictionary
        let current = "\(info?["CFBundleShortVersionString"] as? String ?? "0") (\(info?["CFBundleVersion"] as? String ?? "0"))"
        let d = OmiIdentifiers.defaults
        let last = d.string(forKey: lastVersionKey)
        if let last, last != current { pendingInstalled = ["from": .string(last), "to": .string(current)] }
        d.set(current, forKey: lastVersionKey)
    }

    /// Held until the analytics sink is installed (after the access check at launch).
    static var pendingInstalled: [String: TelemetryValue]?

    static func flushPendingEvents() {
        guard let p = pendingInstalled, Telemetry.isInstalled else { return }
        Telemetry.record("update_installed", p)
        pendingInstalled = nil
    }
}

/// Sparkle calls these on the main thread; they only record analytics (thread-safe), so they're nonisolated.
final class UpdaterDelegate: NSObject, SPUUpdaterDelegate, @unchecked Sendable {
    nonisolated func feedURLString(for updater: SPUUpdater) -> String? {
        NumentAccount.config.appcast.absoluteString
    }

    nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        Telemetry.record("update_check", ["result": "found", "version": .string(item.displayVersionString)])
    }

    nonisolated func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        Telemetry.record("update_check", ["result": "none"])
    }

    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        Telemetry.record("update_install_started", ["version": .string(item.displayVersionString)])
    }

    nonisolated func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        Telemetry.record("update_check", ["result": "error", "code": .int((error as NSError).code)])
    }
}
