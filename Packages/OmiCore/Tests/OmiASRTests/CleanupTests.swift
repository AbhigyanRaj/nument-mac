import Testing
@testable import OmiASR

@Suite struct CleanupTests {
    @Test(arguments: [
        ("um so I I think we should ship tonight", "So I think we should ship tonight"),
        ("uh the the build is ready comma qa signed off full stop", "The build is ready, qa signed off."),
        ("matlab kal milte hain", "Kal milte hain"),
        ("hello new line how are you question mark", "Hello\nHow are you?"),
        ("i will send it hmm by five", "I will send it by five"),
        ("", ""),
    ])
    func cleans(_ input: String, _ expected: String) { #expect(DictationCleanup.clean(input) == expected) }

    @Test func codeModeOnlyAppliesSpokenPunctuation() {
        #expect(DictationCleanup.clean("git commit um dash m", codeMode: true) == "git commit um dash m")
    }

    @Test func keepsMeaningfulWords() {
        // "yaar", "like" mid-sentence must stay
        #expect(DictationCleanup.clean("I like this a lot yaar") == "I like this a lot yaar")
    }

    @Test func styleByApp() {
        #expect(DictationStyle.forApp(bundleID: "net.whatsapp.WhatsApp") == .casualChat)
        #expect(DictationStyle.forApp(bundleID: "com.apple.Terminal") == .code)
        #expect(DictationStyle.forApp(bundleID: "com.google.Chrome") == .document)
        #expect(!DictationStyle.code.promptStyle.isEmpty)   // prose to coding agents is polished; commands are not
        #expect(DictationCleanup.looksLikeCommand("git push origin main"))
        #expect(DictationCleanup.looksLikeCommand("npm run build -- --watch"))
        #expect(!DictationCleanup.looksLikeCommand("Just tell me how many files you will create"))
        #expect(DictationStyle.forApp(bundleID: "com.apple.mail") == .email)
        #expect(DictationStyle.forApp(bundleID: "com.tinyspeck.slackmacgap") == .casualChat)
        #expect(DictationStyle.forApp(bundleID: "com.jetbrains.intellij") == .code)
        #expect(DictationStyle.forApp(bundleID: "com.google.Chrome", windowTitle: "Inbox (3) - me@x.com - Gmail") == .email)
        #expect(DictationStyle.forApp(bundleID: "com.google.Chrome", windowTitle: "general - Acme - Slack") == .casualChat)
        #expect(DictationStyle.forApp(bundleID: "com.google.Chrome", windowTitle: "pricing ideas - Google Search") == .searchBox)
        #expect(DictationStyle.forApp(bundleID: "com.apple.Notes", windowTitle: "Gmail notes") == .document)
    }

    @Test(arguments: [
        ("मैं 10 मिनट में आ रहा हूँ", "main 10 minute mein aa raha"),
        ("माँ को बोलो", "maa ko bolo"),
        ("already roman text", "already roman text"),
    ])
    func romanizes(_ input: String, _ expectedPrefix: String) {
        #expect(Hinglish.romanize(input).hasPrefix(expectedPrefix), "\(Hinglish.romanize(input))")
    }

    @Test func alreadyCleanSkipsOnlyFinishedText() {
        #expect(DictationCleanup.alreadyClean("Can you send me the deck before the call?"))
        #expect(DictationCleanup.alreadyClean("Sounds good, see you there."))
        #expect(DictationCleanup.alreadyClean("Thanks a lot!"))
        #expect(!DictationCleanup.alreadyClean("can you send me the deck"))                  // not capitalised
        #expect(!DictationCleanup.alreadyClean("Send it on Monday no wait Tuesday."))         // self-correction
        #expect(!DictationCleanup.alreadyClean("The budget is twenty five lakh."))            // spoken numbers
        #expect(!DictationCleanup.alreadyClean("Mail it to ravi at the rate gmail dot com."))
        #expect(!DictationCleanup.alreadyClean("I think i should go."))                        // lone lowercase i
        #expect(!DictationCleanup.alreadyClean("Done. see you soon."))
        #expect(!DictationCleanup.alreadyClean("Kal milte hain bhai, theek hai na yaar sab"))  // no final punctuation
        #expect(!DictationCleanup.alreadyClean("कल मिलते हैं।"))
        #expect(!DictationCleanup.alreadyClean(String(repeating: "Word ", count: 30) + "end."))
    }
}
