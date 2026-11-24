import AppKit
import Foundation
import OmiFoundation
import OmiTools
import OmiUI

/// Chrome integration setup: native-messaging host manifest pointing at this copy of Nument, and a stable
/// unpacked-extension folder the owner loads once per profile.
@MainActor
enum ChromeSetup {
    /// Chrome native-messaging host name (must match `HOST` in Extension/chrome/src/sw.ts).
    static let hostName = OmiIdentifiers.nativeHostName
    static let extensionID = "eeedjljipeiplpcpaonfgfagcpklbcod"

    static var extensionFolder: URL { AppPaths.standard.root.appendingPathComponent("ChromeExtension", isDirectory: true) }

    /// Writes/refreshes the native host manifest so Chrome can reach this app's helper (run at every launch).
    static func registerNativeHost() {
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/omi-native-host").path
        guard FileManager.default.isExecutableFile(atPath: helper) else { return }
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Google/Chrome/NativeMessagingHosts", isDirectory: true)
        let manifest: [String: Any] = [
            "name": hostName, "description": "Nument bridge", "path": helper, "type": "stdio",
            "allowed_origins": ["chrome-extension://\(extensionID)/"],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys]) else { return }
        let file = dir.appendingPathComponent("\(hostName).json")
        if (try? Data(contentsOf: file)) == data { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    /// Copies the bundled extension to Application Support (a path that survives app updates) and returns it.
    @discardableResult
    static func installExtensionFolder() -> URL? {
        guard let bundled = Bundle.main.resourceURL?.appendingPathComponent("ChromeExtension"),
              FileManager.default.fileExists(atPath: bundled.path) else { return nil }
        let dest = extensionFolder
        try? FileManager.default.removeItem(at: dest)
        try? FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        do { try FileManager.default.copyItem(at: bundled, to: dest) } catch { return nil }
        return dest
    }

    static func openExtensionsPage() {
        guard let chrome = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome"),
              let url = URL(string: "chrome://extensions") else { return }
        NSWorkspace.shared.open([url], withApplicationAt: chrome, configuration: NSWorkspace.OpenConfiguration())
    }

    static func revealExtension() {
        guard let folder = installExtensionFolder() else { return }
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }

    // MARK: Per-profile setup (no Web Store)

    /// Emails of the profiles whose extension is connected (bridge sessions). Set by the Settings window's
    /// `chromeProfiles` so onboarding sees the same live state.
    static var connectedEmails: () -> [String] = { [] }

    static var isChromeInstalled: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") != nil
    }

    /// Chrome's profiles from Local State, each marked connected when a bridge session has its email.
    static func profileRows() -> [ChromeProfileRow] {
        let profiles = ChromeProfiles.list()
        let connected = ChromeProfiles.connected(profiles, sessionEmails: connectedEmails())
        return profiles.map {
            ChromeProfileRow(id: $0.directory, name: $0.name, email: $0.email, connected: connected.contains($0.directory))
        }
    }

    /// The extension folder, installed first if it isn't there yet.
    static func ensureExtensionFolder() -> URL? {
        let manifest = extensionFolder.appendingPathComponent("manifest.json")
        if FileManager.default.fileExists(atPath: manifest.path) { return extensionFolder }
        return installExtensionFolder()
    }

    /// Puts the extension folder's path on the clipboard (for ⌘⇧G in Chrome's "Load unpacked" panel).
    @discardableResult
    static func copyExtensionPath() -> Bool {
        guard let folder = ensureExtensionFolder() else { return false }
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(folder.path, forType: .string)
    }

    /// "Set up" for one profile: copies the folder path, then opens chrome://extensions in that profile.
    static func setUp(profileDirectory: String) {
        copyExtensionPath()
        Task.detached(priority: .userInitiated) {
            if !ChromeProfiles.open("chrome://extensions", profileDirectory: profileDirectory) {
                await MainActor.run { openExtensionsPage() }
            }
        }
    }

    /// Wires a `ChromeSetupModel` (Settings or onboarding) to the actions above.
    static func wire(_ model: ChromeSetupModel) {
        model.onSetUp = { setUp(profileDirectory: $0) }
        model.onCopyPath = { copyExtensionPath() }
        refresh(model)
    }

    /// Re-reads profiles and connection state; closes the instruction card once its profile connects.
    static func refresh(_ model: ChromeSetupModel) {
        let installed = isChromeInstalled
        let rows = installed ? profileRows() : []
        if model.chromeInstalled != installed { model.chromeInstalled = installed }
        if model.profiles != rows { model.profiles = rows }
        if let open = model.settingUp, rows.first(where: { $0.id == open })?.connected == true { model.settingUp = nil }
    }
}
