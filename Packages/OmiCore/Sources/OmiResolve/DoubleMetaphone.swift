/// Double Metaphone (Lawrence Philips), ported to Swift from the MIT/Apache reference implementations.
/// Works on ASCII letters; returns primary and alternate keys of at most `maxLength` characters.
public struct DoubleMetaphone: Sendable {
    public let maxLength: Int

    public init(maxLength: Int = 4) {
        self.maxLength = maxLength
    }

    public struct Keys: Sendable, Hashable {
        public let primary: String
        public let alternate: String
    }

    public func encode(_ input: String) -> Keys {
        var v: [UInt8] = []
        v.reserveCapacity(input.utf8.count)
        for c in input.utf8 {
            if c >= 0x61 && c <= 0x7A { v.append(c - 32) } else if (c >= 0x41 && c <= 0x5A) || c == 0x20 { v.append(c) }
        }
        while v.last == 0x20 { v.removeLast() }
        guard !v.isEmpty else { return Keys(primary: "", alternate: "") }
        var state = Encoder(value: v, maxLength: maxLength)
        state.run()
        return Keys(primary: String(decoding: state.primary, as: UTF8.self),
                    alternate: String(decoding: state.alternate, as: UTF8.self))
    }
}

private struct Encoder {
    let value: [UInt8]
    let maxLength: Int
    let slavoGermanic: Bool
    var primary: [UInt8] = []
    var alternate: [UInt8] = []

    init(value: [UInt8], maxLength: Int) {
        self.value = value
        self.maxLength = maxLength
        let s = String(decoding: value, as: UTF8.self)
        slavoGermanic = s.contains("W") || s.contains("K") || s.contains("CZ") || s.contains("WITZ")
    }

    var length: Int { value.count }
    var isComplete: Bool { primary.count >= maxLength && alternate.count >= maxLength }

    func at(_ i: Int) -> UInt8 { (i >= 0 && i < value.count) ? value[i] : 0 }

    func isVowel(_ c: UInt8) -> Bool {
        c == 0x41 || c == 0x45 || c == 0x49 || c == 0x4F || c == 0x55 || c == 0x59
    }

    func has(_ start: Int, _ len: Int, _ options: String...) -> Bool {
        guard start >= 0, start + len <= value.count else { return false }
        for o in options {
            let ob = Array(o.utf8)
            if ob.count != len { continue }
            var eq = true
            for k in 0..<len where value[start + k] != ob[k] {
                eq = false
                break
            }
            if eq { return true }
        }
        return false
    }

    mutating func add(_ p: String, _ a: String? = nil) {
        appendPrimary(p)
        appendAlternate(a ?? p)
    }

    mutating func appendPrimary(_ s: String) {
        for c in s.utf8 where primary.count < maxLength { primary.append(c) }
    }

    mutating func appendAlternate(_ s: String) {
        for c in s.utf8 where alternate.count < maxLength { alternate.append(c) }
    }

    mutating func run() {
        var i = 0
        if has(0, 2, "GN", "KN", "PN", "WR", "PS") { i = 1 }
        while !isComplete && i < length {
            let c = at(i)
            switch c {
            case 0x41, 0x45, 0x49, 0x4F, 0x55, 0x59: // vowels
                if i == 0 { add("A") }
                i += 1
            case 0x42: // B
                add("P"); i = at(i + 1) == 0x42 ? i + 2 : i + 1
            case 0x43: i = handleC(i)
            case 0x44: i = handleD(i)
            case 0x46: add("F"); i = at(i + 1) == 0x46 ? i + 2 : i + 1
            case 0x47: i = handleG(i)
            case 0x48: i = handleH(i)
            case 0x4A: i = handleJ(i)
            case 0x4B: add("K"); i = at(i + 1) == 0x4B ? i + 2 : i + 1
            case 0x4C: i = handleL(i)
            case 0x4D: add("M"); i = conditionM0(i) ? i + 2 : i + 1
            case 0x4E: add("N"); i = at(i + 1) == 0x4E ? i + 2 : i + 1
            case 0x50: i = handleP(i)
            case 0x51: add("K"); i = at(i + 1) == 0x51 ? i + 2 : i + 1
            case 0x52: i = handleR(i)
            case 0x53: i = handleS(i)
            case 0x54: i = handleT(i)
            case 0x56: add("F"); i = at(i + 1) == 0x56 ? i + 2 : i + 1
            case 0x57: i = handleW(i)
            case 0x58: i = handleX(i)
            case 0x5A: i = handleZ(i)
            default: i += 1
            }
        }
    }

