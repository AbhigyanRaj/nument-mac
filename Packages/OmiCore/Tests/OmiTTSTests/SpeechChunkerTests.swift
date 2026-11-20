import Testing
@testable import OmiTTS

@Suite struct SpeechChunkerTests {
    /// Feeds `text` in pieces of `step` characters (simulates LLM deltas), then finishes.
    static func chunks(_ text: String, step: Int = 1, chunker: SpeechChunker = SpeechChunker()) -> [String] {
        var c = chunker
        var out: [String] = []
        var i = text.startIndex
        while i < text.endIndex {
            let j = text.index(i, offsetBy: step, limitedBy: text.endIndex) ?? text.endIndex
            out += c.feed(String(text[i..<j]))
            i = j
        }
        return out + c.finish()
    }

    @Test func firstClauseNeedsFourWords() {
        let text = "Okay, I found three emails from Priya, and one needs a reply. Want me to read it?"
        #expect(Self.chunks(text) == [
            "Okay, I found three emails from Priya,", "and one needs a reply.", "Want me to read it?",
        ])
    }

    @Test(arguments: [1, 2, 3, 7, 13, 1_000])
    func deltaSizeDoesNotChangeChunks(step: Int) {
        let text = "Sure — I checked your calendar. You're free at 5:30 PM, after the design review. Should I book it? Done."
        #expect(Self.chunks(text, step: step) == Self.chunks(text, step: 1_000))
    }

    @Test func emDashEndsFirstClause() {
        #expect(Self.chunks("I checked your calendar — you're free at five today.") == [
            "I checked your calendar —", "you're free at five today.",
        ])
    }

    @Test func firstChunkCapsAtSixtyCharacters() {
        let text = "this is a long reply without any punctuation that keeps going and going for quite a while"
        let out = Self.chunks(text)
        #expect(out.count == 2)
        #expect(out[0].count <= 60)
        #expect(out[0] == "this is a long reply without any punctuation that keeps")
        #expect(out.joined(separator: " ") == text)
    }

    @Test func neverSplitsDecimalsDomainsOrAbbreviations() {
        let text = "The total is 1.5 lakh rupees for Dr. Mehta today. Visit google.com later."
        #expect(Self.chunks(text) == [
            "The total is 1.5 lakh rupees for Dr. Mehta today.", "Visit google.com later.",
        ])
    }

    @Test func waitsForTheCharacterAfterAPeriod() {
        var c = SpeechChunker()
        #expect(c.feed("Sent the message to Rahul.") == [])
        #expect(c.feed(" Anything") == ["Sent the message to Rahul."])
        #expect(c.feed(" else?") == [])
        #expect(c.finish() == ["Anything else?"])
    }

    @Test func shortLaterSentencesJoinTheNext() {
        let text = "I sent the reply to Rahul. Done. That was quick and easy."
        #expect(Self.chunks(text) == ["I sent the reply to Rahul.", "Done. That was quick and easy."])
    }

    @Test func laterChunksAreSentencesNotClauses() {
        let text = "Your meeting is at five. After that, you have a call with Priya, then dinner. Enjoy!"
        #expect(Self.chunks(text) == [
            "Your meeting is at five.", "After that, you have a call with Priya, then dinner.", "Enjoy!",
        ])
    }

    @Test func codeFenceIsNeverSplit() {
        let text = "Here is the code you asked for:\n```\nlet a = 1. let b = 2. done\n```\nThat's all of it."
        let out = Self.chunks(text)
        #expect(out.first == "Here is the code you asked for:")
        #expect(out.contains { $0.contains("let a = 1. let b = 2. done") })
    }

    @Test func devanagariDanda() {
        #expect(Self.chunks("मैंने राहुल को मैसेज भेज दिया। अब आगे क्या करना है?") == [
            "मैंने राहुल को मैसेज भेज दिया।", "अब आगे क्या करना है?",
        ])
    }

    @Test func closingQuotesStayWithTheSentence() {
        #expect(Self.chunks("He said \"I'll be there by five.\" Then he left the call.") == [
            "He said \"I'll be there by five.\"", "Then he left the call.",
        ])
    }

    @Test func finishFlushesUnpunctuatedTail() {
        #expect(Self.chunks("okay done") == ["okay done"])
        #expect(Self.chunks("   ") == [])
        #expect(Self.chunks("👍") == [])
    }

    @Test func paragraphBreakEndsAChunk() {
        #expect(Self.chunks("Here are your three tasks for today\n\nFirst, call mom") == [
            "Here are your three tasks for today", "First, call mom",
        ])
    }
}
