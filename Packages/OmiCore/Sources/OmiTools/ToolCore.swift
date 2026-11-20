import Foundation
import OmiBridge
import OmiFoundation

/// Result every tool returns (implementation.md Step 13.8 / 16.1).
public struct ToolResult: Sendable, Equatable {
    public enum Verification: Sendable, Equatable { case verified, unverified(String), failed(String) }
    public var ok: Bool
    public var summary: String                 // short, for the model and the panel
    public var data: JSONValue
    public var verification: Verification
    public var undo: UndoRecipe?

    public static func ok(_ summary: String, data: JSONValue = .null, verified: Bool = true, undo: UndoRecipe? = nil) -> ToolResult {
        ToolResult(ok: true, summary: summary, data: data, verification: verified ? .verified : .unverified("not checked"), undo: undo)
    }
    public static func fail(_ summary: String, data: JSONValue = .null) -> ToolResult {
        ToolResult(ok: false, summary: summary, data: data, verification: .failed(summary), undo: nil)
    }
}

/// How to reverse an action (stored in undo_entry.payload_json).
public enum UndoRecipe: Sendable, Equatable, Codable {
    case setVolume(Int)
    case moveFiles([[String]])            // [[from, to]] pairs to move back
    case putBackFromTrash([[String]])     // [[trashURL, originalPath]]
    case deletePaths([String])
    case restoreWindowFrames([String: [Double]])   // windowKey → [x, y, w, h]
    case setAppearanceDark(Bool)
}

public enum RiskLevel: Int, Sendable, Codable, Comparable {
    case safe = 0, reversible, risky, critical
    public static func < (a: RiskLevel, b: RiskLevel) -> Bool { a.rawValue < b.rawValue }
}

public enum ToolError: Error, Equatable, Sendable {
    case badArguments(String)
    case notFound(String)
    case permission(String)
    case failed(String)
}
