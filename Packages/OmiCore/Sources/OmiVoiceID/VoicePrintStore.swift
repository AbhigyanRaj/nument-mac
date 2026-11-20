import Foundation
import OmiSecrets

/// Where the voice print lives. The real one is the Keychain; tests use `InMemorySecretStore`.
public protocol VoicePrintStore: Sendable {
    func load() throws -> VoicePrint?
    func save(_ print: VoicePrint) throws
    func delete() throws
}

/// Voice print as one generic-password item (`voiceid.print`, this device only, never synced), JSON with
/// base64 Float32 vectors (~3 KB). It is biometric-like data: never logged, never sent anywhere.
public struct SecretVoicePrintStore: VoicePrintStore {
    public static let key = "voiceid.print"
    private let secrets: any SecretStore

    public init(secrets: any SecretStore) { self.secrets = secrets }

    public func load() throws -> VoicePrint? {
        let raw: String?
        do { raw = try secrets.get(Self.key) } catch { throw VoiceIDError.storeFailed(String(describing: error)) }
        guard let raw, let data = raw.data(using: .utf8) else { return nil }
        // An unreadable print is treated as absent (the owner re-enrolls) rather than failing every check.
        return try? JSONDecoder.voicePrint.decode(VoicePrint.self, from: data)
    }

    public func save(_ print: VoicePrint) throws {
        do {
            let data = try JSONEncoder.voicePrint.encode(print)
            try secrets.set(Self.key, String(decoding: data, as: UTF8.self))
        } catch {
            throw VoiceIDError.storeFailed(String(describing: error))
        }
    }

    public func delete() throws {
        do { try secrets.delete(Self.key) } catch { throw VoiceIDError.storeFailed(String(describing: error)) }
    }
}

extension JSONEncoder {
    static var voicePrint: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        e.outputFormatting = .sortedKeys
        return e
    }
}

extension JSONDecoder {
    static var voicePrint: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return d
    }
}
