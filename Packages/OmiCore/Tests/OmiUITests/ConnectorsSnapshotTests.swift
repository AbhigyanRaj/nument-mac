import AppKit
import SwiftUI
import Testing
@testable import OmiUI

/// Renders Settings → Connectors to PNGs for eyeballing (OMI_UI_SNAPSHOT_CONNECTORS=<folder>).
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["OMI_UI_SNAPSHOT_CONNECTORS"] != nil))
struct ConnectorsSnapshotTests {
    func render<V: View>(_ view: V, size: NSSize, to name: String) throws {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["OMI_UI_SNAPSHOT_CONNECTORS"]!)
        try png.write(to: dir.appendingPathComponent(name))
    }

    @Test func settingsPage() throws {
        let m = SettingsModel()
        m.page = .connectors
        m.extras.connectorPresets = [
            ConnectorPresetRow(id: "notion", name: "Notion", summary: "Search, read and edit pages and databases.", kind: .oneClick,
                               connected: true, status: "Connected, 14 tools", ok: true),
            ConnectorPresetRow(id: "linear", name: "Linear", summary: "Find, create and update issues and projects.", kind: .oneClick),
            ConnectorPresetRow(id: "jira", name: "Jira and Confluence", summary: "Atlassian Rovo: Jira issues and Confluence pages.",
                               kind: .oneClick, connected: true, status: "Sign in again", ok: false),
            ConnectorPresetRow(id: "github", name: "GitHub", summary: "Repos, issues and pull requests.", help: "Paste a token.",
                               kind: .token(label: "Personal access token")),
            ConnectorPresetRow(id: "slack", name: "Slack", summary: "Search and send messages (needs your own Slack app).",
                               help: "Create an app.", kind: .app),
        ]
        m.extras.connectorServers = [
            ConnectorServerRow(id: "filesystem", name: "Filesystem", detail: "npx -y @modelcontextprotocol/server-filesystem ~/Documents",
                               status: "Ready, 11 tools", ok: true),
        ]
        m.extras.connectorMessage = "Notion is connected."
        try render(SettingsView(model: m), size: NSSize(width: 1000, height: 820), to: "settings-connectors.png")
    }

    @Test func addSheet() throws {
        let x = SettingsExtras()
        x.connectorDraft.isCommand = true
        try render(AddConnectorSheet(x: x), size: NSSize(width: 540, height: 460), to: "add-connector.png")
    }
}
