import Foundation
import NaturalLanguage

/// One detected value in the outbound text.
struct Detection: Sendable {
    let range: Range<String.Index>
    let kind: MaskKind
    let secretKind: SecretKind?
    /// Higher wins when detections overlap.
    let priority: Int
    /// The real entity (contact ID) when known.
    let entityID: String?
    /// Key that makes the same real value map to the same token ("9876543210" for "+91 98765 43210").
    let canonical: String
}

/// Regex and data detectors from Appendix H (`detectors.json`). Stateless.
enum Detectors {
    // Priorities: secrets > known entities > email > phone > link > address > amount > NLTagger names.
    static let pSecret = 100, pKnown = 90, pEmail = 80, pPhone = 70, pLink = 60, pAddress = 50, pAmount = 40, pName = 30

    private static func re(_ pattern: String, _ options: NSRegularExpression.Options = [.caseInsensitive]) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern, options: options)
    }

    struct Patterns: @unchecked Sendable {
        // NSRegularExpression is immutable and documented thread-safe for matching.
        let email = re(#"\b[A-Z0-9._%+-]+@[A-Z0-9-]+(?:\.[A-Z0-9-]+)*\.[A-Z]{2,}\b"#)
        let indianMobile = re(#"(?<![\d+])(?:\+91[\s-]?|0)?[6-9]\d{9}(?!\d)"#, [])
        let indianMobileSpaced = re(#"(?<![\d+])(?:\+91[\s-]?|0)?[6-9]\d{4}[\s-]\d{5}(?!\d)"#, [])
        let otp = re(#"\b(?:otp|code|verification|pin|passcode)\b\D{0,15}?(\d{4,8})(?!\d)"#)
        let password = re(#"\b(?:password|passwd|pwd|pass)\b\s*(?:is|hai|:|=|-)?\s*([^\s,;]{4,})"#)
        let amountPrefix = re(#"(?:₹|\brs\.?|\binr)\s?\d[\d,]*(?:\.\d+)?(?:\s?(?:k|lakh|lakhs|crore|cr)\b)?"#)
        let amountSuffix = re(#"\b\d[\d,]*(?:\.\d+)?\s?(?:k\b\s?)?(?:rupees|rupaye|rupaiye|rupay|rupiya|rupiye|rs|bucks|lakh|lakhs|crore|hazaar|hazar|thousand)\b"#)
        let bareNumber = re(#"(?<![\d.,₹/@:-])\d[\d,]{0,8}(?:\.\d+)?(?:\s?k\b)?(?![\d.,@:/-]?\d)"#)
        let moneyContext = re(#"\b(?:bhej|bheje|bheja|bhejo|bhejna|bhejdo|bhej\s?diye|bhej\s?diya|paid|pay|payment|transfer|transferred|send money|sent money|upi|gpay|paytm|phonepe|rupaye|rupay|rupees|udhaar|udhar|loan|salary|rent|fees|kharcha|debited|credited|balance|refund|bill)\b"#)
        let upi = re(#"(?<![\w.-])[\w.-]{2,}@[A-Za-z]{2,}\b(?![.@-]?[A-Za-z0-9])"#)
        let ifsc = re(#"\b[A-Z]{4}0[A-Z0-9]{6}\b"#, [])
        let pan = re(#"\b[A-Z]{5}\d{4}[A-Z]\b"#, [])
        let aadhaar = re(#"(?<![\d-])[2-9]\d{3}[\s-]?\d{4}[\s-]?\d{4}(?![\d-])"#, [])
        let cardCandidate = re(#"(?<!\d)(?:\d[ -]?){12,18}\d(?!\d)"#, [])
        let account = re(#"\b(?:a/c|acct|account|khata)(?:\s*(?:no|number|num|#))?\.?\s*(?:is|:|-)?\s*(\d{9,18})(?!\d)"#)
        let longToken = re(#"[A-Za-z0-9_\-+/=.]{24,}"#, [])
    }

    static let patterns = Patterns()

    struct DataDetector: @unchecked Sendable {
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.phoneNumber.rawValue
            | NSTextCheckingResult.CheckingType.link.rawValue | NSTextCheckingResult.CheckingType.address.rawValue)
    }

    static let dataDetector = DataDetector()

    // MARK: - Helpers

    static func matches(_ regex: NSRegularExpression?, in text: String) -> [NSTextCheckingResult] {
        guard let regex else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    static func range(_ r: NSRange, in text: String) -> Range<String.Index>? {
        guard r.location != NSNotFound else { return nil }
        return Range(r, in: text)
    }

    static func digits(_ s: Substring) -> String { String(s.filter(\.isWholeNumber)) }

    /// Phone canonical form: last 10 digits (so "+91 98765 43210" == "9876543210").
    static func phoneKey(_ s: Substring) -> String {
        let d = digits(s)
        return d.count > 10 ? String(d.suffix(10)) : d
    }

    static func luhnValid(_ digits: String) -> Bool {
        var sum = 0
        for (i, ch) in digits.reversed().enumerated() {
            guard var n = ch.wholeNumberValue else { return false }
            if i % 2 == 1 {
                n *= 2
                if n > 9 { n -= 9 }
            }
            sum += n
        }
        return sum % 10 == 0
    }

    /// Shannon entropy in bits per character.
    static func entropy(_ s: Substring) -> Double {
        var counts: [Character: Int] = [:]
        for c in s { counts[c, default: 0] += 1 }
        let n = Double(s.count)
        return counts.values.reduce(0) { acc, c in
            let p = Double(c) / n
            return acc - p * log2(p)
        }
    }

    /// High-entropy token (API key): ≥ 24 chars, at least 3 character classes, entropy > 3.5 bits/char.
    static func looksLikeKey(_ s: Substring) -> Bool {
        guard s.count >= 24 else { return false }
        if s.hasPrefix("http") || s.hasPrefix("//") || s.contains("://") { return false }
        // File paths ("/Users/me/Pictures/Goa", "~/Desktop/notes") are not keys.
        if s.hasPrefix("/") || s.hasPrefix("~/") { return false }
        // Paths and domains ("docs.google.com/document/d/…") are links, not keys.
        if s.contains("/") && s.contains(".") { return false }
        var classes = 0
        if s.contains(where: \.isLowercase) { classes += 1 }
        if s.contains(where: \.isUppercase) { classes += 1 }
        if s.contains(where: \.isNumber) { classes += 1 }
        if s.contains(where: { "_-+/=".contains($0) }) { classes += 1 }
        return classes >= 3 && entropy(s) > 3.5
    }

    // MARK: - Secrets (C4, never reversible)

    static func secrets(in text: String) -> [Detection] {
        var out: [Detection] = []
        func add(_ r: Range<String.Index>, _ kind: SecretKind) {
            out.append(Detection(range: r, kind: .secret, secretKind: kind, priority: pSecret, entityID: nil,
                                 canonical: "secret"))
        }
        for m in matches(patterns.otp, in: text) {
            if let r = range(m.range(at: 1), in: text) { add(r, .otp) }
        }
        for m in matches(patterns.password, in: text) {
            if let r = range(m.range(at: 1), in: text) { add(r, .password) }
        }
        for m in matches(patterns.cardCandidate, in: text) {
            guard let r = range(m.range, in: text) else { continue }
            let d = digits(text[r])
            if d.count >= 13 && d.count <= 19 && luhnValid(d) { add(r, .card) }
        }
        for m in matches(patterns.aadhaar, in: text) {
            if let r = range(m.range, in: text) { add(r, .aadhaar) }
        }
        for m in matches(patterns.pan, in: text) {
            if let r = range(m.range, in: text) { add(r, .pan) }
        }
        for m in matches(patterns.ifsc, in: text) {
            if let r = range(m.range, in: text) { add(r, .ifsc) }
        }
        for m in matches(patterns.upi, in: text) {
            if let r = range(m.range, in: text) { add(r, .upi) }
        }
        for m in matches(patterns.account, in: text) {
            if let r = range(m.range(at: 1), in: text) { add(r, .bankAccount) }
        }
        for m in matches(patterns.longToken, in: text) {
            if let r = range(m.range, in: text), looksLikeKey(text[r]) { add(r, .apiKey) }
        }
        return out
    }

    // MARK: - Personal data (C2/C3)

    static func emails(in text: String) -> [Detection] {
        matches(patterns.email, in: text).compactMap { m in
            guard let r = range(m.range, in: text) else { return nil }
            return Detection(range: r, kind: .email, secretKind: nil, priority: pEmail, entityID: nil,
                             canonical: text[r].lowercased())
        }
    }

    static func phonesAndLinksAndAddresses(in text: String) -> [Detection] {
        var out: [Detection] = []
        for regex in [patterns.indianMobile, patterns.indianMobileSpaced] {
            for m in matches(regex, in: text) {
                guard let r = range(m.range, in: text) else { continue }
                out.append(Detection(range: r, kind: .phone, secretKind: nil, priority: pPhone, entityID: nil,
                                     canonical: phoneKey(text[r])))
            }
        }
        guard let detector = dataDetector.detector else { return out }
        for m in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let r = range(m.range, in: text) else { continue }
            switch m.resultType {
            case .phoneNumber:
                let d = digits(text[r])
                // Short numbers (prices, years, order counts) are not phones.
                guard d.count >= 8 else { continue }
                out.append(Detection(range: r, kind: .phone, secretKind: nil, priority: pPhone, entityID: nil,
                                     canonical: phoneKey(text[r])))
            case .link:
                // Keep scheme + host; mask path and query.
                guard let url = m.url, url.scheme?.lowercased() != "mailto" else { continue }
                let s = text[r]
                let hostStart = s.range(of: "://")?.upperBound ?? s.startIndex
                guard let sep = s[hostStart...].firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) else { continue }
                let maskStart = s[sep] == "/" ? s.index(after: sep) : sep
                guard maskStart < r.upperBound else { continue }
                out.append(Detection(range: maskStart..<r.upperBound, kind: .link, secretKind: nil, priority: pLink,
                                     entityID: nil, canonical: String(s)))
            case .address:
                out.append(Detection(range: r, kind: .address, secretKind: nil, priority: pAddress, entityID: nil,
                                     canonical: text[r].lowercased()))
            default:
                continue
            }
        }
        return out
    }

    static func amounts(in text: String) -> [Detection] {
        var out: [Detection] = []
        for regex in [patterns.amountPrefix, patterns.amountSuffix] {
            for m in matches(regex, in: text) {
                guard let r = range(m.range, in: text) else { continue }
                out.append(Detection(range: r, kind: .amount, secretKind: nil, priority: pAmount, entityID: nil,
                                     canonical: text[r].lowercased()))
            }
        }
        // Hinglish money talk without a currency word: "Rahul ko 5000 bhej diye".
        let contexts = matches(patterns.moneyContext, in: text).compactMap { range($0.range, in: text) }
        guard !contexts.isEmpty else { return out }
        for m in matches(patterns.bareNumber, in: text) {
            guard let r = range(m.range, in: text) else { continue }
            let d = digits(text[r])
            guard var value = Int(d) else { continue }
            if text[r].lowercased().hasSuffix("k") { value *= 1000 }
            guard value >= 50 else { continue }
            if d.count == 4, (1900...2100).contains(value) { continue } // years
            let near = contexts.contains { c in
                let gap = c.lowerBound > r.upperBound ? text.distance(from: r.upperBound, to: c.lowerBound)
                    : (r.lowerBound > c.upperBound ? text.distance(from: c.upperBound, to: r.lowerBound) : 0)
                return gap <= 30
            }
            if near {
                out.append(Detection(range: r, kind: .amount, secretKind: nil, priority: pAmount - 1, entityID: nil,
                                     canonical: d))
            }
        }
        return out
    }

    /// Command words NLTagger glues onto a following name at the start of a request.
    static let leadingNonNames: Set<String> = [
        "message", "tell", "call", "email", "mail", "text", "ask", "ping", "remind", "send", "reply", "whatsapp", "video", "hey",
        "hi", "hello", "ok", "okay", "please", "dear", "thanks", "thank", "forward", "wish", "invite", "meet", "schedule",
    ]

    /// Unknown person names via NLTagger (Roman-script Indian names work reasonably).
    static func taggedNames(in text: String, skip: (String) -> Bool) -> [Detection] {
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        var out: [Detection] = []
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .nameType,
                             options: [.omitWhitespace, .omitPunctuation, .joinNames]) { tag, r in
            guard tag == .personalName else { return true }
            // A sentence-initial command word joins the name ("Message Rahul", "Ask Claude Code"): drop it, and drop
            // words that are never masked.
            var span = r
            while let space = text[span].firstIndex(of: " ") {
                let word = String(text[span.lowerBound..<space])
                guard leadingNonNames.contains(word.lowercased()) || skip(word) else { break }
                span = text.index(after: space)..<span.upperBound
            }
            let s = String(text[span])
            // Names start with a capital letter; lowercase hits are usually common words.
            guard let first = s.first, first.isUppercase, s.count >= 3, !skip(s), !leadingNonNames.contains(s.lowercased()) else {
                return true
            }
            out.append(Detection(range: span, kind: .person, secretKind: nil, priority: pName, entityID: nil,
                                 canonical: "name:" + PrivacyText.nameKey(s)))
            return true
        }
        return out
    }
}
