import Foundation
import Testing

@testable import OmiASR

@Suite struct LearnedWordsTests {
    @Test func findsNameAndSpellingFixes() {
        let p = CorrectionDiff.pairs(inserted: "We moved the database to super base last week.",
                                     edited: "Hi team, We moved the database to Supabase last week. Thanks")
        #expect(p.count == 1)
        #expect(p.first?.original == "super base" && p.first?.corrected == "Supabase")
        let q = CorrectionDiff.pairs(inserted: "Ask Rahool about the deck", edited: "Ask Rahul about the deck")
        #expect(q.first?.corrected == "Rahul")
    }

    @Test func fixAtTheStartOrEnd() {
        #expect(CorrectionDiff.pairs(inserted: "Numint is live", edited: "Nument is live").first?.corrected == "Nument")
        #expect(CorrectionDiff.pairs(inserted: "send it to preeya", edited: "send it to Priya").first?.corrected == "Priya")
    }

    @Test func ignoresRewritesAndUnrelatedText() {
        // A different word, not a fix.
        #expect(CorrectionDiff.pairs(inserted: "meet at five", edited: "meet at noon").isEmpty)
        // The owner deleted our text and wrote something else.
        #expect(CorrectionDiff.pairs(inserted: "the quick brown fox jumps", edited: "totally different sentence here").isEmpty)
        // Only sentence capitalisation changed.
        #expect(CorrectionDiff.pairs(inserted: "hello there friend", edited: "Hello there friend").isEmpty)
        // Brand capitals are learned.
        #expect(CorrectionDiff.pairs(inserted: "my iphone died", edited: "my iPhone died").first?.corrected == "iPhone")
    }

    @Test func storeAppliesAndPersists() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lw-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = LearnedWordStore(url: url)
        store.learn("super base", "Supabase")
        store.learn("rahool", "Rahul")
        #expect(store.apply("Ask Rahool to check super base, not superbases.") == "Ask Rahul to check Supabase, not superbases.")
        let again = LearnedWordStore(url: url)
        #expect(again.all.count == 2)
        #expect(again.vocabulary.contains("Supabase"))
        again.remove(original: "Rahool")
        #expect(LearnedWordStore(url: url).all.count == 1)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }
}

@Suite struct AutoVocabularyTests {
    let dict: Set<String> = ["delhi", "admissions", "portal", "results", "notes", "lecture", "meeting", "times", "internet", "plan", "pricing"]

    @Test func learnsNamesFromTitles() {
        let titles = ["IIIT Delhi admissions portal", "Results · IIIT Delhi", "Supabase dashboard", "Supabase SQL editor",
                      "Lecture notes", "OmiCore Package.swift", "OmiCore tests", "pricing plan", "gpt-6 gateway", "gpt-6 docs"]
        let terms = AutoVocabulary.mine(titles, isDictionaryWord: { dict.contains($0) })
        #expect(terms.contains("IIIT"))
        #expect(terms.contains("IIIT Delhi"))
        #expect(terms.contains("Supabase"))
        #expect(terms.contains("OmiCore"))
        #expect(terms.contains("gpt-6"))
        #expect(!terms.contains("Lecture") && !terms.contains("Results"))
    }

    @Test func needsToSeeATermTwice() {
        #expect(AutoVocabulary.mine(["Zorblax once"], isDictionaryWord: { _ in false }).isEmpty)
    }
}
