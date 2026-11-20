import Foundation
import Testing
@testable import OmiTTS

struct NormCase: Sendable, CustomTestStringConvertible {
    let input: String
    let expected: String
    let language: SpokenLanguage
    init(_ input: String, _ expected: String, _ language: SpokenLanguage = .english) {
        self.input = input
        self.expected = expected
        self.language = language
    }
    var testDescription: String { "[\(language.rawValue)] \(input)" }
}

@Suite struct SpeechTextTests {
    static let english: [NormCase] = [
        // Money
        NormCase("₹1,200", "twelve hundred rupees"),
        NormCase("It costs ₹1,200.", "It costs twelve hundred rupees."),
        NormCase("₹50,000", "fifty thousand rupees"),
        NormCase("₹1,50,000", "one lakh fifty thousand rupees"),
        NormCase("₹1", "one rupee"),
        NormCase("Rs. 499", "four hundred ninety-nine rupees"),
        NormCase("₹12.50", "twelve rupees fifty paise"),
        NormCase("₹2.5 lakh", "two point five lakh rupees"),
        NormCase("₹5k", "five thousand rupees"),
        NormCase("$20", "twenty dollars"),
        // Times
        NormCase("5:30 PM", "five thirty PM"),
        NormCase("Meet at 5:05 pm.", "Meet at five oh five PM."),
        NormCase("5 PM", "five PM"),
        NormCase("17:45", "five forty-five PM"),
        NormCase("10:00", "ten o'clock"),
        NormCase("9:00 AM", "nine AM"),
        // Dates
        NormCase("20 Nov", "twentieth November"),
        NormCase("Nov 20, 2026", "November twentieth twenty twenty-six"),
        NormCase("2026-11-20", "twentieth November twenty twenty-six"),
        NormCase("20/11/2026", "twentieth November twenty twenty-six"),
        NormCase("Back in 2026", "Back in twenty twenty-six"),
        // Numbers
        NormCase("3 messages", "three messages"),
        NormCase("1.5", "one point five"),
        NormCase("20%", "twenty percent"),
        NormCase("21st", "twenty-first"),
        NormCase("5 min", "five minutes"),
        NormCase("1 hr", "one hour"),
        NormCase("5-7 days", "five to seven days"),
        NormCase("9876543210", "nine eight seven six five four three two one zero"),
        NormCase("1,005 steps", "one thousand five steps"),
        NormCase("150,000 people", "one hundred fifty thousand people"),
        NormCase("#3", "number three"),
        NormCase("25°C", "twenty-five degrees"),
        // Abbreviations and pronunciations
        NormCase("IIITD", "triple I T D"),
        NormCase("Ask ET about it", "Ask E T about it"),
        NormCase("Open Devin with nument.", "Open Devin with new-ment."),
        NormCase("e.g. this one", "for example this one"),
        NormCase("OK, done", "okay, done"),
        NormCase("Tom & Jerry", "Tom and Jerry"),
        // Markdown, emoji, code, URLs
        NormCase("**Done.** Sent to Rahul 👍", "Done. Sent to Rahul"),
        NormCase("Here's the link: https://example.com/a?b=1", "Here's the link. It's on screen."),
        NormCase("https://example.com", "I've put the link on screen."),
        NormCase("Check https://example.com for details", "Check for details. I've put the link on screen."),
        NormCase("Run `git status` now", "Run git status now"),
        NormCase("```swift\nlet x = 1\n```", "I've put the code on screen."),
        NormCase("- Milk\n- Eggs", "Milk. Eggs"),
        NormCase("# Summary", "Summary"),
        NormCase("[Docs](https://x.com) are ready", "Docs are ready"),
        NormCase("Mail rahul@gmail.com", "Mail rahul at G mail dot com"),
        NormCase("Pi is 3.14159265", "Pi is three point one four one five nine two six five"),
        NormCase("That's *really* nice ✨", "That's really nice"),
        NormCase("Step 1 → step 2", "Step one to step two"),
    ]

