import Foundation
import Testing
@testable import OmiResolve

struct ResolveCase: Sendable, CustomTestStringConvertible {
    enum Expect: Sendable {
        case pick(String)
        /// Must ask, and the choices must include these IDs.
        case ask([String])
        case notFound
    }

    let query: String
    let expect: Expect
    var channel: ContactChannel?
    /// Ambiguity cases: a silent pick here is the worst failure.
    var ambiguous: Bool { if case .ask = expect { return true } else { return false } }

    init(_ query: String, _ expect: Expect, channel: ContactChannel? = nil) {
        self.query = query
        self.expect = expect
        self.channel = channel
    }

    var testDescription: String { "\"\(query)\"" }
}

let resolverCases: [ResolveCase] = [
    // Emoji names, repeated letters, nicknames
    .init("Sukkuuu 🐣", .pick("sukku")),
    .init("sukkuuu", .pick("sukku")),
    .init("sukku", .pick("sukku")),
    .init("Sukku", .pick("sukku")),
    .init("SUKKU", .pick("sukku")),
    .init("sukkuu", .pick("sukku")),
    .init("sukkuuuuuu", .pick("sukku")),
    .init("sukku ko", .pick("sukku")),
    .init("sukku ji", .pick("sukku")),
    .init("सुक्कू", .pick("sukku")),
    // ASR typos for sukku
    .init("suku", .pick("sukku")),
    .init("sukhu", .pick("sukku")),
    .init("shukku", .pick("sukku")),
    .init("shuku", .pick("sukku")),
    .init("sookoo", .pick("sukku")),
    .init("sukkoo", .pick("sukku")),
    // Mother
    .init("maa", .pick("mom")),
    .init("ma", .pick("mom")),
    .init("mom", .pick("mom")),
    .init("Mom ❤️", .pick("mom")),
    .init("mummy", .pick("mom")),
    .init("mumma", .pick("mom")),
    .init("mommy", .pick("mom")),
    .init("mother", .pick("mom")),
    .init("ammi", .pick("mom")),
    .init("maa ko", .pick("mom")),
    .init("meri maa", .pick("mom")),
    .init("mummyyy", .pick("mom")),
    .init("mummy ji", .pick("mom")),
    .init("माँ", .pick("mom")),
    .init("मम्मी", .pick("mom")),
    .init("my mom", .pick("mom")),
    // Father
    .init("papa", .pick("papa")),
    .init("papa ji", .pick("papa")),
    .init("dad", .pick("papa")),
    .init("daddy", .pick("papa")),
    .init("pappa", .pick("papa")),
    .init("father", .pick("papa")),
    .init("पापा", .pick("papa")),
    .init("pitaji", .pick("papa")),
    // Mama ambiguity: maternal uncle (Hindi) vs mother (English)
    .init("mama", .ask(["mom", "mamaji"])),
    .init("Mama", .ask(["mom", "mamaji"])),
    .init("mama ko", .ask(["mom", "mamaji"])),
    .init("mama ji", .pick("mamaji")),
    .init("mamu", .pick("mamaji")),
    .init("mamaji", .pick("mamaji")),
    // Two Rahuls
    .init("rahul", .ask(["rahul.m", "rahul.o"])),
    .init("Rahul", .ask(["rahul.m", "rahul.o"])),
    .init("rahul ko", .ask(["rahul.m", "rahul.o"])),
    .init("राहुल", .ask(["rahul.m", "rahul.o"])),
    .init("raahul", .ask(["rahul.m", "rahul.o"])),
    .init("Rahul Mehta", .pick("rahul.m")),
    .init("rahul mehta", .pick("rahul.m")),
    .init("mehta", .pick("rahul.m")),
    .init("rahul mehtaa", .pick("rahul.m")),
    .init("office wala rahul", .pick("rahul.o")),
    .init("office wale rahul", .pick("rahul.o")),
    .init("rahul office", .pick("rahul.o")),
    .init("Rahul (Office)", .pick("rahul.o")),
    // Two Priyas
    .init("priya", .ask(["priya.s", "priya.c"])),
    .init("priya sharma", .pick("priya.s")),
    .init("college wali priya", .pick("priya.c")),
    .init("iiitd wali priya", .pick("priya.c")),
    // Siblings and relationship words
    .init("sister", .pick("sukku")),
    .init("behen", .pick("sukku")),
    .init("meri behen", .pick("sukku")),
    .init("bhaiya", .pick("bhaiya")),
    .init("bhai", .pick("bhaiya")),
    .init("brother", .pick("bhaiya")),
    .init("bro", .pick("bhaiya")),
    .init("amit bhai", .pick("amit")),
    .init("amit", .pick("amit")),
    .init("nani", .pick("nani")),
    .init("naani", .pick("nani")),
    .init("dadi", .pick("dadi")),
    .init("chachu", .pick("chachu")),
    .init("chacha", .pick("chachu")),
    .init("boss", .pick("ankit")),
    .init("mera boss", .pick("ankit")),
    .init("wife", .pick("wifey")),
    .init("biwi", .pick("wifey")),
    .init("wifey", .pick("wifey")),
    .init("neha didi", .pick("neha")),
    .init("neha", .pick("neha")),
    .init("sharma uncle", .pick("sharma.uncle")),
    // Devanagari contacts and queries
    .init("suresh", .pick("suresh")),
    .init("सुरेश", .pick("suresh")),
    .init("arjun", .pick("arjun")),
    .init("arjun sharma", .pick("arjun")),
    .init("अर्जुन", .pick("arjun")),
    .init("pooja", .pick("pooja")),
    .init("puja", .pick("pooja")),
    .init("पूजा", .pick("pooja")),
    // Near names
    .init("aditi", .pick("aditi")),
    .init("aditya", .pick("aditya")),
    .init("aditya kumar", .pick("aditya")),
    .init("zoya", .pick("zoya")),
    .init("joya", .pick("zoya")),
    .init("vikram", .pick("vikram")),
    .init("vicky", .pick("vikram")),
    .init("vikky", .pick("vikram")),
    .init("shreya", .pick("shreya")),
    .init("sreya", .pick("shreya")),
    .init("shriya", .pick("shreya")),
    .init("ankit", .pick("ankit")),
    .init("ankit gupta", .pick("ankit")),
    .init("kabir", .pick("kabir")),
    .init("kabeer", .pick("kabir")),
    .init("faizan", .pick("faizan")),
    .init("gaurav", .pick("gaurav")),
    .init("gourav", .pick("gaurav")),
    .init("ishan", .pick("ishaan")),
    .init("karan", .pick("karan")),
    .init("kunal", .pick("kunal")),
    .init("lakshmi aunty", .pick("lakshmi")),
    .init("manish", .pick("manish")),
    .init("nikhil", .pick("nikhil")),
    .init("om prakash", .pick("om")),
    .init("rohit", .pick("rohit")),
    .init("tanvi", .pick("tanvi")),
    .init("varun", .pick("varun")),
    .init("wasim", .pick("waseem")),
    .init("yash", .pick("yash")),
    .init("bhavesh", .pick("bhavesh")),
    .init("harsh", .pick("harsh")),
    .init("meenakshi", .pick("meenakshi")),
    .init("minakshi", .pick("meenakshi")),
    .init("jatin", .pick("jatin")),
    // Not found
    .init("Elon", .notFound),
    .init("xyz", .notFound),
    .init("Tushar", .notFound),
    .init("Deepika", .notFound),
    .init("jiju", .notFound),
    .init("bhabhi", .notFound),
    .init("🐣", .notFound),
    .init("", .notFound),
]

