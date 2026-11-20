import AppKit
import Foundation
import OmiFoundation

/// Chrome integration setup: native-messaging host manifest pointing at this copy of Omi, and a stable
/// unpacked-extension folder the owner loads once per profile.
@MainActor
enum ChromeSetup {
    static let hostName = "com.voicely.omi"
    static let extensionID = "eeedjljipeiplpcpaonfgfagcpklbcod"

    static var extensionFolder: URL { AppPaths.standard.root.appendingPathComponent("ChromeExtension", isDirectory: true) }

    /// Writes/refreshes the native host manifest so Chrome can reach this app's helper (run at every launch).
    static func registerNativeHost() {
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/omi-native-host").path
        guard FileManager.default.isExecutableFile(atPath: helper) else { return }
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Google/Chrome/NativeMessagingHosts", isDirectory: true)
        let manifest: [String: Any] = [
            "name": hostName, "description": "Omi bridge", "path": helper, "type": "stdio",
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
}
