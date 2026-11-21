import Foundation
import OmiFoundation
import OmiSecrets
import OmiUI

/// Settings → Providers: test, save and list the AI providers (an OpenAI-compatible slot and a Gemini slot).
/// Saving writes the base URL to defaults and the key to the Keychain, then asks the app to rebuild its AI clients.
@MainActor
enum ProviderSettings {
    static func wire(_ x: SettingsExtras, secrets: any SecretStore, setRows: @escaping @MainActor ([ConnectionRow]) -> Void,
                     onChanged: @escaping @MainActor () -> Void) {
        setRows(rows(secrets: secrets))
        x.onTestProvider = { [weak x] draft in
            guard let x else { return }
            guard let target = resolve(draft) else {
                x.testOK = false
                x.testResult = draft.preset == "Claude" ? "Claude isn't supported directly yet. Use it through OpenRouter."
                    : "Enter a base URL that starts with https://"
                return
            }
            x.testResult = "Testing…"; x.testOK = false
            Task { @MainActor [weak x] in
                let (ok, message) = await test(target, key: draft.apiKey)
                x?.testOK = ok; x?.testResult = message
            }
        }
        x.onSaveProvider = { [weak x] draft in
            guard let x, let target = resolve(draft) else { return }
            let d = OmiIdentifiers.defaults
            if target.gemini {
                d.set(target.base.absoluteString, forKey: Brain.geminiBaseKey)
                if !draft.apiKey.isEmpty { try? secrets.set(SecretKey.providerAPIKey("gemini"), draft.apiKey) }
            } else {
                d.set(target.base.absoluteString, forKey: Brain.openAIBaseKey)
                if !draft.apiKey.isEmpty { try? secrets.set(SecretKey.providerAPIKey("openai"), draft.apiKey) }
            }
            x.draft = ProviderDraft(); x.testResult = nil; x.testOK = false
            setRows(rows(secrets: secrets))
            Log.app.info("provider saved")
            onChanged()
        }
    }

    struct Target { let base: URL; let gemini: Bool }

    static func resolve(_ d: ProviderDraft) -> Target? {
        switch d.preset {
        case "OpenAI": return Target(base: URL(string: "https://api.openai.com/v1")!, gemini: false)
        case "Gemini": return Target(base: URL(string: "https://generativelanguage.googleapis.com/v1beta")!, gemini: true)
        case "Groq": return Target(base: URL(string: "https://api.groq.com/openai/v1")!, gemini: false)
        case "Claude": return nil
        default:
            let s = d.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let u = URL(string: s), u.scheme == "https" || (u.scheme == "http" && u.host == "localhost") else { return nil }
            return Target(base: u, gemini: d.preset == "Custom" && d.style == "Gemini")
        }
    }

    /// Reaches `/models` with the key: 401/403 = key rejected, network error = can't reach, anything else = reachable.
    static func test(_ t: Target, key: String) async -> (Bool, String) {
        var req = URLRequest(url: t.base.appendingPathComponent("models"), timeoutInterval: 10)
        if t.gemini { req.setValue(key, forHTTPHeaderField: "x-goog-api-key") } else if !key.isEmpty { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            switch code {
            case 401, 403: return (false, "The provider rejected that key.")
            case 200..<300: return (true, "Connected. Omi can use this provider.")
            case 500...: return (false, "The provider had a problem (\(code)). Try again in a minute.")
            default: return (true, "Reached the provider. Omi will use it.")
            }
        } catch {
            return (false, "Couldn't reach that address. Check the URL and your internet.")
        }
    }

    static func rows(secrets: any SecretStore) -> [ConnectionRow] {
        let d = OmiIdentifiers.defaults
        var out: [ConnectionRow] = []
        for (base, slot, title) in [(Brain.openAIBaseKey, "openai", "OpenAI-compatible"), (Brain.geminiBaseKey, "gemini", "Gemini")] {
            guard let s = d.string(forKey: base), let host = URL(string: s)?.host else { continue }
            let hasKey = ((try? secrets.get(SecretKey.providerAPIKey(slot))) ?? nil)?.isEmpty == false
            out.append(ConnectionRow(id: slot, title: title, detail: host, status: hasKey ? "Connected" : "Key missing", ok: hasKey))
        }
        return out
    }
}
