import Foundation

/// Prompt templates from `Prompts/*.md` (Appendix C). A leading `<!-- … -->` line (version note) is dropped.
/// `{{name}}` placeholders are filled by `render`; unknown placeholders are left as they are.
public struct PromptLibrary: Sendable {
    public enum Name: String, Sendable, CaseIterable {
        case system
        /// Compact prompt for chat-routed turns (small talk, general questions): ~350 tokens instead of ~1,000.
        case systemChat = "system-chat"
        case memoryExtract = "memory-extract"
        case polish
        case summarizeInbox = "summarize-inbox"
        case summarizeWhatsApp = "summarize-whatsapp"
        case summarizeMeetingMap = "summarize-meeting-map"
        case summarizeMeetingReduce = "summarize-meeting-reduce"
        case digest
        case claudeTask = "claude-task"
        /// Morning brief (ProactiveEngine): one short, masked summary of the day.
        case brief
    }

    public enum PromptError: Error, Equatable {
        case missing(String)
    }

    private let templates: [String: String]
    /// What the assistant is called (`{{assistant_name}}` in every template). Default "Omi".
    public var assistantName: String

    /// Loads every `*.md` in `resources/Prompts` (`resources` = the app bundle's resource URL or the repo's
    /// `App/Resources`). Throws if the system prompt is missing.
    public init(resources: URL, assistantName: String = "Omi") throws {
        self.assistantName = assistantName
        let dir = resources.appendingPathComponent("Prompts", isDirectory: true)
        var out: [String: String] = [:]
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for url in files where url.pathExtension == "md" {
            let text = try String(contentsOf: url, encoding: .utf8)
            out[url.deletingPathExtension().lastPathComponent] = Self.stripHeader(text)
        }
        guard out[Name.system.rawValue] != nil else { throw PromptError.missing(Name.system.rawValue) }
        templates = out
    }

    /// In-memory templates (tests).
    public init(templates: [String: String], assistantName: String = "Omi") {
        self.templates = templates
        self.assistantName = assistantName
    }

    public func template(_ name: Name) throws -> String {
        guard let t = templates[name.rawValue] else { throw PromptError.missing(name.rawValue) }
        return t
    }

    public func render(_ name: Name, _ values: [String: String]) throws -> String {
        var v = values
        if v["assistant_name"] == nil {
            let n = assistantName.trimmingCharacters(in: .whitespacesAndNewlines)
            v["assistant_name"] = n.isEmpty ? "Omi" : n
        }
        return Self.fill(try template(name), v)
    }

    public static func fill(_ template: String, _ values: [String: String]) -> String {
        var s = template
        for (k, v) in values { s = s.replacingOccurrences(of: "{{\(k)}}", with: v) }
        return s
    }

    static func stripHeader(_ text: String) -> String {
        var t = text
        if t.hasPrefix("<!--"), let end = t.range(of: "-->") {
            t = String(t[end.upperBound...])
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