@Suite("PersonResolver table")
struct PersonResolverTableTests {
    static let resolver = PersonResolver(people: Fixtures.people, lexicon: Fixtures.lexicon)

    @Test(arguments: resolverCases)
    func resolves(_ c: ResolveCase) {
        let r = Self.resolver.resolve(c.query, context: ResolutionContext(channel: c.channel))
        switch c.expect {
        case .pick(let id):
            #expect(r.picked?.id == id, "got \(Self.describe(r))")
        case .ask(let ids):
            #expect(r.isAsk, "got \(Self.describe(r))")
            let got = Set(r.choices.map(\.id))
            #expect(Set(ids).isSubset(of: got), "got \(Self.describe(r))")
        case .notFound:
            #expect(r.isNotFound, "got \(Self.describe(r))")
        }
    }

    @Test func tableAccuracy() {
        var correct = 0
        var wrongSilentPicks = 0
        for c in resolverCases {
            let r = Self.resolver.resolve(c.query)
            switch c.expect {
            case .pick(let id): if r.picked?.id == id { correct += 1 }
            case .ask(let ids):
                if r.isAsk && Set(ids).isSubset(of: Set(r.choices.map(\.id))) { correct += 1 }
                if r.picked != nil { wrongSilentPicks += 1 }
            case .notFound: if r.isNotFound { correct += 1 }
            }
        }
        let accuracy = Double(correct) / Double(resolverCases.count)
        #expect(resolverCases.count >= 100)
        #expect(accuracy >= 0.97, "accuracy \(accuracy)")
        #expect(wrongSilentPicks == 0)
    }

