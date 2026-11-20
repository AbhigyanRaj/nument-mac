import Foundation

/// Reads digits the way a person would, in English or Roman Hinglish (Step 10.4, Appendix H).
struct SpokenForms {
    let language: SpokenLanguage
    var hinglish: Bool { language == .hinglish }

    static let months = [
        "January", "February", "March", "April", "May", "June", "July", "August", "September", "October",
        "November", "December",
    ]
    static let monthAlternation =
        "January|February|March|April|May|June|July|August|September|October|November|December|Jan|Feb|Mar|Apr|Jun|Jul|Aug|Sept|Sep|Oct|Nov|Dec"

    static func month(_ token: String) -> String? {
        let lower = token.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard lower.count >= 3 else { return nil }
        return months.first { $0.lowercased().hasPrefix(lower) }
    }

    // MARK: Patterns (order matters; see `apply`)

    static let isoDate = Pattern("\\b(\\d{4})-(\\d{1,2})-(\\d{1,2})\\b")
    static let numericDate = Pattern("\\b(\\d{1,2})/(\\d{1,2})/(\\d{4}|\\d{2})\\b")
    static let dayMonth = Pattern(
        "\\b(\\d{1,2})(?:st|nd|rd|th)?\\s+(\(monthAlternation))\\b\\.?(?:,?\\s+(\\d{4})\\b)?")
    static let monthDay = Pattern(
        "\\b(\(monthAlternation))\\.?\\s+(\\d{1,2})(?:st|nd|rd|th)?\\b(?:,?\\s+(\\d{4})\\b)?")
    static let clock = Pattern("\\b(\\d{1,2}):(\\d{2})(?:\\s*([AaPp])\\.?\\s?[Mm]\\b\\.?)?")
    static let hourAmPm = Pattern("\\b(\\d{1,2})(?:\\.(\\d{2}))?\\s*([AaPp])\\.?\\s?[Mm]\\b\\.?")
    static let money = Pattern(
        "(₹|\\$|€|£|\\bRs\\.?|\\bINR\\b|\\bUSD\\b)\\s?(\\d[\\d,]*(?:\\.\\d+)?)(?:\\s?(lakhs?|crores?|k|K|L|Cr|cr|mn|M)\\b)?")
    static let percent = Pattern("(\\d+(?:\\.\\d+)?)\\s?%")
    static let degrees = Pattern("(\\d+(?:\\.\\d+)?)\\s?°\\s?[CF]?\\b")
    static let ordinal = Pattern("\\b(\\d+)(st|nd|rd|th)\\b")
    static let units = Pattern(
        "\\b(\\d+(?:\\.\\d+)?)\\s?(mins?|minutes?|hrs?|hours?|secs?|km|kms|kg|kgs|GB|MB|TB|ms)\\b")
    static let phone = Pattern("(\\+91[\\s-]?)?\\b(\\d{5})[\\s-](\\d{5})\\b")
    static let longDigits = Pattern("(?<![\\d.,])\\b(?:0\\d{2,}|\\d{7,})\\b(?![.,]\\d)")
    static let range = Pattern("\\b(\\d+)\\s?[–—-]\\s?(\\d+)\\b")
    static let decimal = Pattern("\\b(\\d+)\\.(\\d+)\\b")
    static let grouped = Pattern("\\b\\d{1,3}(?:,\\d{2,3})+\\b")
    static let integer = Pattern("\\b\\d+\\b")
    static let hashNumber = Pattern("#(\\d+)\\b")
    static let yearContext = Pattern("(?:\\b(?:in|since|by|from|till|until|of|year|before|after|during)\\s+)$", caseInsensitive: true)

