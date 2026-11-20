import Foundation

/// Unmasks streamed model text (Step 12.3). Buffers when a delta ends inside a token (`⟨PER…`) and emits once
/// the token closes, so display and speech never show half a token.
public struct StreamingUnmasker: Sendable {
    /// Longest plausible token, e.g. "⟨ADDRESS_9999⟩".
    static let maxTokenLength = 24

    private let session: MaskSession
    private var pending = ""

    public init(session: MaskSession) {
        self.session = session
    }

    /// Feeds one delta; returns the text that is safe to show now.
    public mutating func feed(_ delta: String) -> String {
        pending += delta
        var out = ""
        while !pending.isEmpty {
            guard let open = pending.firstIndex(of: MaskToken.open) else {
                out += pending
                pending = ""
                break
            }
            out += pending[..<open]
            let rest = pending[open...]
            if let close = rest.firstIndex(of: MaskToken.close) {
                let token = rest[...close]
                if MaskToken.parse(token) != nil {
                    out += session.value(for: String(token))?.value ?? String(token)
                    pending = String(rest[rest.index(after: close)...])
                    continue
                }
            }
            if Self.couldBeTokenPrefix(rest) {
                // Wait for more text.
                pending = String(rest)
                break
            }
            // Not a token after all: emit the bracket and keep scanning.
            out.append(MaskToken.open)
            pending = String(rest.dropFirst())
        }
        return out
    }

    /// Flushes whatever is buffered (end of stream).
    public mutating func finish() -> String {
        let rest = pending
        pending = ""
        return session.unmask(rest)
    }

    /// "⟨", "⟨PERS", "⟨PERSON_1" are prefixes of a token; "⟨hello world" is not.
    static func couldBeTokenPrefix(_ s: Substring) -> Bool {
        guard s.first == MaskToken.open, s.count <= maxTokenLength else { return false }
        for c in s.dropFirst() {
            if c == MaskToken.close { return false }
            guard c.isASCII, c.isUppercase || c.isNumber || c == "_" else { return false }
        }
        return true
    }
}

/// Errors when a tool argument refers to something that isn't a valid mask token.
public enum ReferenceError: Error, Equatable, Sendable {
    /// Not a token at all (e.g., the model wrote a raw name) — the executor must re-resolve or ask.
    case notAReference(String)
    /// A token this session never issued.
    case unknownToken(String)
    /// `⟨SECRET⟩` can never be used as an argument.
    case secretNotAllowed
}

/// A tool argument that pointed at a masked entity.
public struct ResolvedReference: Sendable, Hashable {
    public let token: String
    public let kind: MaskKind
    /// The exact contact/entity that produced the token (no re-resolution).
    public let entityID: String?
    /// The real text value.
    public let value: String
}

/// Tool arguments after unmasking (Step 12.3).
public struct ResolvedArguments: Sendable {
    /// Every argument with tokens replaced by real values (message bodies shown on the confirmation card).
    public var values: [String: String]
    /// Reference arguments ("to": "⟨PERSON_1⟩") mapped to the exact entity.
    public var references: [String: ResolvedReference]
}

extension MaskSession {
    /// Maps an entity-reference argument (`"⟨PERSON_1⟩"`) to the entity that produced it.
    public func resolveReference(_ argument: String) throws(ReferenceError) -> ResolvedReference {
        let trimmed = argument.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let (kind, _) = MaskToken.parse(Substring(trimmed)) else { throw .notAReference(argument) }
        if kind == .secret { throw .secretNotAllowed }
        guard let v = value(for: trimmed) else { throw .unknownToken(trimmed) }
        return ResolvedReference(token: trimmed, kind: v.kind, entityID: v.entityID, value: v.value)
    }

    /// Unmasks tool arguments right before execution. Keys in `referenceKeys` must be exactly one token.
    /// Text arguments containing `⟨SECRET⟩` keep it (the real secret never existed outside the Mac's input).
    public func resolveArguments(_ args: [String: String], referenceKeys: Set<String>) throws(ReferenceError) -> ResolvedArguments {
        var values: [String: String] = [:]
        var refs: [String: ResolvedReference] = [:]
        for (key, raw) in args {
            if referenceKeys.contains(key) {
                let ref = try resolveReference(raw)
                refs[key] = ref
                values[key] = ref.value
            } else {
                values[key] = unmask(raw)
            }
        }
        return ResolvedArguments(values: values, references: refs)
    }
}
