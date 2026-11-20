import Testing
@testable import OmiAgent

@Suite struct ChatRoutingTests {
    @Test(arguments: [
        "hey Omi, how are you?", "kaise ho Omi?", "what's the capital of Australia?", "I'm so tired today yaar",
        "good morning!", "तुम्हारा नाम क्या है?", "chai aur coffee mein se kya better hai?",
    ])
    func smallTalkUsesChat(_ text: String) {
        #expect(ChatRouting.isConversational(text, packs: [.core], live: LiveContext()))
    }

    @Test(arguments: [
        "set an alarm for 6 am", "lock my screen", "order biryani from Swiggy", "what's my dog's name?",
        "remember that I like chai", "Alexa se lights band karwa do", "mujhe kis cheez se allergy hai?", "Priya ko bolo",
        "मेरा नाम याद है?", "translate this to Hindi", "thanks Omi, that's all", "theek hai, shukriya", "ok bye",
    ])
    func actionsAndPersonalQuestionsUseAgent(_ text: String) {
        #expect(!ChatRouting.isConversational(text, packs: [.core], live: LiveContext()))
    }

    @Test func extraPacksOrScreenContextUseAgent() {
        #expect(!ChatRouting.isConversational("how are you?", packs: [.core, .whatsapp], live: LiveContext()))
        #expect(!ChatRouting.isConversational("what does this say?", packs: [.core], live: LiveContext(selection: "hello")))
        #expect(!ChatRouting.isConversational("what is this about?", packs: [.core], live: LiveContext(pageTitle: "Rust")))
    }
}
