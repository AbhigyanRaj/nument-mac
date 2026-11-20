import Foundation
import Testing
@testable import OmiPrivacy

enum PrivacyFixtures {
    static let entities: [KnownEntity] = [
        KnownEntity(id: "rahul.m", names: ["Rahul Mehta"], phones: ["+91 98765 43210"], emails: ["rahul.mehta@gmail.com"]),
        KnownEntity(id: "sukku", names: ["Sukkuuu 🐣", "Sukku"], phones: ["9123456780"]),
        KnownEntity(id: "priya", names: ["Priya Sharma"]),
        KnownEntity(id: "arjun", names: ["अर्जुन शर्मा"]),
        KnownEntity(id: "mom", names: ["Mom ❤️"]),
    ]

    static func masker(tagger: Bool = false, owner: String? = "Abhigyan", doNotMask: Set<String> = []) -> Masker {
        Masker(entities: entities, session: MaskSession(),
               options: MaskerOptions(ownerFirstName: owner, doNotMask: doNotMask, useNameTagger: tagger))
    }
}

struct MaskCase: Sendable, CustomTestStringConvertible {
    let input: String
    let dataClass: DataClass
    let expected: String

    init(_ input: String, _ expected: String, _ dataClass: DataClass = .c2) {
        self.input = input
        self.expected = expected
        self.dataClass = dataClass
    }

    var testDescription: String { "\(dataClass) \"\(input)\"" }
}

