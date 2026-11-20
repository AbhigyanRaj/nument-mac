import OmiAX
import Testing
@testable import OmiTools

/// A plausible Catalyst WhatsApp tree (real one is captured at setup; heuristics must work on both).
private let tree = FakeNode("AXApplication", title: "WhatsApp", [
    FakeNode("AXWindow", title: "WhatsApp", [
        FakeNode("AXGroup", [
            FakeNode("AXTextField", desc: "Search", placeholder: "Search or start a new chat", subrole: "AXSearchField"),
            FakeNode("AXTable", [
                FakeNode("AXRow", [FakeNode("AXStaticText", value: "Mom ❤️"), FakeNode("AXStaticText", value: "Khana kha liya?"),
                                   FakeNode("AXStaticText", value: "11:42"), FakeNode("AXStaticText", value: "2")]),
                FakeNode("AXRow", [FakeNode("AXStaticText", value: "Sukkuuu 🐣"), FakeNode("AXStaticText", value: "send pics"),
                                   FakeNode("AXStaticText", value: "Yesterday")]),
                FakeNode("AXRow", [FakeNode("AXStaticText", value: "nument team"), FakeNode("AXStaticText", value: "Rahul: deploy done"),
                                   FakeNode("AXStaticText", value: "10:05"), FakeNode("AXStaticText", value: "5 unread messages")]),
            ]),
        ]),
        FakeNode("AXGroup", [
            FakeNode("AXStaticText", value: "Mom ❤️"),
            FakeNode("AXButton", desc: "Voice call"), FakeNode("AXButton", desc: "Video call"),
            FakeNode("AXList", [
                FakeNode("AXCell", [FakeNode("AXStaticText", value: "Khana kha liya?"), FakeNode("AXStaticText", value: "11:42")]),
                FakeNode("AXCell", [FakeNode("AXStaticText", value: "Haan ma"), FakeNode("AXStaticText", value: "11:43"), FakeNode("AXImage", desc: "Read")]),
            ]),
            FakeNode("AXTextArea", placeholder: "Type a message"),
            FakeNode("AXButton", desc: "Send"),
        ]),
    ]),
])

@Suite struct WhatsAppUITests {
    @Test func findsControls() {
        #expect(WhatsAppUI.searchField(in: tree)?.placeholder == "Search or start a new chat")
        #expect(WhatsAppUI.composeField(in: tree)?.placeholder == "Type a message")
        #expect(WhatsAppUI.button(WhatsAppUI.sendWords, in: tree)?.desc == "Send")
        #expect(WhatsAppUI.button(WhatsAppUI.videoCallWords, in: tree)?.desc == "Video call")
    }

    @Test func parsesChatList() {
        let rows = WhatsAppUI.chatRows(in: tree)
        #expect(rows.count == 3)
        #expect(rows[0] == .init(name: "Mom ❤️", preview: "Khana kha liya?", time: "11:42", unread: 2))
        #expect(rows[1].unread == 0 && rows[1].time == "Yesterday")
        #expect(rows[2].unread == 5)
    }

    @Test func readsMessagesAndHeader() {
        let m = WhatsAppUI.messages(in: tree)
        #expect(m.map(\.text) == ["Khana kha liya?", "Haan ma"])
        #expect(m.last?.fromMe == true)
        #expect(WhatsAppUI.headerShows("Mom ❤️", in: tree))
        #expect(!WhatsAppUI.headerShows("Papa", in: tree))
    }
}
