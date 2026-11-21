import Testing
@testable import OmiResolve

struct VocabularySnapperTests {
    let snapper = VocabularySnapper(terms: ["Voicely", "GitHub", "Claude Code", "nument", "WhatsApp", "Abhigyan", "Notes"])

    @Test func joinsSplitNames() {
        #expect(snapper.snap("clone my voice Ly repo from git hub") == "clone my Voicely repo from GitHub")
        #expect(snapper.snap("open claude code please") == "open Claude Code please")
    }

    @Test func fixesNearMissesThatSoundAlike() {
        #expect(snapper.snap("Can you clone my voiceley repo?") == "Can you clone my Voicely repo?")
        #expect(snapper.snap("message on whats app") == "message on WhatsApp")
    }

    @Test func keepsPunctuation() {
        #expect(snapper.snap("Are you connected to my github?") == "Are you connected to my GitHub?")
    }

    @Test func leavesOrdinaryWordsAlone() {
        #expect(snapper.snap("Create a folder called hello world on my desktop.") == "Create a folder called hello world on my desktop.")
        #expect(snapper.snap("remind me at six to call mom") == "remind me at six to call mom")
        #expect(snapper.snap("the moment you see it") == "the moment you see it")
    }
}
