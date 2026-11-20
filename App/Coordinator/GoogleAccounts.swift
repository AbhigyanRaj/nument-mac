import AppKit
import Foundation
import OmiAgent
import OmiFoundation
import OmiSecrets
import OmiTools

/// Gmail + Calendar accounts (Step 19): the OAuth client (owner's Google Cloud "Desktop app" client, kept in the
/// Keychain vault), the connected accounts, and the services the agent's Gmail/Calendar tools use.
@MainActor
final class GoogleAccounts {
    static let clientIDKey = "google.clientID"
    static let clientSecretKey = "google.clientSecret"
    private static let accountsKey = "google.accounts"

    private let secrets: any SecretStore
    private var auth: GoogleAuth?

    init(secrets: any SecretStore) { self.secrets = secrets }

    var config: GoogleClientConfig? {
        guard let id = try? secrets.get(Self.clientIDKey), !id.isEmpty,
              let secret = try? secrets.get(Self.clientSecretKey), !secret.isEmpty else { return nil }
        return GoogleClientConfig(clientID: id, clientSecret: secret)
    }

    var accounts: [String] { OmiIdentifiers.defaults.stringArray(forKey: Self.accountsKey) ?? [] }
    /// First account = the one Omi uses by default.
    var primary: String? { accounts.first }

    func saveClient(id: String, secret: String) {
        try? secrets.set(Self.clientIDKey, id.trimmingCharacters(in: .whitespacesAndNewlines))
        try? secrets.set(Self.clientSecretKey, secret.trimmingCharacters(in: .whitespacesAndNewlines))
        auth = nil
    }

    private func currentAuth() -> GoogleAuth? {
        if let auth { return auth }
        guard let config else { return nil }
        let a = GoogleAuth(config: config, secrets: secrets)
        auth = a
        return a
    }

    /// Opens Google sign-in in the browser; returns the connected email.
    func connect() async throws -> String {
        guard let auth = currentAuth() else { throw OmiError(.googleSignInNeeded, underlying: "no OAuth client") }
        let email = try await auth.signIn()
        var list = accounts.filter { $0 != email }
        list.insert(email, at: list.isEmpty ? 0 : list.count)
        OmiIdentifiers.defaults.set(list, forKey: Self.accountsKey)
        return email
    }

    func disconnect(_ email: String) {
        try? secrets.delete(SecretKey.googleRefreshToken(accountID: email))
        OmiIdentifiers.defaults.set(accounts.filter { $0 != email }, forKey: Self.accountsKey)
    }

    func mail() -> (any MailService)? {
        guard let auth = currentAuth(), let account = primary else { return nil }
        return GmailClient(auth: auth, account: account)
    }

    func calendar() -> (any CalendarService)? {
        guard let auth = currentAuth(), let account = primary else { return nil }
        return CalendarClient(auth: auth, account: account)
    }
}
