import AppKit
import Foundation
import OmiFoundation
import OmiMCP
import OmiSecrets
import OmiTools
import OmiUI
import Synchronization

/// MCP connectors: the manager the agent and Settings → Connectors share.
enum Connectors {
    static func makeManager(secrets: any SecretStore, root: URL) -> ConnectorManager {
        let env = LoginEnvironmentCache()
        let oauth = MCPOAuth(openURL: { url in await MainActor.run { _ = NSWorkspace.shared.open(url) } })
        return ConnectorManager(storeURL: root.appendingPathComponent("connectors.json"), secrets: secrets, oauth: oauth,
                                environment: { env.value })
    }

    /// Fills Settings → Connectors and wires its buttons.
    @MainActor
    static func refresh(_ x: SettingsExtras, manager: ConnectorManager) async {
        let statuses = await manager.statuses()
        x.connectorPresets = MCPPresets.all.map { p in
            let s = statuses.first { $0.presetID == p.id }
            let kind: ConnectorPresetRow.Kind
            var help: String?
            switch p.setup {
            case .oneClick: kind = .oneClick
            case .token(let label, let h): kind = .token(label: label); help = h
            case .appCredentials(let h, _): kind = .app; help = h
            }
            return ConnectorPresetRow(id: p.id, name: p.name, summary: p.summary, help: help, kind: kind, connected: s != nil,
                                      status: s?.summary ?? "", ok: s?.ok ?? false)
        }
        x.connectorServers = statuses.filter { $0.presetID == nil }.map {
            ConnectorServerRow(id: $0.id, name: $0.name, detail: $0.detail, status: $0.summary, ok: $0.ok)
        }
        guard !wired.withLock({ $0.contains(ObjectIdentifier(x)) }) else { return }
        wired.withLock { _ = $0.insert(ObjectIdentifier(x)) }

        await manager.observe { [weak x] in
            Task { @MainActor in if let x { await refresh(x, manager: manager) } }
        }
        x.onConnectPreset = { [weak x] id, fields in
            guard let x, let preset = MCPPresets.preset(id) else { return }
            x.connectorMessage = preset.setup == .oneClick ? "Finish signing in to \(preset.name) in your browser…" : "Connecting \(preset.name)…"
            Task { @MainActor in
                let status = await manager.add(
                    preset.config(clientID: fields["clientID"]?.trimmingCharacters(in: .whitespaces)),
                    secrets: ConnectorSecrets(bearer: fields["token"], clientSecret: fields["clientSecret"]))
                x.connectorMessage = status.ok ? "\(preset.name) is connected." : "\(preset.name): \(status.summary)"
                await refresh(x, manager: manager)
            }
        }
        x.onAddConnector = { [weak x] draft in
            guard let x else { return }
            x.connectorMessage = "Connecting…"
            Task { @MainActor in
                let (config, secrets) = await custom(draft, manager: manager)
                let status = await manager.add(config, secrets: secrets)
                x.connectorMessage = status.ok ? "\(config.name) is connected." : "\(config.name): \(status.summary)"
                await refresh(x, manager: manager)
            }
        }
        x.onRemoveConnector = { [weak x] id in
            Task { @MainActor in
                await manager.remove(id)
                x?.connectorMessage = ""
                if let x { await refresh(x, manager: manager) }
            }
        }
        x.onReconnectConnector = { [weak x] id in
            x?.connectorMessage = "Connecting…"
            Task { @MainActor in
                let status = await manager.connect(id, interactive: true)
                x?.connectorMessage = status.ok ? "\(status.name) is connected." : "\(status.name): \(status.summary)"
                if let x { await refresh(x, manager: manager) }
            }
        }
    }

    private static let wired = Mutex<Set<ObjectIdentifier>>([])

    /// A custom server from the sheet. Web addresses sign in with OAuth only if the server asks for it.
    static func custom(_ d: CustomConnectorDraft, manager: ConnectorManager) async -> (MCPServerConfig, ConnectorSecrets) {
        let trimmedName = d.name.trimmingCharacters(in: .whitespaces)
        let url = d.url.trimmingCharacters(in: .whitespaces)
        let command = d.command.trimmingCharacters(in: .whitespacesAndNewlines)
        var fallback = "server"
        if d.isCommand {
            if let last = command.split(separator: " ").last, let tail = last.split(separator: "/").last { fallback = String(tail) }
        } else if let host = URL(string: url)?.host {
            let parts = host.split(separator: ".")
            if parts.count >= 2 { fallback = String(parts[parts.count - 2]) } else if let p = parts.first { fallback = String(p) }
        }
        let name = trimmedName.isEmpty ? fallback : trimmedName
        let id = await manager.makeID(for: name)
        let keywords = name.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            .filter { $0.count >= 3 && !["server", "mcp", "the"].contains($0) }
        if d.isCommand {
            var env: [String: String] = [:]
            for line in d.environment.split(whereSeparator: \.isNewline) {
                let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.count == 2, !parts[0].isEmpty { env[parts[0]] = parts[1] }
            }
            return (MCPServerConfig(id: id, name: name, transport: .stdio(command: command), keywords: keywords),
                    ConnectorSecrets(environment: env))
        }
        let token = d.token.trimmingCharacters(in: .whitespaces)
        return (MCPServerConfig(id: id, name: name, transport: .http(url: url, sseURL: nil),
                                auth: token.isEmpty ? .oauth(clientID: nil, port: nil, scope: nil) : .bearer, keywords: keywords),
                ConnectorSecrets(bearer: token.isEmpty ? nil : token))
    }
}

/// The login shell's environment (Homebrew, nvm, uv on PATH) for local servers, captured once.
final class LoginEnvironmentCache: Sendable {
    private let cached = Mutex<[String: String]?>(nil)
    var value: [String: String] {
        if let v = cached.withLock({ $0 }) { return v }
        let env = ShellRunner.loginEnvironment()
        cached.withLock { $0 = env }
        return env
    }
}