let maskCases: [MaskCase] = [
    // Hinglish money + UPI
    .init("Rahul ko 5000 bhej diye UPI rahul@okaxis pe", "⟨PERSON_1⟩ ko ⟨AMOUNT_1⟩ bhej diye UPI ⟨SECRET⟩ pe"),
    .init("Rahul ko 2k bhejna hai", "⟨PERSON_1⟩ ko ⟨AMOUNT_1⟩ bhejna hai"),
    .init("UPI id priya.sharma@ybl pe bhej do", "UPI id ⟨SECRET⟩ pe bhej do"),
    .init("UPI: 9876543210@paytm", "UPI: ⟨SECRET⟩"),
    .init("500 rupees de dena", "⟨AMOUNT_1⟩ de dena"),
    .init("2 lakh ka loan liya", "⟨AMOUNT_1⟩ ka loan liya"),
    .init("paid Rs. 1,200 to the plumber", "paid ⟨AMOUNT_1⟩ to the plumber"),
    .init("INR 2500 refund aaya", "⟨AMOUNT_1⟩ refund aaya"),
    .init("Price is ₹45,999 only", "Price is ⟨AMOUNT_1⟩ only"),
    .init("Rs 500 aur ₹500", "⟨AMOUNT_1⟩ aur ⟨AMOUNT_2⟩"),
    // Known people
    .init("Call Rahul Mehta at 9876543210", "Call ⟨PERSON_1⟩ at ⟨PHONE_1⟩"),
    .init("Sukkuuu 🐣 said hi", "⟨PERSON_1⟩ 🐣 said hi"),
    .init("sukku ne bola kal aana", "⟨PERSON_1⟩ ne bola kal aana"),
    .init("SUKKU is here", "⟨PERSON_1⟩ is here"),
    .init("Rahul aur Priya Sharma aa rahe hain", "⟨PERSON_1⟩ aur ⟨PERSON_2⟩ aa rahe hain"),
    .init("Rahul Mehta called. Tell Rahul ok", "⟨PERSON_1⟩ called. Tell ⟨PERSON_1⟩ ok"),
    .init("Mehta ji se baat karo", "⟨PERSON_1⟩ ji se baat karo"),
    .init("Kal 3 baje Priya ke ghar", "Kal 3 baje ⟨PERSON_1⟩ ke ghar"),
    .init("Mom ❤️ ka call aaya", "⟨PERSON_1⟩ ❤️ ka call aaya"),
    .init("Sukku ka number 9123456780 hai", "⟨PERSON_1⟩ ka number ⟨PHONE_1⟩ hai"),
    // Devanagari names
    .init("राहुल को फोन करो", "⟨PERSON_1⟩ को फोन करो"),
    .init("अर्जुन शर्मा आ रहे हैं", "⟨PERSON_1⟩ आ रहे हैं"),
    .init("Arjun Sharma is late", "⟨PERSON_1⟩ is late"),
    .init("प्रिया से पूछो", "⟨PERSON_1⟩ से पूछो"),
    // Phones
    .init("+91 98765 43210 pe call karo", "⟨PHONE_1⟩ pe call karo"),
    .init("9876543210 aur 9876543210", "⟨PHONE_1⟩ aur ⟨PHONE_1⟩"),
    .init("call 08123456789 now", "call ⟨PHONE_1⟩ now"),
    // Emails
    .init("Mail rahul.mehta@gmail.com the deck", "Mail ⟨EMAIL_1⟩ the deck"),
    .init("email me at foo.bar@company.co.in", "email me at ⟨EMAIL_1⟩"),
    // Numbers that are not phones / secrets
    .init("Born in 1998, moved in 2015", "Born in 1998, moved in 2015"),
    .init("meeting at 5 pm with 3 people", "meeting at 5 pm with 3 people"),
    .init("Room 204, floor 3", "Room 204, floor 3"),
    .init("chai 20 ki thi", "chai 20 ki thi"),
    .init("Order 4021 shipped", "Order 4021 shipped"),
    .init("what's 18% of 4500", "what's 18% of 4500", .c0),
    // OTP vs order IDs
    .init("My OTP is 482913", "My OTP is ⟨SECRET⟩"),
    .init("Your verification code: 5521", "Your verification code: ⟨SECRET⟩"),
    .init("OTP 1234 hai, order 98765 track karo", "OTP ⟨SECRET⟩ hai, order 98765 track karo"),
    .init("pin 4321", "pin ⟨SECRET⟩"),
    .init("Use code 772201 to log in", "Use code ⟨SECRET⟩ to log in"),
    // Other secrets
    .init("Card 4111 1111 1111 1111 exp 12/27", "Card ⟨SECRET⟩ exp 12/27"),
    .init("Aadhaar 2345 6789 0123", "Aadhaar ⟨SECRET⟩"),
    .init("PAN ABCDE1234F", "PAN ⟨SECRET⟩"),
    .init("IFSC HDFC0001234", "IFSC ⟨SECRET⟩"),
    .init("a/c no 123456789012", "a/c no ⟨SECRET⟩"),
    .init("account number: 50100234567890", "account number: ⟨SECRET⟩"),
    .init("key sk-proj-AbC123xYz789QwErTy456UiOp", "key ⟨SECRET⟩"),
    .init("token ghp_A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6Q7r8", "token ⟨SECRET⟩"),
    .init("password is hunter2!", "password is ⟨SECRET⟩"),
    .init("wifi ka password: Ghar@12345", "wifi ka password: ⟨SECRET⟩"),
    .init("supercalifragilisticexpialidocious word", "supercalifragilisticexpialidocious word"),
    // Links
    .init("see https://docs.google.com/document/d/abc123/edit?usp=sharing",
          "see https://docs.google.com/⟨LINK_1⟩"),
    .init("visit https://example.com", "visit https://example.com"),
    .init("repo https://github.com/abhigyan/voicely-omi", "repo https://github.com/⟨LINK_1⟩"),
    // Addresses
    .init("address: 221B Baker Street, London NW1 6XE", "address: ⟨ADDRESS_1⟩"),
    // Owner's name stays
    .init("Abhigyan ne kaha Rahul ko bolo", "Abhigyan ne kaha ⟨PERSON_1⟩ ko bolo"),
    // Policy: C1 / C0 mask only secrets
    .init("Rahul Mehta sent OTP 123456", "Rahul Mehta sent OTP ⟨SECRET⟩", .c1),
    .init("call 9876543210 re: PAN ABCDE1234F", "call 9876543210 re: PAN ⟨SECRET⟩", .c0),
    .init("Rahul ko 5000 bhej diye", "Rahul ko 5000 bhej diye", .c1),
    // C3 with consent is masked like C2
    .init("Rahul ki report: sugar 140", "⟨PERSON_1⟩ ki report: sugar 140", .c3),
]

@Suite("Masker table")
struct MaskerTableTests {
    @Test(arguments: maskCases)
    func masks(_ c: MaskCase) {
        let r = PrivacyFixtures.masker().mask(c.input, dataClass: c.dataClass, sensitiveAllowed: true)
        #expect(r.text == c.expected)
    }

