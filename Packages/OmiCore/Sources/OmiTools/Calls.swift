import AppKit
import Contacts
import Foundation
import OmiResolve

/// The Mac's Contacts app as a person source (FaceTime calls). Asks for access only when a call needs it.
public struct MacContactsSource: ContactSource {
    public init() {}

    public func people() async throws -> [PersonCandidate] {
        let store = CNContactStore()
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized: break
        case .notDetermined:
            guard (try? await store.requestAccess(for: .contacts)) == true else { return [] }
        default: return []
        }
        let keys: [CNKeyDescriptor] = [
            CNContactGivenNameKey, CNContactFamilyNameKey, CNContactNicknameKey, CNContactOrganizationNameKey,
            CNContactPhoneNumbersKey, CNContactEmailAddressesKey,
        ] as [CNKeyDescriptor]
        return try await Task.detached {
            var out: [PersonCandidate] = []
            try store.enumerateContacts(with: CNContactFetchRequest(keysToFetch: keys)) { c, _ in
                let name = [c.givenName, c.familyName].filter { !$0.isEmpty }.joined(separator: " ")
                let display = name.isEmpty ? c.organizationName : name
                guard !display.isEmpty else { return }
                let phones = c.phoneNumbers.map { $0.value.stringValue }
                let mails = c.emailAddresses.map { String($0.value) }
                guard !phones.isEmpty || !mails.isEmpty else { return }
                var channels: Set<ContactChannel> = []
                if !phones.isEmpty { channels.insert(.phone) }
                if !mails.isEmpty { channels.insert(.email) }
                out.append(PersonCandidate(
                    id: c.identifier, displayName: display, nicknames: c.nickname.isEmpty ? [] : [c.nickname],
                    labels: c.organizationName.isEmpty ? [] : [c.organizationName], channels: channels,
                    detail: phones.first ?? mails.first, handles: phones + mails))
            }
            return out
        }.value
    }
}

/// Starts a FaceTime call (video or audio).
public enum FaceTimeCaller {
    /// `facetime://` or `facetime-audio://` URL for a phone number or email; nil if the handle is unusable.
    public static func url(handle: String, audio: Bool) -> URL? {
        let trimmed = handle.trimmingCharacters(in: .whitespaces)
        let cleaned = trimmed.contains("@") ? trimmed : trimmed.filter { $0.isNumber || $0 == "+" }
        guard !cleaned.isEmpty,
              let enc = cleaned.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "@.+-_"))) else { return nil }
        return URL(string: (audio ? "facetime-audio://" : "facetime://") + enc)
    }

    public static func place(handle: String, audio: Bool) async -> Bool {
        guard let url = url(handle: handle, audio: audio) else { return false }
        return await MainActor.run { NSWorkspace.shared.open(url) }
    }
}