    // MARK: Letters

    mutating func handleC(_ index: Int) -> Int {
        var i = index
        if conditionC0(i) {
            add("K"); i += 2
        } else if i == 0 && has(i, 6, "CAESAR") {
            add("S"); i += 2
        } else if has(i, 2, "CH") {
            i = handleCH(i)
        } else if has(i, 2, "CZ") && !has(i - 2, 4, "WICZ") {
            add("S", "X"); i += 2
        } else if has(i + 1, 3, "CIA") {
            add("X"); i += 3
        } else if has(i, 2, "CC") && !(i == 1 && at(0) == 0x4D) {
            return handleCC(i)
        } else if has(i, 2, "CK", "CG", "CQ") {
            add("K"); i += 2
        } else if has(i, 2, "CI", "CE", "CY") {
            if has(i, 3, "CIO", "CIE", "CIA") { add("S", "X") } else { add("S") }
            i += 2
        } else {
            add("K")
            if has(i + 1, 2, " C", " Q", " G") {
                i += 3
            } else if has(i + 1, 1, "C", "K", "Q") && !has(i + 1, 2, "CE", "CI") {
                i += 2
            } else {
                i += 1
            }
        }
        return i
    }

    func conditionC0(_ i: Int) -> Bool {
        if has(i, 4, "CHIA") { return true }
        if i <= 1 { return false }
        if isVowel(at(i - 2)) { return false }
        if !has(i - 1, 3, "ACH") { return false }
        let c = at(i + 2)
        return (c != 0x49 && c != 0x45) || has(i - 2, 6, "BACHER", "MACHER")
    }

    mutating func handleCC(_ i: Int) -> Int {
        if has(i + 2, 1, "I", "E", "H") && !has(i + 2, 2, "HU") {
            if (i == 1 && at(i - 1) == 0x41) || has(i - 1, 5, "UCCEE", "UCCES") {
                add("KS")
            } else {
                add("X")
            }
            return i + 3
        }
        add("K")
        return i + 2
    }

    mutating func handleCH(_ i: Int) -> Int {
        if i > 0 && has(i, 4, "CHAE") {
            add("K", "X"); return i + 2
        }
        if conditionCH0(i) || conditionCH1(i) {
            add("K"); return i + 2
        }
        if i > 0 {
            if has(0, 2, "MC") { add("K") } else { add("X", "K") }
        } else {
            add("X")
        }
        return i + 2
    }

    func conditionCH0(_ i: Int) -> Bool {
        if i != 0 { return false }
        if !has(i + 1, 5, "HARAC", "HARIS") && !has(i + 1, 3, "HOR", "HYM", "HIA", "HEM") { return false }
        if has(0, 5, "CHORE") { return false }
        return true
    }

    func conditionCH1(_ i: Int) -> Bool {
        has(0, 4, "VAN ", "VON ") || has(0, 3, "SCH") || has(i - 2, 6, "ORCHES", "ARCHIT", "ORCHID")
            || has(i + 2, 1, "T", "S")
            || ((has(i - 1, 1, "A", "O", "U", "E") || i == 0)
                && (has(i + 2, 1, "L", "R", "N", "M", "B", "H", "F", "V", "W", " ") || i + 1 == length - 1))
    }

    mutating func handleD(_ i: Int) -> Int {
        if has(i, 2, "DG") {
            if has(i + 2, 1, "I", "E", "Y") { add("J"); return i + 3 }
            add("TK"); return i + 2
        }
        if has(i, 2, "DT", "DD") { add("T"); return i + 2 }
        add("T")
        return i + 1
    }