    @Test func caseCount() {
        #expect(maskCases.count >= 50)
    }
}

@Suite("Masker behaviour")
struct MaskerBehaviourTests {
    @Test func tokensAreStableAcrossTurns() {
        let m = PrivacyFixtures.masker()
        let a = m.mask("Rahul ko call karo", dataClass: .c2)
        let b = m.mask("Priya aur Rahul Mehta", dataClass: .c2)
        #expect(a.text == "⟨PERSON_1⟩ ko call karo")
        #expect(b.text == "⟨PERSON_2⟩ aur ⟨PERSON_1⟩")
    }

    @Test func distinctPeopleGetDistinctTokens() {
        let m = PrivacyFixtures.masker()
        let r = m.mask("Rahul, Sukku, Priya, Mom", dataClass: .c2)
        #expect(r.text == "⟨PERSON_1⟩, ⟨PERSON_2⟩, ⟨PERSON_3⟩, ⟨PERSON_4⟩")
        #expect(r.counts[.person] == 4)
    }

    @Test func ambiguousFirstNameIsMaskedButUnbound() {
        let m = Masker(entities: [
            KnownEntity(id: "a", names: ["Rahul Mehta"]), KnownEntity(id: "b", names: ["Rahul Verma"]),
        ], options: MaskerOptions(useNameTagger: false))
        let r = m.mask("Rahul said Rahul Verma is late", dataClass: .c2)
        #expect(r.text == "⟨PERSON_1⟩ said ⟨PERSON_2⟩ is late")
        #expect(m.session.value(for: "⟨PERSON_1⟩")?.entityID == nil)
        #expect(m.session.value(for: "⟨PERSON_2⟩")?.entityID == "b")
    }

    @Test func entityPhoneIsBoundToPerson() {
        let m = PrivacyFixtures.masker()
        _ = m.mask("number 9876543210", dataClass: .c2)
        #expect(m.session.value(for: "⟨PHONE_1⟩")?.entityID == "rahul.m")
    }

    @Test func c4NeverLeaves() {
        let r = PrivacyFixtures.masker().mask("anything at all 9876543210", dataClass: .c4)
        #expect(r.text == "⟨SECRET⟩")
        #expect(r.withheld)
    }

    @Test func c3WithoutConsentIsWithheld() {
        let r = PrivacyFixtures.masker().mask("Rahul's blood report", dataClass: .c3, sensitiveAllowed: false)
        #expect(r.text == Masker.sensitiveWithheld)
        #expect(r.withheld)
    }

    @Test func secretsAreNotReversible() {
        let m = PrivacyFixtures.masker()
        let r = m.mask("OTP 482913", dataClass: .c2)
        #expect(r.text == "OTP ⟨SECRET⟩")
        #expect(m.session.value(for: "⟨SECRET⟩") == nil)
        #expect(m.session.unmask(r.text) == "OTP ⟨SECRET⟩")
        #expect(!m.session.allValues.contains { $0.value.contains("482913") })
        #expect(r.secretKinds[.otp] == 1)
    }

    @Test func nameTaggerCatchesUnknownNames() {
        let m = PrivacyFixtures.masker(tagger: true)
        let r = m.mask("Tell Priyanka Chopra that Rohan Verma called from Mumbai", dataClass: .c2)
        #expect(!r.text.contains("Rohan"))
        #expect(r.text.contains("Mumbai")) // public places stay
        #expect((r.counts[.person] ?? 0) >= 1)
    }

    @Test func nameTaggerRespectsOwnerAndDoNotMask() {
        let m = PrivacyFixtures.masker(tagger: true, owner: "Abhigyan", doNotMask: ["Grace"])
        let r = m.mask("Abhigyan wants to play Grace by Jeff", dataClass: .c2)
        #expect(r.text.contains("Abhigyan"))
        #expect(r.text.contains("Grace"))
    }

    @Test func nameTaggerOffForWorkClass() {
        let m = PrivacyFixtures.masker(tagger: true)
        let r = m.mask("Tell Rohan Verma the build passed", dataClass: .c1)
        #expect(r.text == "Tell Rohan Verma the build passed")
    }
}

