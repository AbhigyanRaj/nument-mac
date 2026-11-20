/// How personal a piece of content is, and so what may leave the Mac (Step 12.1).
public enum DataClass: Int, Sendable, Codable, Comparable, CaseIterable, CustomStringConvertible {
    /// General: "what's 18% of 4500", public web pages. Leaves as is (secrets still masked).
    case c0 = 0
    /// Work: Times Internet mail/calendar, work repos. Only secrets masked.
    case c1 = 1
    /// Personal: WhatsApp chats, personal Gmail, memories about people, contacts. Masked + minimal.
    case c2 = 2
    /// Sensitive: health, money, legal, religion/politics. Only when the owner asked this turn; masked.
    case c3 = 3
    /// Secrets: OTPs, passwords, card/bank/UPI numbers, Aadhaar, PAN, API keys. Never leaves.
    case c4 = 4

    public static func < (a: DataClass, b: DataClass) -> Bool { a.rawValue < b.rawValue }

    public var description: String { "C\(rawValue)" }

    /// Whether every detector runs (C2/C3) or only the secret detectors (C0/C1).
    public var masksPersonalData: Bool { self == .c2 || self == .c3 }
}

/// The kind of value a mask token stands for. Raw values appear inside tokens: `⟨PERSON_1⟩`.
public enum MaskKind: String, Sendable, Codable, CaseIterable, Hashable {
    case person = "PERSON"
    case phone = "PHONE"
    case email = "EMAIL"
    case amount = "AMOUNT"
    case address = "ADDRESS"
    case link = "LINK"
    /// Not reversible: always the bare `⟨SECRET⟩`.
    case secret = "SECRET"

    /// Plural noun for "what was sent" lines ("3 names, 1 phone hidden").
    func noun(_ count: Int) -> String {
        let one = count == 1
        switch self {
        case .person: return one ? "name" : "names"
        case .phone: return one ? "phone" : "phones"
        case .email: return one ? "email" : "emails"
        case .amount: return one ? "amount" : "amounts"
        case .address: return one ? "address" : "addresses"
        case .link: return one ? "link" : "links"
        case .secret: return one ? "secret" : "secrets"
        }
    }
}

/// What kind of secret a C4 detector found (for logs and audit; the token is always `⟨SECRET⟩`).
public enum SecretKind: String, Sendable, Codable, CaseIterable {
    case otp, password, card, aadhaar, pan, ifsc, upi, bankAccount, apiKey
}

/// Mask token syntax helpers.
public enum MaskToken {
    public static let open: Character = "⟨"
    public static let close: Character = "⟩"
    public static let secret = "⟨SECRET⟩"

    public static func make(_ kind: MaskKind, _ n: Int) -> String {
        kind == .secret ? secret : "⟨\(kind.rawValue)_\(n)⟩"
    }

    /// Parses "⟨PERSON_3⟩" → (.person, 3). `⟨SECRET⟩` → (.secret, 0).
    public static func parse(_ token: Substring) -> (MaskKind, Int)? {
        guard token.first == open, token.last == close, token.count >= 3 else { return nil }
        let inner = token.dropFirst().dropLast()
        if inner == "SECRET" { return (.secret, 0) }
        guard let us = inner.lastIndex(of: "_"), let kind = MaskKind(rawValue: String(inner[..<us])),
              let n = Int(inner[inner.index(after: us)...]), n > 0 else { return nil }
        return (kind, n)
    }
}