    mutating func handleG(_ index: Int) -> Int {
        var i = index
        if at(i + 1) == 0x48 {
            return handleGH(i)
        } else if at(i + 1) == 0x4E {
            if i == 1 && isVowel(at(0)) && !slavoGermanic {
                add("KN", "N")
            } else if !has(i + 2, 2, "EY") && at(i + 1) != 0x59 && !slavoGermanic {
                add("N", "KN")
            } else {
                add("KN")
            }
            i += 2
        } else if has(i + 1, 2, "LI") && !slavoGermanic {
            add("KL", "L"); i += 2
        } else if i == 0 && (at(i + 1) == 0x59
                    || has(i + 1, 2, "ES", "EP", "EB", "EL", "EY", "IB", "IL", "IN", "IE", "EI", "ER")) {
            add("K", "J"); i += 2
        } else if (has(i + 1, 2, "ER") || at(i + 1) == 0x59) && !has(0, 6, "DANGER", "RANGER", "MANGER")
                    && !has(i - 1, 1, "E", "I") && !has(i - 1, 3, "RGY", "OGY") {
            add("K", "J"); i += 2
        } else if has(i + 1, 1, "E", "I", "Y") || has(i - 1, 4, "AGGI", "OGGI") {
            if has(0, 4, "VAN ", "VON ") || has(0, 3, "SCH") || has(i + 1, 2, "ET") {
                add("K")
            } else if has(i + 1, 3, "IER") {
                add("J")
            } else {
                add("J", "K")
            }
            i += 2
        } else if at(i + 1) == 0x47 {
            i += 2; add("K")
        } else {
            i += 1; add("K")
        }
        return i
    }

    mutating func handleGH(_ i: Int) -> Int {
        if i > 0 && !isVowel(at(i - 1)) {
            add("K"); return i + 2
        }
        if i == 0 {
            if at(i + 2) == 0x49 { add("J") } else { add("K") }
            return i + 2
        }
        if (i > 1 && has(i - 2, 1, "B", "H", "D")) || (i > 2 && has(i - 3, 1, "B", "H", "D"))
            || (i > 3 && has(i - 4, 1, "B", "H")) {
            return i + 2
        }
        if i > 2 && at(i - 1) == 0x55 && has(i - 3, 1, "C", "G", "L", "R", "T") {
            add("F")
        } else if i > 0 && at(i - 1) != 0x49 {
            add("K")
        }
        return i + 2
    }

    mutating func handleH(_ i: Int) -> Int {
        if (i == 0 || isVowel(at(i - 1))) && isVowel(at(i + 1)) {
            add("H"); return i + 2
        }
        return i + 1
    }

    mutating func handleJ(_ i: Int) -> Int {
        if has(i, 4, "JOSE") || has(0, 4, "SAN ") {
            if (i == 0 && at(i + 4) == 0x20) || length == 4 || has(0, 4, "SAN ") {
                add("H")
            } else {
                add("J", "H")
            }
            return i + 1
        }
        if i == 0 && !has(i, 4, "JOSE") {
            add("J", "A")
        } else if isVowel(at(i - 1)) && !slavoGermanic && (at(i + 1) == 0x41 || at(i + 1) == 0x4F) {
            add("J", "H")
        } else if i == length - 1 {
            appendPrimary("J")
        } else if !has(i + 1, 1, "L", "T", "K", "S", "N", "M", "B", "Z") && !has(i - 1, 1, "S", "K", "L") {
            add("J")
        }
        return at(i + 1) == 0x4A ? i + 2 : i + 1
    }

    mutating func handleL(_ i: Int) -> Int {
        if at(i + 1) == 0x4C {
            if conditionL0(i) { appendPrimary("L") } else { add("L") }
            return i + 2
        }
        add("L")
        return i + 1
    }

    func conditionL0(_ i: Int) -> Bool {
        if i == length - 3 && has(i - 1, 4, "ILLO", "ILLA", "ALLE") { return true }
        return (has(length - 2, 2, "AS", "OS") || has(length - 1, 1, "A", "O")) && has(i - 1, 4, "ALLE")
    }

    func conditionM0(_ i: Int) -> Bool {
        if at(i + 1) == 0x4D { return true }
        return has(i - 1, 3, "UMB") && (i + 1 == length - 1 || has(i + 2, 2, "ER"))
    }

    mutating func handleP(_ i: Int) -> Int {
        if at(i + 1) == 0x48 { add("F"); return i + 2 }
        add("P")
        return has(i + 1, 1, "P", "B") ? i + 2 : i + 1
    }

