import Foundation

/// Public entry point for "does this text contain a secret?" (OTPs, cards, bank/UPI, Aadhaar, PAN, API keys).
/// Used by memory write policy and clipboard history so secrets are never stored.
public enum SecretScanner {
    public static func containsSecret(_ text: String) -> Bool { !Detectors.secrets(in: text).isEmpty }
    public static func secretKinds(in text: String) -> Set<SecretKind> { Set(Detectors.secrets(in: text).compactMap(\.secretKind)) }
}
