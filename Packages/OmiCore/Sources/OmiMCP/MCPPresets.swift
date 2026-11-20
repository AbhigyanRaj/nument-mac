import Foundation

/// One-click connectors in Settings → Connectors. URLs and auth checked against each server's
/// `/.well-known/oauth-protected-resource` metadata (November 2026).
public struct MCPPreset: Sendable, Identifiable, Equatable {
    public enum Setup: Sendable, Equatable {
        /// OAuth with dynamic client registration: Connect opens the browser, nothing to paste.
        case oneClick
        /// The server has no dynamic registration; paste a token (sent as `Authorization: Bearer`).
        case token(label: String, help: String)
        /// The server needs your own registered OAuth app (client ID + secret, fixed redirect port).
        case appCredentials(help: String, port: UInt16)
    }

    public var id: String
    public var name: String
    public var summary: String
    public var url: String
    public var sseURL: String?
    public var setup: Setup
    public var keywords: [String]
    public var examples: [String]

    public func config(clientID: String? = nil) -> MCPServerConfig {
        let auth: MCPServerConfig.Auth
        switch setup {
        case .oneClick: auth = .oauth(clientID: nil, port: nil, scope: nil)
        case .token: auth = .bearer
        case .appCredentials(_, let port): auth = .oauth(clientID: clientID, port: port, scope: nil)
        }
        return MCPServerConfig(id: id, name: name, transport: .http(url: url, sseURL: sseURL), auth: auth, keywords: keywords,
                               presetID: id)
    }
}

public enum MCPPresets {
    public static let notion = MCPPreset(
        id: "notion", name: "Notion", summary: "Search, read and edit pages and databases.",
        url: "https://mcp.notion.com/mcp", sseURL: "https://mcp.notion.com/sse", setup: .oneClick,
        keywords: ["notion"], examples: ["Find my Notion page about the launch plan", "Add a note to my Notion reading list"])

    public static let linear = MCPPreset(
        id: "linear", name: "Linear", summary: "Find, create and update issues and projects.",
        url: "https://mcp.linear.app/mcp", sseURL: "https://mcp.linear.app/sse", setup: .oneClick,
        keywords: ["linear"], examples: ["What Linear issues are assigned to me?", "Create a Linear issue: fix the login bug"])

    public static let atlassian = MCPPreset(
        id: "jira", name: "Jira and Confluence", summary: "Atlassian Rovo: Jira issues and Confluence pages.",
        url: "https://mcp.atlassian.com/v2/mcp", sseURL: nil, setup: .oneClick,
        keywords: ["jira", "confluence", "atlassian"], examples: ["My open Jira tickets", "Search Confluence for the onboarding doc"])

    public static let github = MCPPreset(
        id: "github", name: "GitHub", summary: "Repos, issues and pull requests (GitHub's hosted MCP server).",
        url: "https://api.githubcopilot.com/mcp/", sseURL: nil,
        setup: .token(label: "Personal access token",
                      help: "GitHub has no automatic sign-in for other apps. Create a fine-grained token at github.com, Settings, Developer settings, Personal access tokens, and paste it here."),
        keywords: ["github", "pull request", "pull requests"],
        examples: ["Any open pull requests on nument?", "Open a GitHub issue for the crash"])

    public static let slack = MCPPreset(
        id: "slack", name: "Slack", summary: "Search and send messages (needs your own Slack app).",
        url: "https://mcp.slack.com/mcp", sseURL: nil,
        setup: .appCredentials(
            help: "Slack only lets registered apps use its MCP server. Create an app at api.slack.com/apps, add the redirect URL http://127.0.0.1:47823/callback and the user scopes you want, then paste its client ID and secret.",
            port: 47823),
        keywords: ["slack"], examples: ["Any Slack messages for me in #general?", "Search Slack for the deploy thread"])

    /// In Settings order.
    public static let all: [MCPPreset] = [notion, linear, atlassian, github, slack]

    public static func preset(_ id: String) -> MCPPreset? { all.first { $0.id == id } }
}