    mutating func handleR(_ i: Int) -> Int {
        if i == length - 1 && !slavoGermanic && has(i - 2, 2, "IE") && !has(i - 4, 2, "ME", "MA") {
            appendAlternate("R")
        } else {
            add("R")
        }
        return at(i + 1) == 0x52 ? i + 2 : i + 1
    }

    mutating func handleS(_ i: Int) -> Int {
        if has(i - 1, 3, "ISL", "YSL") { return i + 1 }
        if i == 0 && has(i, 5, "SUGAR") { add("X", "S"); return i + 1 }
        if has(i, 2, "SH") {
            if has(i + 1, 4, "HEIM", "HOEK", "HOLM", "HOLZ") { add("S") } else { add("X") }
            return i + 2
        }
        if has(i, 3, "SIO", "SIA") || has(i, 4, "SIAN") {
            if slavoGermanic { add("S") } else { add("S", "X") }
            return i + 3
        }
        if (i == 0 && has(i + 1, 1, "M", "N", "L", "W")) || has(i + 1, 1, "Z") {
            add("S", "X")
            return has(i + 1, 1, "Z") ? i + 2 : i + 1
        }
        if has(i, 2, "SC") { return handleSC(i) }
        if i == length - 1 && has(i - 2, 2, "AI", "OI") {
            appendAlternate("S")
        } else {
            add("S")
        }
        return has(i + 1, 1, "S", "Z") ? i + 2 : i + 1
    }

    mutating func handleSC(_ i: Int) -> Int {
        if at(i + 2) == 0x48 {
            if has(i + 3, 2, "OO", "ER", "EN", "UY", "ED", "EM") {
                if has(i + 3, 2, "ER", "EN") { add("X", "SK") } else { add("SK") }
            } else if i == 0 && !isVowel(at(3)) && at(3) != 0x57 {
                add("X", "S")
            } else {
                add("X")
            }
        } else if has(i + 2, 1, "I", "E", "Y") {
            add("S")
        } else {
            add("SK")
        }
        return i + 3
    }

    mutating func handleT(_ i: Int) -> Int {
        if has(i, 4, "TION") { add("X"); return i + 3 }
        if has(i, 3, "TIA", "TCH") { add("X"); return i + 3 }
        if has(i, 2, "TH") || has(i, 3, "TTH") {
            if has(i + 2, 2, "OM", "AM") || has(0, 4, "VAN ", "VON ") || has(0, 3, "SCH") {
                add("T")
            } else {
                add("0", "T")
            }
            return i + 2
        }
        add("T")
        return has(i + 1, 1, "T", "D") ? i + 2 : i + 1
    }

    mutating func handleW(_ i: Int) -> Int {
        if has(i, 2, "WR") { add("R"); return i + 2 }
        if i == 0 && (isVowel(at(i + 1)) || has(i, 2, "WH")) {
            if isVowel(at(i + 1)) { add("A", "F") } else { add("A") }
            return i + 1
        }
        if (i == length - 1 && isVowel(at(i - 1))) || has(i - 1, 5, "EWSKI", "EWSKY", "OWSKI", "OWSKY")
            || has(0, 3, "SCH") {
            appendAlternate("F")
            return i + 1
        }
        if has(i, 4, "WICZ", "WITZ") { add("TS", "FX"); return i + 4 }
        return i + 1
    }

    mutating func handleX(_ i: Int) -> Int {
        if i == 0 { add("S"); return i + 1 }
        if !(i == length - 1 && (has(i - 3, 3, "IAU", "EAU") || has(i - 2, 2, "AU", "OU"))) {
            add("KS")
        }
        return has(i + 1, 1, "C", "X") ? i + 2 : i + 1
    }

    mutating func handleZ(_ i: Int) -> Int {
        if at(i + 1) == 0x48 { add("J"); return i + 2 }
        if has(i + 1, 2, "ZO", "ZI", "ZA") || (slavoGermanic && i > 0 && at(i - 1) != 0x54) {
            add("S", "TS")
        } else {
            add("S")
        }
        return at(i + 1) == 0x5A ? i + 2 : i + 1
    }
}
