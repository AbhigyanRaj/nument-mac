import Foundation
import OmiLLM
import OmiResolve
import OmiTools
import Testing
@testable import OmiAgent

@Suite struct CallsPackTests {
    static let lexicon = try! RelationshipLexicon(data: Data(#"{"roles":{"MOTHER":["maa","mummy","mom"]}}"#.utf8))

    static func service() -> PersonResolutionService {
        PersonResolutionService(source: InMemoryContactSource([
            PersonCandidate(id: "rs", displayName: "Rahul Sharma", channels: [.phone], frequencyScore: 0.3, recencyScore: 0.3,
                            handles: ["+91 98100 00001"]),
            PersonCandidate(id: "rv", displayName: "Rahul Verma", channels: [.phone], frequencyScore: 0.3, recencyScore: 0.3,
                            handles: ["+91 98100 00002"]),
            PersonCandidate(id: "pn", displayName: "Priya Nair", channels: [.email], frequencyScore: 0.5, recencyScore: 0.5,
                            handles: ["priya@example.com"]),
            PersonCandidate(id: "nh", displayName: "Neha Kapoor"),
        ]), aliasStore: InMemoryAliasStore(), lexicon: lexicon)
    }

    final class Placed: @unchecked Sendable {
        var calls: [(String, Bool)] = []
    }

    static func run(_ args: [String: String], people: PersonResolutionService?, placed: Placed, audio: Bool = false) async throws -> ToolResult {
        var services = ToolServices(localCalendar: nil)
        services.people = people
        services.placeCall = { h, a in placed.calls.append((h, a)); return true }
        var values = JSONObject()
        for (k, v) in args { values[k] = .string(v) }
        if audio { values["audio"] = .bool(true) }
        return try await CallsPack.facetime.execute(ToolArguments(values: .object(values)), ToolContext(services: services))
    }

    @Test func callsAClearMatch() async throws {
        let placed = Placed()
        let r = try await Self.run(["person": "Priya"], people: Self.service(), placed: placed, audio: true)
        #expect(r.ok)
        #expect(r.summary == "Calling Priya Nair on FaceTime audio.")
        #expect(placed.calls.first?.0 == "priya@example.com")
        #expect(placed.calls.first?.1 == true)
    }

    @Test func asksDidYouMeanForTwoRahuls() async throws {
        let placed = Placed()
        let r = try await Self.run(["person": "Rahul"], people: Self.service(), placed: placed)
        #expect(!r.ok)
        #expect(r.summary.hasPrefix("Did you mean Rahul"))
        #expect(r.summary.contains("Sharma") && r.summary.contains("Verma"))
        #expect(placed.calls.isEmpty)
    }

    @Test func pickedNameCallsAndIsRemembered() async throws {
        let people = Self.service()
        let placed = Placed()
        let r = try await Self.run(["person": "Rahul Verma", "asked_as": "Rahul"], people: people, placed: placed)
        #expect(r.ok)
        #expect(placed.calls.first?.0 == "+91 98100 00002")
        #expect(try await people.resolve("Rahul").picked?.id == "rv")
    }

    @Test func gracefulWhenNobodyOrNoNumber() async throws {
        let placed = Placed()
        let none = try await Self.run(["person": "Zorawar Singh"], people: Self.service(), placed: placed)
        #expect(!none.ok && none.summary.contains("couldn't find"))
        let noNumber = try await Self.run(["person": "Neha Kapoor"], people: Self.service(), placed: placed)
        #expect(!noNumber.ok && noNumber.summary.contains("no phone number"))
        let noContacts = try await Self.run(["person": "Priya"], people: nil, placed: placed)
        #expect(!noContacts.ok)
        #expect(placed.calls.isEmpty)
    }

    @Test func questionWording() {
        #expect(CallsPack.question(["A", "B"]) == "Did you mean A or B?")
        #expect(CallsPack.question(["A", "B", "C"]) == "Did you mean A, B or C?")
    }

    @Test func faceTimeURLs() {
        #expect(FaceTimeCaller.url(handle: "+91 98100-00001", audio: false)?.absoluteString == "facetime://+919810000001")
        #expect(FaceTimeCaller.url(handle: "priya@example.com", audio: true)?.absoluteString == "facetime-audio://priya@example.com")
        #expect(FaceTimeCaller.url(handle: "  ", audio: false) == nil)
    }

    @Test(arguments: ["FaceTime Maa", "video call Rahul", "call Priya", "Rahul ko phone karo"])
    func preselectsCalls(_ text: String) {
        #expect(ToolRegistry.preselect(text: text).contains(.calls), "\(text)")
    }
}
