import Foundation

/// English number words. Indian grouping (lakh, crore) for rupee amounts and Indian-grouped digits.
public enum EnglishNumbers {
    static let ones = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve",
        "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen",
    ]
    static let tens = ["", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"]

    static func below100(_ n: Int) -> String {
        if n < 20 { return ones[n] }
        let t = tens[n / 10]
        return n % 10 == 0 ? t : "\(t)-\(ones[n % 10])"
    }

    static func below1000(_ n: Int) -> String {
        let h = n / 100, r = n % 100
        if h == 0 { return below100(r) }
        return r == 0 ? "\(ones[h]) hundred" : "\(ones[h]) hundred \(below100(r))"
    }

    /// Cardinal words. `indian` uses lakh/crore. 1,100–1,999 reads "twelve hundred" (Step 10.4 example).
    public static func cardinal(_ value: Int, indian: Bool = false) -> String {
        if value < 0 { return "minus " + cardinal(-value, indian: indian) }
        if value < 1_000 { return below1000(value) }
        if (1_100...1_999).contains(value), (value / 100) % 10 != 0 {
            let r = value % 100
            return r == 0 ? "\(below100(value / 100)) hundred" : "\(below100(value / 100)) hundred \(below100(r))"
        }
        var parts: [String] = []
        var n = value
        if indian {
            let units: [(Int, String)] = [(10_000_000, "crore"), (100_000, "lakh"), (1_000, "thousand")]
            for (size, name) in units where n >= size {
                let count = n / size
                parts.append("\(cardinal(count, indian: true)) \(name)")
                n %= size
            }
        } else {
            let units: [(Int, String)] = [(1_000_000_000, "billion"), (1_000_000, "million"), (1_000, "thousand")]
            for (size, name) in units where n >= size {
                parts.append("\(below1000(n / size)) \(name)")
                n %= size
            }
        }
        if n > 0 { parts.append(below1000(n)) }
        return parts.joined(separator: " ")
    }

    static let ordinalIrregular = [
        "one": "first", "two": "second", "three": "third", "five": "fifth", "eight": "eighth", "nine": "ninth",
        "twelve": "twelfth",
    ]

    public static func ordinal(_ value: Int) -> String {
        let words = cardinal(value)
        // Change only the last word ("twenty-one" → "twenty-first").
        var head = ""
        var last = words
        if let space = words.lastIndex(where: { $0 == " " || $0 == "-" }) {
            head = String(words[...space])
            last = String(words[words.index(after: space)...])
        }
        let lastOrdinal: String
        if let irregular = ordinalIrregular[last] {
            lastOrdinal = irregular
        } else if last.hasSuffix("y") {
            lastOrdinal = last.dropLast() + "ieth"
        } else {
            lastOrdinal = last + "th"
        }
        return head + lastOrdinal
    }

    /// Year reading: 2026 → "twenty twenty-six", 2005 → "two thousand five", 1999 → "nineteen ninety-nine".
    public static func year(_ value: Int) -> String {
        guard (1_000...2_999).contains(value) else { return cardinal(value) }
        if (2_000...2_009).contains(value) { return cardinal(value) }
        let hi = value / 100, lo = value % 100
        if lo == 0 { return "\(below100(hi)) hundred" }
        if lo < 10 { return "\(below100(hi)) oh \(ones[lo])" }
        return "\(below100(hi)) \(below100(lo))"
    }

    public static func digits(_ text: Substring) -> String {
        text.compactMap { $0.wholeNumberValue }.map { ones[$0] }.joined(separator: " ")
    }
}

/// Hindi number words in Roman script (Appendix H spellings where given).
public enum HindiNumbers {
    /// 0…99: every Hindi number below 100 is its own word.
    public static let words: [String] = [
        "shunya", "ek", "do", "teen", "chaar", "paanch", "chhe", "saat", "aath", "nau",
        "das", "gyaarah", "baarah", "terah", "chaudah", "pandrah", "solah", "satrah", "athaarah", "unnees",
        "bees", "ikkees", "baaees", "teyees", "chaubees", "pachees", "chhabbees", "sattaaees", "atthaaees", "untees",
        "tees", "ikattees", "battees", "taintees", "chauntees", "paintees", "chhattees", "saintees", "adtees", "untaalees",
        "chaalees", "iktaalees", "bayaalees", "taintaalees", "chavaalees", "paintaalees", "chhiyaalees", "saintaalees",
        "adtaalees", "unchaas",
        "pachaas", "ikyaavan", "baavan", "tirpan", "chauvan", "pachpan", "chhappan", "sattaavan", "atthaavan", "unsath",
        "saath", "iksath", "baasath", "tirsath", "chaunsath", "painsath", "chhiyaasath", "sadsath", "adsath", "unhattar",
        "sattar", "ikhattar", "bahattar", "tihattar", "chauhattar", "pachhattar", "chhihattar", "sathattar", "athhattar",
        "unaasi",
        "assi", "ikyaasi", "bayaasi", "tiraasi", "chauraasi", "pachaasi", "chhiyaasi", "sattaasi", "athaasi", "navaasi",
        "nabbe", "ikyaanve", "baanve", "tiraanve", "chauraanve", "pachaanve", "chhiyaanve", "sattaanve", "atthaanve",
        "ninyaanve",
    ]

    /// Cardinal words with sau/hazaar/lakh/crore. 1,100–1,999 reads "baarah sau" (Step 10.4 example).
    public static func cardinal(_ value: Int) -> String {
        if value < 0 { return "minus " + cardinal(-value) }
        if value < 100 { return words[value] }
        if (1_100...1_999).contains(value), (value / 100) % 10 != 0 {
            let r = value % 100
            return r == 0 ? "\(words[value / 100]) sau" : "\(words[value / 100]) sau \(words[r])"
        }
        var parts: [String] = []
        var n = value
        let units: [(Int, String)] = [(10_000_000, "crore"), (100_000, "lakh"), (1_000, "hazaar"), (100, "sau")]
        for (size, name) in units where n >= size {
            parts.append("\(cardinal(n / size)) \(name)")
            n %= size
        }
        if n > 0 { parts.append(words[n]) }
        return parts.joined(separator: " ")
    }

    /// Ordinals: pehla, doosra, teesra, chautha, chhatha; else "<n>vaan" (paanchvaan).
    public static func ordinal(_ value: Int) -> String {
        switch value {
        case 1: return "pehla"
        case 2: return "doosra"
        case 3: return "teesra"
        case 4: return "chautha"
        case 6: return "chhatha"
        default: return cardinal(value) + "vaan"
        }
    }

    public static func digits(_ text: Substring) -> String {
        text.compactMap { $0.wholeNumberValue }.map { words[$0] }.joined(separator: " ")
    }

    /// Hour words for clock times, 1…12 ("ek" … "baarah").
    public static func hour(_ h: Int) -> String { words[h] }
}
