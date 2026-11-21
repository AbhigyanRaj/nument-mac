import SwiftUI

// Settings → Connectors: hosted MCP servers (one-click OAuth), token presets and custom servers.

public struct ConnectorPresetRow: Identifiable, Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// OAuth with automatic registration: Connect opens the browser.
        case oneClick
        /// Paste a token first.
        case token(label: String)
        /// Paste your own app's client ID and secret first.
        case app
    }
    public let id: String
    public var name: String, summary: String, help: String?
    public var kind: Kind
    public var connected: Bool
    public var status: String
    public var ok: Bool
    public init(id: String, name: String, summary: String, help: String? = nil, kind: Kind, connected: Bool = false,
                status: String = "", ok: Bool = false) {
        self.id = id; self.name = name; self.summary = summary; self.help = help; self.kind = kind
        self.connected = connected; self.status = status; self.ok = ok
    }
}

public struct ConnectorServerRow: Identifiable, Sendable, Equatable {
    public let id: String
    public var name: String, detail: String, status: String, ok: Bool
    public init(id: String, name: String, detail: String, status: String, ok: Bool) {
        self.id = id; self.name = name; self.detail = detail; self.status = status; self.ok = ok
    }
}

public struct CustomConnectorDraft: Sendable, Equatable {
    public var name = ""
    /// true: a local command (stdio); false: a web address.
    public var isCommand = false
    public var url = ""
    public var command = ""
    /// Optional bearer token for a web address (otherwise Omi signs in with OAuth if the server asks).
    public var token = ""
    /// KEY=value lines for a local command (API keys go here; stored in the Keychain).
    public var environment = ""
    public init() {}

    public var isValid: Bool {
        isCommand ? !command.trimmingCharacters(in: .whitespaces).isEmpty
            : url.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("https://")
    }
}

struct ConnectorsPage: View {
    @Bindable var x: SettingsExtras
    @State private var expanded: String?
    @State private var fields: [String: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsCard {
                Text("Popular").font(OmiType.label(13)).foregroundStyle(OmiColor.secondary).padding(.top, 12).padding(.bottom, 2)
                ForEach(x.connectorPresets) { p in presetRow(p) }
                Spacer().frame(height: 6)
            }
            SettingsCard {
                HStack {
                    Text("Your servers").font(OmiType.label(13)).foregroundStyle(OmiColor.secondary)
                    Spacer()
                    Button("Add custom server") { x.connectorDraft = CustomConnectorDraft(); x.addingConnector = true }
                        .buttonStyle(SoftButtonStyle())
                }
                .padding(.top, 10)
                if x.connectorServers.isEmpty {
                    Text("Any MCP server works: a web address, or a command that runs on this Mac.")
                        .font(OmiType.body(13.5)).foregroundStyle(OmiColor.secondary).padding(.vertical, 12)
                }
                ForEach(x.connectorServers) { s in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(s.name).font(OmiType.body(15).weight(.medium)).foregroundStyle(OmiColor.primary)
                            Text(s.detail).font(OmiType.meta(12.5)).foregroundStyle(OmiColor.tertiary).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        Badge(s.status, tone: s.ok ? .green : .gray)
                        Button("Retry") { x.onReconnectConnector(s.id) }.buttonStyle(SoftButtonStyle())
                        Button("Remove") { x.onRemoveConnector(s.id) }.buttonStyle(SoftButtonStyle())
                    }
                    .padding(.vertical, 10)
                    .overlay(alignment: .bottom) { Rectangle().fill(OmiColor.separator.opacity(0.7)).frame(height: 0.5) }
                }
                Spacer().frame(height: 6)
            }
            if !x.connectorMessage.isEmpty {
                Text(x.connectorMessage).font(OmiType.meta(13)).foregroundStyle(OmiColor.secondary)
            }
            Text("Omi asks before anything that creates, changes, deletes or sends. Read-only actions run right away. Sign-ins and keys stay in your Mac's Keychain.")
                .font(OmiType.meta(13)).foregroundStyle(OmiColor.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .sheet(isPresented: $x.addingConnector) { AddConnectorSheet(x: x) }
    }