    func apply(_ input: String) -> String {
        var t = input
        t = Self.isoDate.replacing(in: t) { m in
            guard let y = int(m.group(1)), let mo = int(m.group(2)), let d = int(m.group(3)) else { return nil }
            return date(day: d, month: mo, year: y, monthFirst: false)
        }
        t = Self.numericDate.replacing(in: t) { m in
            guard let d = int(m.group(1)), let mo = int(m.group(2)), var y = int(m.group(3)) else { return nil }
            if y < 100 { y += 2_000 }
            return date(day: d, month: mo, year: y, monthFirst: false)
        }
        t = Self.dayMonth.replacing(in: t) { m in
            guard let d = int(m.group(1)), let name = m.group(2).flatMap(Self.month),
                let mo = Self.months.firstIndex(of: name)
            else { return nil }
            return date(day: d, month: mo + 1, year: int(m.group(3)), monthFirst: false)
        }
        t = Self.monthDay.replacing(in: t) { m in
            guard let d = int(m.group(2)), let name = m.group(1).flatMap(Self.month),
                let mo = Self.months.firstIndex(of: name)
            else { return nil }
            return date(day: d, month: mo + 1, year: int(m.group(3)), monthFirst: true)
        }
        t = Self.clock.replacing(in: t) { m in
            guard let h = int(m.group(1)), let mi = int(m.group(2)), h < 24, mi < 60 else { return nil }
            return time(hour: h, minute: mi, meridiem: m.group(3), keepsPeriod: m.text.hasSuffix("."))
        }
        t = Self.hourAmPm.replacing(in: t) { m in
            guard let h = int(m.group(1)), (1...12).contains(h) else { return nil }
            let mi = int(m.group(2)) ?? 0
            guard mi < 60 else { return nil }
            return time(hour: h, minute: mi, meridiem: m.group(3), keepsPeriod: m.text.hasSuffix("."))
        }
        t = Self.money.replacing(in: t) { m in
            money(symbol: m.group(1) ?? "", amount: m.group(2) ?? "", scale: m.group(3))
        }
        // "1,50,000" / "150,000" before the digit-run rules see "000".
        t = Self.grouped.replacing(in: t) { m in number(m.text) }
        t = Self.percent.replacing(in: t) { m in
            guard let n = m.group(1) else { return nil }
            return number(n) + " percent"
        }
        t = Self.degrees.replacing(in: t) { m in
            guard let n = m.group(1) else { return nil }
            return number(n) + (hinglish ? " degree" : (n == "1" ? " degree" : " degrees"))
        }
        t = Self.ordinal.replacing(in: t) { m in
            guard let n = int(m.group(1)) else { return nil }
            return hinglish ? HindiNumbers.ordinal(n) : EnglishNumbers.ordinal(n)
        }
        t = Self.units.replacing(in: t) { m in
            guard let n = m.group(1), let unit = m.group(2) else { return nil }
            return number(n) + " " + unitWord(unit, one: n == "1")
        }
        t = Self.hashNumber.replacing(in: t) { m in
            guard let n = m.group(1) else { return nil }
            return "number " + number(n)
        }
        t = Self.phone.replacing(in: t) { m in
            let prefix = m.group(1) != nil ? (hinglish ? "plus nau ek, " : "plus nine one, ") : ""
            return prefix + digits(m.group(2) ?? "") + ", " + digits(m.group(3) ?? "")
        }
        t = Self.longDigits.replacing(in: t) { m in digits(m.text) }
        t = Self.range.replacing(in: t) { m in
            guard let a = m.group(1), let b = m.group(2), a.count <= 4, b.count <= 4 else { return nil }
            return number(a) + (hinglish ? " se " : " to ") + number(b)
        }
        t = Self.decimal.replacing(in: t) { m in number(m.text) }
        t = Self.integer.replacing(in: t) { m in
            guard let n = Int(m.text) else { return nil }
            if !hinglish, (1_900...2_099).contains(n), Self.yearContext.matches(m.before(12)) {
                return EnglishNumbers.year(n)
            }
            return number(m.text)
        }
        return t
    }

    // MARK: Pieces

    func int(_ s: String?) -> Int? {
        guard let s else { return nil }
        return Int(s.replacingOccurrences(of: ",", with: ""))
    }

    func digits(_ s: String) -> String {
        hinglish ? HindiNumbers.digits(Substring(s)) : EnglishNumbers.digits(Substring(s))
    }

    /// "1,50,000" is Indian grouping; "150,000" Western.
    static func isIndianGrouping(_ s: String) -> Bool {
        let groups = s.split(separator: ".", maxSplits: 1).first?.split(separator: ",") ?? []
        guard groups.count >= 3 else { return false }
        return groups.dropFirst().dropLast().allSatisfy { $0.count == 2 } && groups.last?.count == 3
    }

    /// Any numeric literal: "1,200", "1.5", "42".
    func number(_ s: String, indian: Bool? = nil) -> String {
        let clean = s.replacingOccurrences(of: ",", with: "")
        let useIndian = indian ?? Self.isIndianGrouping(s)
        if let dot = clean.firstIndex(of: ".") {
            let whole = Int(clean[..<dot]) ?? 0
            let frac = clean[clean.index(after: dot)...]
            if hinglish {
                if frac == "5" {
                    switch whole {
                    case 1: return "dedh"
                    case 2: return "dhaai"
                    case 0: return "aadha"
                    default: return "saade " + HindiNumbers.cardinal(whole)
                    }
                }
                return HindiNumbers.cardinal(whole) + " point " + HindiNumbers.digits(frac)
            }
            return EnglishNumbers.cardinal(whole, indian: useIndian) + " point " + EnglishNumbers.digits(frac)
        }
        guard let n = Int(clean) else { return s }
        return hinglish ? HindiNumbers.cardinal(n) : EnglishNumbers.cardinal(n, indian: useIndian)
    }

    func date(day: Int, month: Int, year: Int?, monthFirst: Bool) -> String? {
        guard (1...31).contains(day), (1...12).contains(month) else { return nil }
        let monthName = Self.months[month - 1]
        let dayWords = hinglish ? HindiNumbers.cardinal(day) : EnglishNumbers.ordinal(day)
        var out = monthFirst ? "\(monthName) \(dayWords)" : "\(dayWords) \(monthName)"
        if let year {
            out += " " + (hinglish ? HindiNumbers.cardinal(year) : EnglishNumbers.year(year))
        }
        return out
    }