@Suite("Round trip and unmasking")
struct RoundTripTests {
    @Test(arguments: [
        "Rahul ko 5000 bhej diye UPI pe, aur Sukku ko bolo 9123456780 pe call kare",
        "Mail rahul.mehta@gmail.com and Priya Sharma about https://docs.google.com/document/d/xyz/edit",
        "राहुल और अर्जुन शर्मा कल आएंगे",
        "Mom ❤️ ne ₹2,000 bheje, address 221B Baker Street, London NW1 6XE",
        "nothing personal here",
    ])
    func maskThenUnmaskIsIdentical(_ input: String) {
        let m = PrivacyFixtures.masker()
        let masked = m.mask(input, dataClass: .c2)
        #expect(m.session.unmask(masked.text) == input)
    }

    @Test func fakeLLMEchoesTokensInTextAndToolArgs() throws {
        let m = PrivacyFixtures.masker()
        let masked = m.mask("Sukku ne pucha Rahul Mehta ka number kya hai", dataClass: .c2).text
        #expect(masked == "⟨PERSON_1⟩ ne pucha ⟨PERSON_2⟩ ka number kya hai")
        // The "model" replies with tokens and calls a tool with a reference + message body.
        let reply = "Sending ⟨PERSON_2⟩'s number to ⟨PERSON_1⟩."
        #expect(m.session.unmask(reply) == "Sending Rahul Mehta's number to Sukku.")
        let args = try m.session.resolveArguments(
            ["to": "⟨PERSON_1⟩", "text": "⟨PERSON_2⟩ ka number hai"], referenceKeys: ["to"])
        #expect(args.references["to"]?.entityID == "sukku")
        #expect(args.values["text"] == "Rahul Mehta ka number hai")
        #expect(args.values["to"] == "Sukku")
    }

    @Test func referenceErrors() {
        let s = PrivacyFixtures.masker().session
        #expect(throws: ReferenceError.notAReference("Rahul")) { try s.resolveReference("Rahul") }
        #expect(throws: ReferenceError.unknownToken("⟨PERSON_9⟩")) { try s.resolveReference("⟨PERSON_9⟩") }
        #expect(throws: ReferenceError.secretNotAllowed) { try s.resolveReference("⟨SECRET⟩") }
    }

    @Test func unknownTokensStay() {
        let s = MaskSession()
        #expect(s.unmask("Hi ⟨PERSON_7⟩ and ⟨ok⟩") == "Hi ⟨PERSON_7⟩ and ⟨ok⟩")
    }
}

@Suite("Streaming unmask")
struct StreamingUnmaskTests {
    static func session() -> MaskSession {
        let m = PrivacyFixtures.masker()
        _ = m.mask("Rahul Mehta and Sukku, 9876543210", dataClass: .c2)
        return m.session
    }

    static let full = "Tell ⟨PERSON_1⟩ that ⟨PERSON_2⟩ will call ⟨PHONE_1⟩ ⟨SECRET⟩ soon."
    static let expected = "Tell Rahul Mehta that Sukku will call 9876543210 ⟨SECRET⟩ soon."

    @Test(arguments: [1, 2, 3, 5, 7, 11, 64])
    func splitsAtEveryChunkSize(_ size: Int) {
        var u = Self.session().streamingUnmasker()
        var out = ""
        var chunk = ""
        for ch in Self.full {
            chunk.append(ch)
            if chunk.count == size {
                out += u.feed(chunk)
                chunk = ""
            }
        }
        out += u.feed(chunk)
        out += u.finish()
        #expect(out == Self.expected)
    }

    @Test func neverEmitsHalfATokenBeforeItCloses() {
        var u = Self.session().streamingUnmasker()
        #expect(u.feed("Hello ⟨PER") == "Hello ")
        #expect(u.feed("SON_") == "")
        #expect(u.feed("1⟩!") == "Rahul Mehta!")
    }

    @Test func plainBracketsPassThrough() {
        var u = Self.session().streamingUnmasker()
        let a = u.feed("math ⟨x, y⟩ pair ⟨")
        let b = u.feed("lower⟩ done")
        #expect(a + b + u.finish() == "math ⟨x, y⟩ pair ⟨lower⟩ done")
    }

    @Test func unfinishedTokenFlushedAtEnd() {
        var u = Self.session().streamingUnmasker()
        #expect(u.feed("bye ⟨PERS") == "bye ")
        #expect(u.finish() == "⟨PERS")
    }
}
