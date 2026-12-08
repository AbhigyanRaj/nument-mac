import Testing
@testable import OmiASR

@Suite struct VoiceEditTests {
    @Test(arguments: ["make it more formal", "Make this shorter please", "translate to Hindi", "fix the grammar",
                      "more polite", "shorter", "isko formal karo", "ise chhota kar do", "hindi mein likho",
                      "can you rewrite this as bullet points", "turn it into a list", "summarize this"])
    func instructions(_ said: String) { #expect(VoiceEdit.isInstruction(said)) }

    @Test(arguments: ["Hi Rahul, I'll send the report by Friday.", "the meeting is at five",
                      "kal subah milte hain office mein", "thanks for the update, looks good to me", ""])
    func plainDictation(_ said: String) { #expect(!VoiceEdit.isInstruction(said)) }

    @Test func rejectsAnswersInsteadOfRewrites() {
        let sel = "Hey, can we move the call to 5? Something came up."
        #expect(VoiceEdit.plausible("Hello, could we please reschedule our call to 5 PM? Something has come up.", selection: sel,
                                    instruction: "make it formal"))
        #expect(!VoiceEdit.plausible("", selection: sel, instruction: "make it formal"))
        #expect(!VoiceEdit.plausible(String(repeating: "word ", count: 80), selection: sel, instruction: "make it formal"))
        #expect(VoiceEdit.plausible("Move call to 5.", selection: String(repeating: sel + " ", count: 6), instruction: "make it short"))
    }

    @Test func cleansWrappers() {
        #expect(VoiceEdit.clean("Here's the formal version:\n\"Dear Rahul, thank you.\"") == "Dear Rahul, thank you.")
        #expect(VoiceEdit.clean("Done \u{2014} sent.") == "Done, sent.")
    }
}