    static func describe(_ r: Resolution<PersonCandidate>) -> String {
        switch r {
        case .pick(let s): return "pick \(s.candidate.id) \(s.score) \(s.reason)"
        case .ask(let c, let q): return "ask \(c.map { "\($0.candidate.id)=\(String(format: "%.2f", $0.score))" }) \(q)"
        case .notFound(let m): return "notFound \(m)"
        }
    }
}

@Suite("PersonResolver behaviour")
struct PersonResolverBehaviourTests {
    @Test func askWordingIsShortWithOptions() {
        let r = PersonResolverTableTests.resolver.resolve("rahul")
        guard case .ask(let choices, let question) = r else {
            Issue.record("expected ask")
            return
        }
        #expect(choices.count >= 2 && choices.count <= 3)
        #expect(question.contains("Rahul Mehta") && question.contains("Rahul (Office)") && question.contains(" or "))
        #expect(question.hasSuffix("?"))
    }

    @Test func hinglishQuestion() {
        let r = PersonResolverTableTests.resolver.resolve("rahul", context: .init(language: .hi))
        if case .ask(_, let q) = r { #expect(q.contains(" ya ")) } else { Issue.record("expected ask") }
    }

    @Test func notFoundCopy() {
        let r = PersonResolverTableTests.resolver.resolve("Elon")
        if case .notFound(let m) = r {
            #expect(m == "I don't see anyone called 'Elon'. Who do you mean?")
        } else { Issue.record("expected notFound") }
    }

    @Test func channelBreaksTie() {
        // WhatsApp task: only Rahul Mehta has WhatsApp; email task: only Rahul (Office) has email.
        let r = PersonResolverTableTests.resolver
        let wa = r.rank("rahul", context: .init(channel: .whatsapp))
        let mail = r.rank("rahul", context: .init(channel: .email))
        #expect(wa.first?.candidate.id == "rahul.m")
        #expect(mail.first?.candidate.id == "rahul.o")
    }

    @Test func learningRemovesTheQuestion() async throws {
        let service = PersonResolutionService(
            source: InMemoryContactSource(Fixtures.people), aliasStore: InMemoryAliasStore(), lexicon: Fixtures.lexicon)
        let first = try await service.resolve("rahul")
        #expect(first.isAsk)
        await service.learn(query: "rahul", personID: "rahul.o")
        let second = try await service.resolve("Rahul")
        #expect(second.picked?.id == "rahul.o")
        let third = try await service.resolve("rahul ko")
        #expect(third.picked?.id == "rahul.o")
    }

    @Test func mamaAskThenRemember() async throws {
        let service = PersonResolutionService(
            source: InMemoryContactSource(Fixtures.people), aliasStore: InMemoryAliasStore(), lexicon: Fixtures.lexicon)
        #expect(try await service.resolve("mama").isAsk)
        await service.learn(query: "mama", personID: "mom")
        #expect(try await service.resolve("mama").picked?.id == "mom")
    }

    @Test func correctionCreatesAlias() async throws {
        let store = InMemoryAliasStore()
        let service = PersonResolutionService(
            source: InMemoryContactSource(Fixtures.people), aliasStore: store, lexicon: Fixtures.lexicon)
        // "No, sukku is Sukkuuu 🐣" style correction for a nickname that doesn't look like the name.
        #expect(try await service.resolve("chotu").isNotFound)
        await service.learn(query: "chotu", personID: "sukku")
        #expect(try await service.resolve("chotu").picked?.id == "sukku")
        let aliases = await store.all()
        #expect(aliases.contains { $0.key == "chotu" && $0.entityID == "sukku" && $0.source == .learned })
    }

    @Test func manualAliasFromSettings() {
        let snapshot = AliasSnapshot([Alias(key: "maa", entityID: "mamaji", source: .manual)])
        let r = PersonResolverTableTests.resolver.resolve("maa", aliases: snapshot)
        #expect(r.picked?.id == "mamaji")
    }

    @Test func roleFromMemoryFact() {
        let people = [Fixtures.p("x", "Ritu"), Fixtures.p("y", "Kavya", roles: ["SISTER"])]
        let r = PersonResolver(people: people, lexicon: Fixtures.lexicon).resolve("didi")
        #expect(r.picked?.id == "y")
    }

    @Test func mamaWithOnlyMotherPicksMother() {
        let people = [Fixtures.p("m", "Mummy"), Fixtures.p("r", "Rohan")]
        let r = PersonResolver(people: people, lexicon: Fixtures.lexicon).resolve("mama")
        #expect(r.picked?.id == "m")
    }

    @Test func emptyContactList() {
        let r = PersonResolver(people: [], lexicon: Fixtures.lexicon).resolve("maa")
        #expect(r.isNotFound)
    }
}

@Suite("PersonResolver performance")
struct PersonResolverPerformanceTests {
    static func syntheticPeople(_ n: Int) -> [PersonCandidate] {
        let first = ["Rahul", "Priya", "Amit", "Neha", "Vikram", "Sneha", "Arjun", "Kavya", "Rohan", "Isha", "Karan",
                     "Pooja", "Aditya", "Ananya", "Siddharth", "Meera", "Varun", "Tanvi", "Nikhil", "Riya"]
        let last = ["Sharma", "Verma", "Gupta", "Mehta", "Iyer", "Reddy", "Khan", "Singh", "Patel", "Das", "Nair",
                    "Joshi", "Kapoor", "Malhotra", "Chopra", "Bose", "Rao", "Pillai", "Jain", "Agarwal"]
        let emoji = ["", " 🐣", " ❤️", " 😎", " 🌸", ""]
        var out: [PersonCandidate] = []
        for i in 0..<n {
            let name = "\(first[i % first.count]) \(last[(i / first.count) % last.count])\(emoji[i % emoji.count])\(i >= 400 ? " \(i)" : "")"
            out.append(PersonCandidate(id: "p\(i)", displayName: name, nicknames: i % 7 == 0 ? ["Nick\(i)"] : [],
                                       channels: [.whatsapp], frequencyScore: Double(i % 10) / 10))
        }
        return out
    }

