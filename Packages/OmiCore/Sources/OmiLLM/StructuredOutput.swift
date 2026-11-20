import Foundation
import OmiFoundation

extension LLMClient {
    /// Structured output (Step 11.9): OpenAI `text.format = json_schema (strict)` / Gemini `responseSchema`.
    /// Used by memory extraction, polish metadata, classification and skill generalisation.
    public func generate<T: Decodable & Sendable>(
        _ type: T.Type, schema: JSONSchema, job: Job, messages: [Message], name: String? = nil,
        maxOutputTokens: Int = 1024, taskID: String? = nil, maskedExcerpt: String? = nil
    ) async throws -> T {
        let request = LLMRequest(
            job: job, messages: messages, maxOutputTokens: maxOutputTokens, taskID: taskID,
            responseFormat: ResponseFormat(name: name ?? Self.schemaName(for: T.self), schema: schema),
            maskedExcerpt: maskedExcerpt)
        let completion = try await complete(request)
        return try Self.decodeStructured(T.self, from: completion.text)
    }

    /// Decodes model JSON, tolerating code fences or stray text around the object.
    public static func decodeStructured<T: Decodable>(_ type: T.Type, from text: String) throws -> T {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.hasPrefix("```") {
            if let firstNewline = body.firstIndex(of: "\n") { body = String(body[body.index(after: firstNewline)...]) }
            if body.hasSuffix("```") { body = String(body.dropLast(3)) }
        }
        let decoder = JSONDecoder()
        if let value = try? decoder.decode(T.self, from: Data(body.utf8)) { return value }
        if let start = body.firstIndex(where: { $0 == "{" || $0 == "[" }),
            let end = body.lastIndex(where: { $0 == "}" || $0 == "]" }), start < end
        {
            do {
                return try decoder.decode(T.self, from: Data(body[start...end].utf8))
            } catch {
                throw OmiError(.internalError, underlying: "structured output did not match schema: \(error)")
            }
        }
        throw OmiError(.internalError, underlying: "structured output was not JSON")
    }

    static func schemaName<T>(for type: T.Type) -> String {
        let raw = String(describing: type)
        let cleaned = raw.map { $0.isLetter || $0.isNumber || $0 == "_" ? $0 : "_" }
        return String(String(cleaned).prefix(64))
    }
}

/// Minimal `.env` reader for development tools and live tests (`OMI_OPENAI_BASE`, `OMI_GATEWAY_KEY`, …).
/// Values are returned, never logged.
public enum DotEnv {
    public static func parse(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for rawLine in text.split(whereSeparator: \.isNewline) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("export ") { line = String(line.dropFirst(7)) }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let first = value.first, first == "\"" || first == "'", value.last == first {
                value = String(value.dropFirst().dropLast())
            }
            if !key.isEmpty { out[key] = value }
        }
        return out
    }

    public static func load(_ url: URL) throws -> [String: String] {
        parse(try String(contentsOf: url, encoding: .utf8))
    }

    /// Walks up from `start` looking for `.env.local` (worktrees sit inside the main checkout).
    public static func find(from start: URL, name: String = ".env.local") -> URL? {
        var dir = start.hasDirectoryPath ? start : start.deletingLastPathComponent()
        for _ in 0..<12 {
            let candidate = dir.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        return nil
    }
}
