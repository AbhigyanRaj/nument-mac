/// String similarity measures on ASCII byte arrays (fast enough for 2,000 contacts per query).
public enum Similarity {
    /// Jaro-Winkler similarity in 0...1 (prefix scale 0.1, up to 4 prefix characters).
    public static func jaroWinkler(_ a: String, _ b: String) -> Double {
        jaroWinkler(Array(a.utf8), Array(b.utf8))
    }

    public static func jaroWinkler(_ a: [UInt8], _ b: [UInt8]) -> Double {
        a.withUnsafeBufferPointer { pa in b.withUnsafeBufferPointer { pb in jaroWinkler(pa, pb) } }
    }

    /// Allocation-free Jaro-Winkler on raw buffers.
    public static func jaroWinkler(_ pa: UnsafeBufferPointer<UInt8>, _ pb: UnsafeBufferPointer<UInt8>) -> Double {
        let la = pa.count, lb = pb.count
        if la == 0 || lb == 0 { return (la == 0 && lb == 0) ? 1 : 0 }
        let window = max(0, max(la, lb) / 2 - 1)
        return withUnsafeTemporaryAllocation(of: Bool.self, capacity: la + lb) { flags -> Double in
            flags.initialize(repeating: false)
            var matches = 0
            for i in 0..<la {
                let lo = max(0, i - window), hi = min(lb - 1, i + window)
                if lo > hi { continue }
                var j = lo
                while j <= hi {
                    if !flags[la + j] && pa[i] == pb[j] {
                        flags[i] = true
                        flags[la + j] = true
                        matches += 1
                        break
                    }
                    j += 1
                }
            }
            if matches == 0 { return 0 }
            var transpositions = 0
            var k = 0
            for i in 0..<la where flags[i] {
                while !flags[la + k] { k += 1 }
                if pa[i] != pb[k] { transpositions += 1 }
                k += 1
            }
            let m = Double(matches)
            let jaro = (m / Double(la) + m / Double(lb) + (m - Double(transpositions / 2)) / m) / 3
            var prefix = 0
            let maxPrefix = min(4, min(la, lb))
            while prefix < maxPrefix && pa[prefix] == pb[prefix] { prefix += 1 }
            return jaro + Double(prefix) * 0.1 * (1 - jaro)
        }
    }

    /// Normalized Indel similarity (2·LCS / total length), the "ratio" used by fuzzy matchers.
    public static func ratio(_ a: [UInt8], _ b: [UInt8]) -> Double {
        let total = a.count + b.count
        if total == 0 { return 1 }
        if a.isEmpty || b.isEmpty { return 0 }
        if a == b { return 1 }
        return Double(2 * lcsLength(a, b)) / Double(total)
    }

    public static func ratio(_ a: String, _ b: String) -> Double {
        ratio(Array(a.utf8), Array(b.utf8))
    }

    static func lcsLength(_ a: [UInt8], _ b: [UInt8]) -> Int {
        a.withUnsafeBufferPointer { pa in b.withUnsafeBufferPointer { pb in lcsLength(pa, pb) } }
    }

    static func lcsLength(_ pa: UnsafeBufferPointer<UInt8>, _ pb: UnsafeBufferPointer<UInt8>) -> Int {
        let n = pb.count
        return withUnsafeTemporaryAllocation(of: Int.self, capacity: 2 * (n + 1)) { buf -> Int in
            buf.initialize(repeating: 0)
            var prev = 0, cur = n + 1
            for i in 0..<pa.count {
                let ca = pa[i]
                buf[cur] = 0
                for j in 0..<n {
                    if ca == pb[j] {
                        buf[cur + j + 1] = buf[prev + j] + 1
                    } else {
                        buf[cur + j + 1] = max(buf[prev + j + 1], buf[cur + j])
                    }
                }
                swap(&prev, &cur)
            }
            return buf[prev + n]
        }
    }

    /// Indel ratio on raw buffers.
    public static func ratio(_ pa: UnsafeBufferPointer<UInt8>, _ pb: UnsafeBufferPointer<UInt8>) -> Double {
        let total = pa.count + pb.count
        if total == 0 { return 1 }
        if pa.isEmpty || pb.isEmpty { return 0 }
        return Double(2 * lcsLength(pa, pb)) / Double(total)
    }

    /// Levenshtein edit distance.
    public static func levenshtein(_ a: String, _ b: String) -> Int {
        let x = Array(a.utf8), y = Array(b.utf8)
        if x.isEmpty { return y.count }
        if y.isEmpty { return x.count }
        var prev = Array(0...y.count)
        var cur = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            cur[0] = i
            for j in 1...y.count {
                let cost = x[i - 1] == y[j - 1] ? 0 : 1
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &cur)
        }
        return prev[y.count]
    }

    /// Token-set ratio: 1.0 when one side's tokens are all contained in the other ("rahul" vs "rahul mehta").
    public static func tokenSetRatio(_ a: [String], _ b: [String]) -> Double {
        let sa = Set(a), sb = Set(b)
        if sa.isEmpty || sb.isEmpty { return 0 }
        let inter = sa.intersection(sb).sorted()
        let diffA = sa.subtracting(sb).sorted()
        let diffB = sb.subtracting(sa).sorted()
        if !inter.isEmpty && (diffA.isEmpty || diffB.isEmpty) { return 1 }
        let sect = inter.joined(separator: " ")
        let t1 = ([sect] + diffA).filter { !$0.isEmpty }.joined(separator: " ")
        let t2 = ([sect] + diffB).filter { !$0.isEmpty }.joined(separator: " ")
        let b1 = Array(t1.utf8), b2 = Array(t2.utf8)
        var best = ratio(b1, b2)
        if !sect.isEmpty {
            let bs = Array(sect.utf8)
            best = max(best, ratio(bs, b1), ratio(bs, b2))
        }
        return best
    }

    public static func tokenSetRatio(_ a: String, _ b: String) -> Double {
        tokenSetRatio(a.split(separator: " ").map(String.init), b.split(separator: " ").map(String.init))
    }
}