    @Test func resolvesTwoThousandContactsFast() {
        let resolver = PersonResolver(people: Self.syntheticPeople(2000) + Fixtures.people, lexicon: Fixtures.lexicon)
        let queries = ["sukku", "maa", "rahul sharma", "shukku", "office wala rahul", "priya", "xyzzy", "राहुल"]
        _ = resolver.resolve("warm up")
        let clock = ContinuousClock()
        var worst = Duration.zero
        for q in queries {
            // Best of 3 runs: tests run in parallel, so a single sample includes scheduler noise.
            var best = Duration.seconds(10)
            for _ in 0..<3 { best = min(best, clock.measure { _ = resolver.resolve(q) }) }
            worst = max(worst, best)
        }
        // Budget: ≤ 15 ms per resolution (Step 15.5). Debug builds run ~25× slower (measured ≤ 4 ms release, ~100 ms debug).
        #if DEBUG
        let budget = Duration.milliseconds(200)
        #else
        let budget = Duration.milliseconds(15)
        #endif
        #expect(worst <= budget, "worst \(worst)")
    }
}

@Suite("Normalization and phonetics")
struct NormalizationTests {
    @Test func specExample() {
        let n = NameNormalizer.normalize("Sukkuuu 🐣")
        #expect(n.displayNorm == "sukkuuu")
        #expect(n.squash == "suku")
        #expect(DoubleMetaphone().encode(n.folded).primary == "SK")
    }