    func time(hour: Int, minute: Int, meridiem: String?, keepsPeriod: Bool) -> String {
        var period = meridiem.map { $0.lowercased() == "a" ? "AM" : "PM" }
        var h = hour
        if period == nil, hour >= 13 {
            period = "PM"
            h = hour - 12
        } else if period == nil, hour == 0 {
            period = "AM"
            h = 12
        } else if h == 0 {
            h = 12
        }
        if h > 12 { h -= 12 }
        let end = keepsPeriod ? "." : ""
        if hinglish {
            return hinglishTime(hour: h, minute: minute) + end
        }
        var words = EnglishNumbers.cardinal(h)
        if minute == 0 {
            if period == nil { words += " o'clock" }
        } else if minute < 10 {
            words += " oh " + EnglishNumbers.cardinal(minute)
        } else {
            words += " " + EnglishNumbers.cardinal(minute)
        }
        if let period { words += " " + period }
        return words + end
    }

    /// Appendix H: saade N, sava N, paune N+1, dedh, dhaai; "N baj kar M minute" otherwise.
    func hinglishTime(hour h: Int, minute: Int) -> String {
        let next = h % 12 + 1
        switch minute {
        case 0: return "\(HindiNumbers.hour(h)) baje"
        case 15: return "sava \(HindiNumbers.hour(h)) baje"
        case 30:
            if h == 1 { return "dedh baje" }
            if h == 2 { return "dhaai baje" }
            return "saade \(HindiNumbers.hour(h)) baje"
        case 45: return "paune \(HindiNumbers.hour(next)) baje"
        default: return "\(HindiNumbers.hour(h)) baj kar \(HindiNumbers.cardinal(minute)) minute"
        }
    }

    func money(symbol: String, amount: String, scale: String?) -> String? {
        let clean = amount.replacingOccurrences(of: ",", with: "")
        guard !clean.isEmpty else { return nil }
        let s = symbol.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let currency: (one: String, many: String, hiOne: String, hiMany: String, sub: String?, hiSub: String?)
        switch s {
        case "$", "usd": currency = ("dollar", "dollars", "dollar", "dollar", "cents", "cent")
        case "€": currency = ("euro", "euros", "euro", "euro", "cents", "cent")
        case "£": currency = ("pound", "pounds", "pound", "pound", "pence", "pence")
        default: currency = ("rupee", "rupees", "rupaya", "rupaye", "paise", "paise")
        }
        let isRupee = currency.one == "rupee"

        if let scale {
            // "₹2.5 lakh", "₹5k", "₹3 Cr".
            let scaleWord: String
            switch scale.lowercased() {
            case "k": scaleWord = hinglish ? "hazaar" : "thousand"
            case "l", "lakh", "lakhs": scaleWord = "lakh"
            case "cr", "crore", "crores": scaleWord = "crore"
            default: scaleWord = "million"
            }
            return number(amount) + " \(scaleWord) " + (hinglish ? currency.hiMany : currency.many)
        }

        let parts = clean.split(separator: ".", maxSplits: 1)
        guard let whole = Int(parts.first ?? "0") else { return nil }
        var fraction = 0
        if parts.count == 2 {
            let f = String(parts[1].prefix(2))
            fraction = (Int(f) ?? 0) * (f.count == 1 ? 10 : 1)
        }
        let indian = isRupee || Self.isIndianGrouping(amount)
        var out: String
        if hinglish {
            out = HindiNumbers.cardinal(whole) + " " + (whole == 1 ? currency.hiOne : currency.hiMany)
            if fraction > 0, let sub = currency.hiSub { out += " \(HindiNumbers.cardinal(fraction)) \(sub)" }
        } else {
            out = EnglishNumbers.cardinal(whole, indian: indian) + " " + (whole == 1 ? currency.one : currency.many)
            if fraction > 0, let sub = currency.sub { out += " \(EnglishNumbers.cardinal(fraction)) \(sub)" }
        }
        return out
    }

    func unitWord(_ unit: String, one: Bool) -> String {
        let key = unit.lowercased()
        if hinglish {
            switch key {
            case "min", "mins", "minute", "minutes": return "minute"
            case "hr", "hrs", "hour", "hours": return one ? "ghanta" : "ghante"
            case "sec", "secs": return "second"
            case "km", "kms": return "kilometre"
            case "kg", "kgs": return "kilo"
            case "ms": return "millisecond"
            default: return unit.map(String.init).joined(separator: " ")
            }
        }
        let word: (String, String)
        switch key {
        case "min", "mins", "minute", "minutes": word = ("minute", "minutes")
        case "hr", "hrs", "hour", "hours": word = ("hour", "hours")
        case "sec", "secs": word = ("second", "seconds")
        case "km", "kms": word = ("kilometre", "kilometres")
        case "kg", "kgs": word = ("kilo", "kilos")
        case "ms": word = ("millisecond", "milliseconds")
        default:
            let spelled = unit.map(String.init).joined(separator: " ")
            word = (spelled, spelled)
        }
        return one ? word.0 : word.1
    }
}
