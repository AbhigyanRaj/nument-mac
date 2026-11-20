import Foundation

/// A pack of tools that appears at runtime (one per connected MCP server: `notion`, `linear`…).
public struct DynamicPack: Sendable, Equatable {
    public var pack: ToolPack
    /// Words that pre-select the pack ("notion"; "jira", "confluence").
    public var keywords: [String]
    /// Short line for the `tools.load` guide ("notion (Notion, 14 tools)").
    public var guide: String

    public init(pack: ToolPack, keywords: [String], guide: String) {
        self.pack = pack
        self.keywords = keywords
        self.guide = guide
    }
}

/// Tools that come and go while Omi runs (connectors). The runtime asks for the pack list each turn (cheap, no network)
/// and only builds a pack's definitions when it is pre-selected or loaded, so unused connectors never reach the prompt.
public protocol DynamicToolProvider: Sendable {
    func packs() async -> [DynamicPack]
    func definitions(for pack: ToolPack) async -> [ToolDefinition]
}
