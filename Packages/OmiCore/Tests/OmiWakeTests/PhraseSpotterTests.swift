import Testing
@testable import OmiWake

@Suite struct PhraseSpotterTests {
    let spotter = PhraseSpotter()

    @Test(arguments: [
        ("Hey Omi", "heyOmi", ""),
        ("hey omi, open Slack", "heyOmi", "open slack"),
        ("Hi Omee what's the time", "heyOmi", "what's the time"),
        ("Hey Amy play lo-fi", "heyOmi", "play lo fi"),
        ("hey oh me volume 30", "heyOmi", "volume 30"),
        ("Omi maa ko call karo", "omi", "maa ko call karo"),
        ("so hey omi set a timer", "heyOmi", "set a timer"),
        ("Hello Ohmi, volume up", "heyOmi", "volume up"),
        ("arre omi sun", "heyOmi", "sun"),
        ("Omii what's next", "omi", "what's next"),
    ])
    func wakes(_ text: String, _ phrase: String, _ rest: String) {
        let hit = spotter.spot(text)
        #expect(hit?.phrase.rawValue == phrase, "\(text)")
        #expect(hit?.remainder == rest, "\(text)")
    }

    @Test(arguments: [
        "I told my homie about it", "the army is here", "naomi called", "oh me oh my", "we need to omit that line",
        "talking to Amy tomorrow", "hey", "", "my mommy said hi", "show me the omni channel",
        "hello there", "oye hoye", "arre yaar",
    ])
    func ignores(_ text: String) { #expect(spotter.spot(text) == nil, "\(text)") }

    @Test func plainOmiCanBeDisabled() {
        #expect(PhraseSpotter(plainOmiEnabled: false).spot("Omi open notes") == nil)
        #expect(PhraseSpotter(plainOmiEnabled: false).spot("hey omi open notes")?.phrase == .heyOmi)
    }

    // MARK: Assistant name

    @Test func trainedModelOnlyForOmi() {
        #expect(PhraseSpotter.usesTrainedModel(for: "Omi"))
        #expect(PhraseSpotter.usesTrainedModel(for: " omi "))
        #expect(PhraseSpotter.usesTrainedModel(for: ""))          // empty falls back to Omi
        #expect(!PhraseSpotter.usesTrainedModel(for: "Jarvis"))
        #expect(!PhraseSpotter.usesTrainedModel(for: "Omi Two"))
        #expect(PhraseSpotter.wakePhrases(for: "Jarvis") == ["Jarvis", "Hey Jarvis"])
        #expect(PhraseSpotter.wakePhrases(for: "") == ["Omi", "Hey Omi"])
    }

    @Test func customNameWakes() {
        let s = PhraseSpotter(name: "Jarvis")
        #expect(!s.isDefaultName)
        #expect(s.spot("Hey Jarvis, open Slack") == .init(phrase: .heyOmi, remainder: "open slack"))
        #expect(s.spot("jarvis play lo-fi") == .init(phrase: .omi, remainder: "play lo fi"))
        #expect(s.spot("so hey jarvis set a timer")?.remainder == "set a timer")
        #expect(s.spot("Hey Omi open notes") == nil)              // the old name no longer wakes it
        #expect(s.spot("I told jarvis about it") == nil)
        #expect(s.isWakeWord("Jarvis"))
        #expect(!s.isWakeWord("omi"))
        #expect(PhraseSpotter(plainOmiEnabled: false, name: "Jarvis").spot("jarvis open notes") == nil)
    }

    @Test func multiWordNameAndRename() {
        var s = PhraseSpotter(name: "Mister Bean")
        #expect(s.spot("hey mister bean what's up")?.remainder == "what's up")
        #expect(s.spot("mister bean stop")?.phrase == .omi)
        s.name = "Omi"
        #expect(s.isDefaultName)
        #expect(s.spot("Hey Amy play lo-fi")?.phrase == .heyOmi)   // back to Omi's tuned forms
    }
}
