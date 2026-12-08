import Foundation
import OmiLLM
import OmiPrivacy
import OmiResolve
import OmiTools

extension ToolPack {
    /// FaceTime video and audio calls.
    public static let calls: ToolPack = "calls"
}

/// FaceTime calls to a contact, with "did you mean" when the name fits more than one person.
enum CallsPack {
    static let all: [ToolDefinition] = [facetime]

    static let facetime = ToolDefinition(
        name: "calls.facetime",
        description: "Start a FaceTime call to a contact ('FaceTime mom', 'video call my sister', 'call <name>'). "
            + "audio true for a voice call. If it returns choices, ask the owner which one with ask_user, then call again "
            + "with the chosen name and asked_as set to what they first said.",
        schema: .object([
            .init("person", .string(description: "Name or relation as said ('mummy', 'office wala <name>')")),
            .init("audio", .boolean(description: "true for an audio call; default video"), required: false),
            .init("asked_as", .string(description: "What the owner first said, when this follows a 'did you mean' question"),
                  required: false),
        ]),
        risk: .reversible, timeout: .seconds(20), pack: .calls, outputClass: .c2
    ) { args, ctx in
        let person = try ToolKit.required(args, "person")
        let audio = args.bool("audio") ?? false
        guard let people = ctx.services.people else { return .fail("I can't see your contacts right now.") }
        let resolution: Resolution<PersonCandidate>
        do { resolution = try await people.resolve(person) } catch {
            return .fail("I couldn't read your contacts. Allow Nument in System Settings, Privacy, Contacts.")
        }
        switch resolution {
        case .notFound:
            return .fail("I couldn't find \(person) in your contacts.")
        case .ask(let choices, _):
            let names = choices.prefix(3).map(\.candidate.displayName)
            return .fail(question(names), data: .array(names.map { .string($0) }))
        case .pick(let s):
            let who = s.candidate
            guard let handle = who.handles?.first else {
                return .fail("\(who.displayName) has no phone number or email to FaceTime.")
            }
            if let asked = args.string("asked_as"), !asked.isEmpty,
               asked.lowercased() != person.lowercased() {
                await people.learn(query: asked, personID: who.id)
            }
            let kind = audio ? "FaceTime audio" : "FaceTime"
            if ctx.dryRun { return .ok("Would start a \(kind) call with \(who.displayName).", verified: false) }
            let place = ctx.services.placeCall ?? { await FaceTimeCaller.place(handle: $0, audio: $1) }
            guard await place(handle, audio) else { return .fail("FaceTime didn't open. Is it set up on this Mac?") }
            return .ok("Calling \(who.displayName) on \(kind).", verified: false)
        }
    }

    /// "Did you mean A or B?" (2 or 3 names from the candidates).
    static func question(_ names: [String]) -> String {
        switch names.count {
        case 0: return "Who should I call?"
        case 1: return "Did you mean \(names[0])?"
        case 2: return "Did you mean \(names[0]) or \(names[1])?"
        default: return "Did you mean \(names.dropLast().joined(separator: ", ")) or \(names.last!)?"
        }
    }
}
