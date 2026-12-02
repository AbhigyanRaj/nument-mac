import Foundation

/// What kind of irreversible or outward action needs the owner's OK.
public enum ComputerRiskCategory: String, Sendable, Equatable, Codable {
    case submit, send, post, pay, delete, security

    /// Card title.
    public var title: String {
        switch self {
        case .submit: "Submit"
        case .send: "Send"
        case .post: "Post"
        case .pay: "Pay or book"
        case .delete: "Delete"
        case .security: "Security setting"
        }
    }
}

/// The decision for one action.
public enum RiskDecision: Sendable, Equatable {
    case autonomous
    case confirm(ComputerRiskCategory, reason: String)
    case refuse(String)

    public var needsConfirmation: Bool { if case .confirm = self { return true } else { return false } }
}

/// Pure risk rules for computer-use actions (Step 4). Safe actions run without asking; submit / send / post / pay /
/// delete / security changes ask first; secrets (passwords, one-time codes, card numbers) are never typed.
public enum RiskClassifier {
    static func rx(_ p: String) -> NSRegularExpression {
        // Patterns are literals; a bad one is a programming error caught by the unit tests.
        try! NSRegularExpression(pattern: p, options: [.caseInsensitive])
    }

    static let payRx = rx(#"\b(pay|payment|place (your )?order|buy|purchase|checkout|check out|book now|confirm (booking|order|purchase|payment)|subscribe|donate|transfer|add money|upgrade|proceed to pay)\b"#)
    static let submitRx = rx(#"\b(submit|send response|finish|complete registration|register|apply now|sign up|confirm|save and submit)\b"#)
    static let sendRx = rx(#"\b(send|reply|reply all|forward)\b"#)
    static let postRx = rx(#"\b(post|publish|tweet|share|comment|retweet|repost)\b"#)
    static let deleteRx = rx(#"\b(delete|remove|discard|erase|trash|clear (all|form|history|data)|uninstall|empty|unsubscribe|leave (group|channel|workspace)|archive|reset)\b"#)
    static let securityRx = rx(#"\b(password|passcode|firewall|filevault|security|privacy|login items|sharing|remote (login|management)|screen sharing|lock screen|touch id|users|admin|gatekeeper|full disk access|accessibility|two[- ]factor|2fa|keychain|vpn)\b"#)
    static let secretFieldRx = rx(#"\b(password|passcode|pass code|otp|one[- ]?time|verification code|security code|cvv|cvc|card number|card no|pin|upi pin|secret|api key|token)\b"#)
    static let dangerousCommandRx = rx(#"(\brm\s+-|\bsudo\b|\bmkfs\b|\bdd\s+if=|\bshutdown\b|\breboot\b|git\s+push\s+(-f|--force)|\bkillall\b|>\s*/dev/|\bchmod\s+-R\b|\bdiskutil\s+erase)"#)

    /// Apps where Return in the composer sends a message.
    public static let messagingApps: [String] = ["slack", "whatsapp", "messages", "telegram", "discord", "teams", "signal",
                                                 "messenger", "mail", "outlook", "gmail", "instagram", "linkedin", "x.com", "twitter"]
    static let terminalApps = ["terminal", "iterm", "ghostty", "warp", "kitty", "alacritty"]

    static func matches(_ r: NSRegularExpression, _ s: String) -> Bool {
        r.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// Luhn-valid 13 to 19 digit run (a card number) inside text the agent was about to type.
    public static func looksLikeCardNumber(_ text: String) -> Bool {
        let digits = text.filter(\.isNumber)
        let compact = text.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "-", with: "")
        guard (13...19).contains(digits.count), compact.allSatisfy(\.isNumber) else { return false }
        var sum = 0
        for (i, ch) in digits.reversed().enumerated() {
            var d = ch.wholeNumberValue ?? 0
            if i % 2 == 1 { d *= 2; if d > 9 { d -= 9 } }
            sum += d
        }
        return sum % 10 == 0
    }

    /// - Parameters:
    ///   - target: the element acted on (nil for keys / points without an element).
    ///   - app: the target app's name (and host for web pages).
    ///   - hint: extra words describing the target when there's no element (CUA intent, element under the point).
    public static func classify(_ action: ComputerAction, target: UIElement?, app: String, url: String? = nil, hint: String? = nil) -> RiskDecision {
        let appLower = (app + " " + (url ?? "")).lowercased()
        let label = [target?.label, target?.context, hint].compactMap { $0 }.joined(separator: " ")
        let isMessaging = messagingApps.contains { appLower.contains($0) }
        let isTerminal = terminalApps.contains { appLower.contains($0) }
        let isSettings = appLower.contains("system settings") || appLower.contains("system preferences")

        switch action.op {
        case .type:
            let text = action.text ?? ""
            if target?.secure == true { return .refuse("That's a password, code or card field. I never type those; please type it yourself.") }
            if let t = target, t.isEditable || t.role == "other", matches(secretFieldRx, t.label + " " + (t.context ?? "")) {
                return .refuse("That's a password, code or card field. I never type those; please type it yourself.")
            }
            if looksLikeCardNumber(text) { return .refuse("That looks like a card number. I never type those.") }
            if action.enter == true {
                if isTerminal, matches(dangerousCommandRx, text) { return .confirm(.delete, reason: "Runs a command that can delete or change system state") }
                if isMessaging { return .confirm(.send, reason: "Pressing Return sends the message") }
                if matches(sendRx, label) { return .confirm(.send, reason: "Sends a message") }
            }
            return .autonomous
        case .key:
            let keys = (action.keys ?? "").lowercased()
            if ["cmd+delete", "cmd+backspace", "shift+cmd+delete", "cmd+shift+delete"].contains(keys) {
                return .confirm(.delete, reason: "Deletes the selection")
            }
            if keys == "enter" || keys == "return" || keys == "cmd+enter" || keys == "cmd+return" {
                if isMessaging { return .confirm(.send, reason: "Pressing Return sends the message") }
                if let t = target, matches(sendRx, t.label) { return .confirm(.send, reason: "Sends a message") }
                if matches(submitRx, label) { return .confirm(.submit, reason: "Submits") }
            }
            return .autonomous
        case .click, .doubleClick, .clickPoint, .rightClick:
            guard !label.isEmpty else { return .autonomous }
            // Opening a menu or a disclosure is never final.
            if let r = target?.role, ["textbox", "textarea", "checkbox", "radio", "option", "tab", "row", "cell", "listbox", "combobox"].contains(r) {
                if isSettings, r == "checkbox" || r == "switch", matches(securityRx, label) {
                    return .confirm(.security, reason: "Changes a security setting")
                }
                return .autonomous
            }
            let name = target?.label ?? hint ?? label
            if matches(payRx, name) { return .confirm(.pay, reason: "Pays, books or buys something") }
            if matches(deleteRx, name) { return .confirm(.delete, reason: "Deletes or removes something") }
            if matches(sendRx, name) { return .confirm(.send, reason: "Sends a message") }
            if matches(postRx, name) { return .confirm(.post, reason: "Posts publicly") }
            if matches(submitRx, name) { return .confirm(.submit, reason: "Submits") }
            if isSettings, matches(securityRx, label) { return .confirm(.security, reason: "Changes a security setting") }
            if target?.risky == true { return .confirm(.submit, reason: "Final action on this page") }
            return .autonomous
        case .check:
            if isSettings, matches(securityRx, label) { return .confirm(.security, reason: "Changes a security setting") }
            return .autonomous
        case .select:
            if isSettings, matches(securityRx, label) { return .confirm(.security, reason: "Changes a security setting") }
            return .autonomous
        case .openURL:
            let u = (action.url ?? "").lowercased()
            if u.contains("checkout") || u.contains("/pay") || u.contains("payment") { return .confirm(.pay, reason: "Opens a payment page") }
            return .autonomous
        case .menu:
            let item = (action.text ?? "").components(separatedBy: ">").last ?? ""
            if matches(payRx, item) { return .confirm(.pay, reason: "Pays, books or buys something") }
            if matches(deleteRx, item) { return .confirm(.delete, reason: "Deletes or removes something") }
            if matches(sendRx, item) { return .confirm(.send, reason: "Sends a message") }
            if matches(postRx, item) { return .confirm(.post, reason: "Posts publicly") }
            return .autonomous
        case .scroll, .wait, .openApp, .hover:
            return .autonomous
        }
    }
}