    static let hinglish: [NormCase] = [
        NormCase("₹1,200", "baarah sau rupaye", .hinglish),
        NormCase("5:30 PM", "saade paanch baje", .hinglish),
        NormCase("5:00 PM", "paanch baje", .hinglish),
        NormCase("1:30", "dedh baje", .hinglish),
        NormCase("2:30 PM", "dhaai baje", .hinglish),
        NormCase("4:15", "sava chaar baje", .hinglish),
        NormCase("4:45", "paune paanch baje", .hinglish),
        NormCase("12:45", "paune ek baje", .hinglish),
        NormCase("5:10 PM", "paanch baj kar das minute", .hinglish),
        NormCase("3 messages aaye hain", "teen messages aaye hain", .hinglish),
        NormCase("₹1", "ek rupaya", .hinglish),
        NormCase("₹2.5 lakh", "dhaai lakh rupaye", .hinglish),
        NormCase("₹1,50,000", "ek lakh pachaas hazaar rupaye", .hinglish),
        NormCase("₹12.50", "baarah rupaye pachaas paise", .hinglish),
        NormCase("20 Nov", "bees November", .hinglish),
        NormCase("25%", "pachees percent", .hinglish),
        NormCase("2 hrs", "do ghante", .hinglish),
        NormCase("5-7 din", "paanch se saat din", .hinglish),
        NormCase("kal 7 baje", "kal saat baje", .hinglish),
        NormCase("1.5 km", "dedh kilometre", .hinglish),
        NormCase("2026", "do hazaar chhabbees", .hinglish),
        NormCase("1st", "pehla", .hinglish),
        NormCase("Link: https://x.com", "Link. Screen par hai.", .hinglish),
        NormCase("Ho gaya 👍 Rahul & Priya ko bhej diya", "Ho gaya Rahul aur Priya ko bhej diya", .hinglish),
        NormCase("nument kholo", "new-ment kholo", .hinglish),
    ]

    static let hindi: [NormCase] = [
        NormCase("**नमस्ते** 🙏", "नमस्ते", .hindi),
        NormCase("https://x.com देखो", "देखो। लिंक स्क्रीन पर डाल दिया है।", .hindi),
    ]

    @Test(arguments: english + hinglish + hindi)
    func normalizes(_ c: NormCase) {
        #expect(SpeechText().normalize(c.input, language: c.language) == c.expected)
    }

    @Test func tableIsLargeEnough() {
        #expect(Self.english.count + Self.hinglish.count >= 40)
    }

    @Test func englishNumberWords() {
        #expect(EnglishNumbers.cardinal(0) == "zero")
        #expect(EnglishNumbers.cardinal(42) == "forty-two")
        #expect(EnglishNumbers.cardinal(1_000) == "one thousand")
        #expect(EnglishNumbers.cardinal(2_500) == "two thousand five hundred")
        #expect(EnglishNumbers.cardinal(12_00_000, indian: true) == "twelve lakh")
        #expect(EnglishNumbers.cardinal(3_45_00_000, indian: true) == "three crore forty-five lakh")
        #expect(EnglishNumbers.cardinal(1_000_000) == "one million")
        #expect(EnglishNumbers.ordinal(12) == "twelfth")
        #expect(EnglishNumbers.ordinal(30) == "thirtieth")
        #expect(EnglishNumbers.year(2005) == "two thousand five")
        #expect(EnglishNumbers.year(1999) == "nineteen ninety-nine")
        #expect(EnglishNumbers.year(1905) == "nineteen oh five")
    }

    @Test func hindiNumberWords() {
        #expect(HindiNumbers.words.count == 100)
        #expect(HindiNumbers.cardinal(25) == "pachees")
        #expect(HindiNumbers.cardinal(100) == "ek sau")
        #expect(HindiNumbers.cardinal(250) == "do sau pachaas")
        #expect(HindiNumbers.cardinal(2_000) == "do hazaar")
        #expect(HindiNumbers.cardinal(1_00_000) == "ek lakh")
        #expect(HindiNumbers.cardinal(2_00_00_000) == "do crore")
        #expect(HindiNumbers.ordinal(5) == "paanchvaan")
    }

    @Test func lexiconLoadsJSONAndLearnsNames() throws {
        let json = Data(#"{"Sukku": "suck-oo", "WABA": "wah-bah"}"#.utf8)
        var lexicon = try PronunciationLexicon(json: json)
        #expect(lexicon.apply("Call Sukku") == "Call suck-oo")
        #expect(lexicon.apply("WABA and waba") == "wah-bah and waba")  // acronym: case-sensitive
        lexicon.set("Ishaan", spokenAs: "ee-shaan")
        #expect(SpeechText(lexicon: lexicon).normalize("Message ishaan", language: .english) == "Message ee-shaan")
        // Learned names override built-ins.
        lexicon.set("nument", spokenAs: "noo-ment")
        #expect(lexicon.apply("nument") == "noo-ment")
    }

    @Test func entryArrayJSON() throws {
        let json = Data(#"[{"written": "Omi", "spoken": "oh-me", "caseSensitive": true}]"#.utf8)
        let lexicon = try PronunciationLexicon(json: json)
        #expect(lexicon.apply("Omi and omi") == "oh-me and omi")
    }

    @Test func wordHelpers() {
        #expect(SpeechText.wordCount("Sent it to Rahul, done.") == 5)
        #expect(SpeechText.prefix(words: 3, of: "Sent it to Rahul") == "Sent it to")
        #expect(SpeechText.containsDevanagari("हाँ ok"))
        #expect(!SpeechText.isSpeakable(" 👍 ... "))
    }
}
