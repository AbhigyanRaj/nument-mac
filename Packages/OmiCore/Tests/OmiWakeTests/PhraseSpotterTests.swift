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
}
