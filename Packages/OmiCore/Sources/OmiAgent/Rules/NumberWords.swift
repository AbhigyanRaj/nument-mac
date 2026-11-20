import Foundation
import OmiResolve

/// Spoken numbers in English and Hindi (Appendix H, `numbers-hi.json`).
public enum NumberWords {
    /// Hindi number words 1–100 (common romanizations), plus hazaar and lakh. Mirrors `Lexicons/numbers-hi.json`.
    public static let hindi: [String: Int] = {
        var t: [String: Int] = [:]
        let rows: [(Int, [String])] = [
            (1, ["ek"]), (2, ["do"]), (3, ["teen", "tin"]), (4, ["chaar", "char"]), (5, ["paanch", "panch"]),
            (6, ["chhe", "chhah", "chah", "chhai", "che"]), (7, ["saat"]), (8, ["aath", "ath"]), (9, ["nau"]),
            (10, ["das", "dus"]), (11, ["gyarah", "gyaarah", "gyara"]), (12, ["barah", "baarah", "bara"]),
            (13, ["terah", "tera"]), (14, ["chaudah", "chauda"]), (15, ["pandrah", "pandra"]), (16, ["solah", "sola"]),
            (17, ["satrah", "satra"]), (18, ["atharah", "attharah", "athara"]), (19, ["unnees", "unees", "unnis"]),
            (20, ["bees", "bis"]), (21, ["ikkees", "ikkis"]), (22, ["baais", "bais"]), (23, ["teis"]),
            (24, ["chaubees", "chaubis"]), (25, ["pachchees", "pachees", "pachis", "pacchis"]),
            (26, ["chhabbees", "chabbis"]), (27, ["sattaees", "sattais"]), (28, ["atthaees", "athais", "atthais"]),
            (29, ["untees", "unatis"]), (30, ["tees", "tis"]), (31, ["iktees", "ikattees", "ikatis"]),
            (32, ["battees", "battis"]), (33, ["taintees", "tentis"]), (34, ["chauntees", "chautees", "chautis"]),
            (35, ["paintees", "paintis"]), (36, ["chhattees", "chattis"]), (37, ["saintees", "saintis"]),
            (38, ["adtees", "artees", "adtis"]), (39, ["untaalees", "untalis"]), (40, ["chaalees", "chalis"]),
            (41, ["iktaalees", "iktalis"]), (42, ["bayaalees", "bayalis"]), (43, ["taintaalees", "tentalis"]),
            (44, ["chavaalees", "chauvalis"]), (45, ["paintaalees", "paintalis"]), (46, ["chhiyaalees", "chiyalis"]),
            (47, ["saintaalees", "saintalis"]), (48, ["adtaalees", "adtalis"]), (49, ["unchaas", "unchas"]),
            (50, ["pachaas", "pachas"]), (51, ["ikyaavan", "ikyavan"]), (52, ["baavan", "bavan"]),
            (53, ["tirpan", "tirepan"]), (54, ["chauvan", "chauvvan"]), (55, ["pachpan"]), (56, ["chhappan", "chappan"]),
            (57, ["sattaavan", "sattavan"]), (58, ["atthaavan", "athavan"]), (59, ["unsath", "unsaath"]),
            (60, ["saath", "sath"]), (61, ["iksath", "iksaath"]), (62, ["baasath", "basath"]), (63, ["tirsath", "tresath"]),
            (64, ["chausath", "chausaath"]), (65, ["painsath", "painsaath"]), (66, ["chhiyaasath", "chiyasath"]),
            (67, ["sadsath", "sarsath"]), (68, ["adsath", "arsath"]), (69, ["unhattar"]), (70, ["sattar"]),
            (71, ["ikhattar"]), (72, ["bahattar"]), (73, ["tihattar"]), (74, ["chauhattar"]), (75, ["pachhattar", "pachattar"]),
            (76, ["chhihattar", "chihattar"]), (77, ["satattar", "sathattar"]), (78, ["athattar"]), (79, ["unyaasi", "unasi"]),
            (80, ["assi", "assee"]), (81, ["ikyaasi", "ikyasi"]), (82, ["bayaasi", "bayasi"]), (83, ["tiraasi", "tirasi"]),
            (84, ["chauraasi", "chaurasi"]), (85, ["pachaasi", "pachasi"]), (86, ["chhiyaasi", "chiyasi"]),
            (87, ["sattaasi", "sattasi"]), (88, ["atthaasi", "athasi"]), (89, ["navaasi", "navasi"]),
            (90, ["nabbe", "nabbay"]), (91, ["ikyaanve", "ikyanve"]), (92, ["baanve", "banve"]), (93, ["tiraanve", "tiranve"]),
            (94, ["chauraanve", "chauranve"]), (95, ["pachaanve", "pachanve"]), (96, ["chhiyaanve", "chiyanve"]),
            (97, ["sattaanve", "sattanve"]), (98, ["atthaanve", "athanve"]), (99, ["ninyaanve", "ninyanve"]),
            (100, ["sau", "ek sau"]), (1000, ["hazaar", "hazar"]), (100_000, ["lakh", "laakh"]),
        ]
        for (n, words) in rows {
            for w in words { t[w] = n }
        }
        return t
    }()

    static let englishUnits: [String: Int] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9,
        "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16,
        "seventeen": 17, "eighteen": 18, "nineteen": 19,
    ]

    static let englishTens: [String: Int] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fourty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80,
        "ninety": 90,
    ]

    /// Spelling-tolerant key for number words: lowercase, aa→a, ee→i, oo→u, w→v, doubled letters collapsed.
    /// Keeps "h" digraphs so "saat" (7) and "saath" (60) stay different.
    static func key(_ s: String) -> String {
        var t = s.lowercased()
        t = t.replacingOccurrences(of: "ee", with: "i").replacingOccurrences(of: "oo", with: "u")
            .replacingOccurrences(of: "w", with: "v")
        var out = ""
        var last: Character?
        for c in t where c != last {
            out.append(c)
            last = c
        }
        return out
    }

    private static let hindiByKey: [String: Int] = {
        var t: [String: Int] = [:]
        for (w, n) in hindi where !w.contains(" ") { t[key(w)] = t[key(w)] ?? n }
        return t
    }()

    /// Whether a word is a Hindi number word (used for Hinglish reply detection).
    public static func isHindiNumber(_ word: String) -> Bool { hindiByKey[key(word)] != nil }

    /// Parses a whole token span as a number: "30", "thirty", "thirty five", "a hundred", "tees", "pachaas",
    /// "ek sau", "1.5". Returns nil unless every token is consumed.
    public static func parse(_ tokens: [String]) -> Double? {
        guard !tokens.isEmpty else { return nil }
        if tokens.count == 1, let t = tokens.first {
            if let d = Double(t), t.first?.isNumber == true { return d }
            if let n = englishUnits[t] ?? englishTens[t] { return Double(n) }
            if t == "hundred" { return 100 }
            if let n = hindiByKey[key(t)] { return Double(n) }
            return nil
        }
        if tokens.count == 2, let a = tokens.first, let b = tokens.last {
            if let tens = englishTens[a], let unit = englishUnits[b], unit > 0, unit < 10 { return Double(tens + unit) }
            if (a == "a" || a == "one" || a == "ek"), b == "hundred" || key(b) == key("sau") { return 100 }
        }
        return nil
    }
}