    @ViewBuilder private func presetRow(_ p: ConnectorPresetRow) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(p.name).font(OmiType.body(15).weight(.medium)).foregroundStyle(OmiColor.primary)
                    Text(p.summary).font(OmiType.meta(13)).foregroundStyle(OmiColor.secondary)
                }
                Spacer()
                if !p.status.isEmpty { Badge(p.status, tone: p.ok ? .green : .gray) }
                if p.connected {
                    if !p.ok { Button("Retry") { x.onReconnectConnector(p.id) }.buttonStyle(SoftButtonStyle()) }
                    Button("Disconnect") { x.onRemoveConnector(p.id) }.buttonStyle(SoftButtonStyle())
                } else if p.kind == .oneClick {
                    Button("Connect") { x.onConnectPreset(p.id, [:]) }.buttonStyle(InkButtonStyle())
                } else {
                    Button(expanded == p.id ? "Cancel" : "Set up") { expanded = expanded == p.id ? nil : p.id }
                        .buttonStyle(SoftButtonStyle())
                }
            }
            if expanded == p.id, !p.connected { setupFields(p) }
        }
        .padding(.vertical, 10)
        .overlay(alignment: .bottom) { Rectangle().fill(OmiColor.separator.opacity(0.7)).frame(height: 0.5) }
    }

    @ViewBuilder private func setupFields(_ p: ConnectorPresetRow) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let help = p.help {
                Text(help).font(OmiType.meta(13)).foregroundStyle(OmiColor.primary).fixedSize(horizontal: false, vertical: true)
            }
            switch p.kind {
            case .token(let label):
                SecureField(label, text: binding(p.id, "token")).textFieldStyle(.roundedBorder)
            case .app:
                TextField("Client ID", text: binding(p.id, "clientID")).textFieldStyle(.roundedBorder)
                SecureField("Client secret", text: binding(p.id, "clientSecret")).textFieldStyle(.roundedBorder)
            case .oneClick:
                EmptyView()
            }
            HStack {
                Spacer()
                Button("Connect") {
                    let prefix = p.id + "."
                    var values: [String: String] = [:]
                    for (k, v) in fields where k.hasPrefix(prefix) { values[String(k.dropFirst(prefix.count))] = v }
                    x.onConnectPreset(p.id, values)
                    expanded = nil
                    fields = fields.filter { !$0.key.hasPrefix(prefix) }
                }
                .buttonStyle(InkButtonStyle()).disabled(!ready(p))
            }
        }
        .padding(.bottom, 4)
    }

    private func ready(_ p: ConnectorPresetRow) -> Bool {
        func has(_ k: String) -> Bool { !(fields[p.id + "." + k] ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
        switch p.kind {
        case .oneClick: return true
        case .token: return has("token")
        case .app: return has("clientID") && has("clientSecret")
        }
    }

    private func binding(_ id: String, _ key: String) -> Binding<String> {
        Binding(get: { fields[id + "." + key] ?? "" }, set: { fields[id + "." + key] = $0 })
    }
}

struct AddConnectorSheet: View {
    @Bindable var x: SettingsExtras
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add a server").font(OmiType.title(26)).tracking(-0.5)
            Text("Connect any Model Context Protocol server.").font(OmiType.body(14)).foregroundStyle(OmiColor.secondary)
            Picker("", selection: $x.connectorDraft.isCommand) {
                Text("Web address").tag(false)
                Text("Command on this Mac").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden()
            field("Name", $x.connectorDraft.name, "Shows in Settings and in what you say, e.g. Sentry")
            if x.connectorDraft.isCommand {
                field("Command", $x.connectorDraft.command, "npx -y @modelcontextprotocol/server-filesystem ~/Documents")
                VStack(alignment: .leading, spacing: 6) {
                    Text("Environment (optional)").font(OmiType.label(13.5))
                    TextEditor(text: $x.connectorDraft.environment).font(OmiType.code).frame(height: 64)
                        .scrollContentBackground(.hidden).padding(8).background(OmiColor.fill, in: RoundedRectangle(cornerRadius: 12))
                    Text("One KEY=value per line. Stored in your Mac's Keychain.").font(OmiType.meta()).foregroundStyle(OmiColor.tertiary)
                }
            } else {
                field("Address", $x.connectorDraft.url, "https://example.com/mcp")
                VStack(alignment: .leading, spacing: 6) {
                    Text("Token (optional)").font(OmiType.label(13.5))
                    SecureField("Leave empty to sign in with your browser", text: $x.connectorDraft.token).textFieldStyle(.plain)
                        .font(OmiType.body(14)).padding(.horizontal, 14).frame(height: 38).background(OmiColor.fill, in: Capsule())
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { x.addingConnector = false }.buttonStyle(SoftButtonStyle())
                Button("Add") { x.onAddConnector(x.connectorDraft); x.addingConnector = false }
                    .buttonStyle(InkButtonStyle()).disabled(!x.connectorDraft.isValid).opacity(x.connectorDraft.isValid ? 1 : 0.4)
            }
        }
        .padding(28).frame(width: 540)
    }

    func field(_ label: String, _ b: Binding<String>, _ placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(OmiType.label(13.5))
            TextField(placeholder, text: b).textFieldStyle(.plain).font(OmiType.body(14)).padding(.horizontal, 14).frame(height: 38)
                .background(OmiColor.fill, in: Capsule())
        }
    }
}