    @Test(arguments: [
        ("Mom ❤️", "mom"), ("Papa ji", "papa"), ("राहुल", "rahul"), ("माँ", "ma"), ("मम्मी", "mammi"),
        ("José", "jose"), ("Rahul (Office)", "rahul office"), ("  Priya   Sharma ", "priya sharma"),
        ("Shreya 🌸✨", "shreya"), ("अर्जुन शर्मा", "arjun sarma"), ("O'Brien", "obrien"),
    ])
    func core(_ input: String, _ expected: String) {
        #expect(NameNormalizer.normalize(input).core == expected)
    }

    @Test func honorificsRemembered() {
        let n = NameNormalizer.normalize("Rahul Bhaiya")
        #expect(n.core == "rahul")
        #expect(n.honorifics == ["bhaiya"])
        #expect(NameNormalizer.normalize("Didi").core == "didi")
    }

    @Test(arguments: [("sukkuuu", "suku"), ("mommmy", "momy"), ("aaa", "a")])
    func squash(_ input: String, _ expected: String) {
        #expect(NameNormalizer.squashRepeats(input) == expected)
    }

    @Test(arguments: [
        ("shukku", "suku"), ("sukhu", "suku"), ("phool", "ful"), ("waseem", "vasim"), ("zoya", "joya"),
        ("bhavesh", "baves"), ("rahula", "rahul"), ("priya", "priya"), ("dhruv", "druv"),
    ])
    func folding(_ input: String, _ expected: String) {
        #expect(NameNormalizer.fold(input) == expected)
    }

    @Test(arguments: [
        ("Smith", "SM0", "XMT"), ("Schmidt", "XMT", "SMT"), ("Thompson", "TMPS", "TMPS"),
        ("Jose", "HS", "HS"), ("Knight", "NT", "NT"), ("Xavier", "SF", "SFR"), ("Caesar", "SSR", "SSR"),
        ("Rahul", "RHL", "RHL"), ("Philip", "FLP", "FLP"), ("Gough", "KF", "KF"),
    ])
    func doubleMetaphone(_ input: String, _ primary: String, _ alternate: String) {
        let k = DoubleMetaphone().encode(input)
        #expect(k.primary == primary)
        #expect(k.alternate == alternate)
    }

    @Test func similarity() {
        #expect(abs(Similarity.jaroWinkler("MARTHA", "MARHTA") - 0.961) < 0.001)
        #expect(abs(Similarity.jaroWinkler("DIXON", "DICKSONX") - 0.813) < 0.001)
        #expect(Similarity.tokenSetRatio("rahul", "rahul mehta") == 1)
        #expect(Similarity.tokenSetRatio("mehta rahul", "rahul mehta") == 1)
        #expect(Similarity.tokenSetRatio("abc", "xyz") == 0)
        #expect(Similarity.levenshtein("kitten", "sitting") == 3)
    }

    @Test func lexicon() {
        let l = Fixtures.lexicon
        #expect(l.roles(forQuery: "maa") == [.mother])
        #expect(l.roles(forQuery: "mama") == [.mama, .mother])
        #expect(l.roles(forQuery: "meri choti behen") == [.sister])
        #expect(l.roles(forQuery: "bade papa") == [RelationshipRole("TAU")])
        #expect(l.roles(forQuery: "rahul").isEmpty)
        #expect(l.expand([RelationshipRole("UNCLE")]).contains(.mama))
        let inName = l.roles(inName: NameNormalizer.normalize("Mom ❤️"))
        #expect(inName.first?.role == .mother && inName.first?.whole == true)
        #expect(l.roles(inName: NameNormalizer.normalize("Anna Smith")).isEmpty)
    }
}
