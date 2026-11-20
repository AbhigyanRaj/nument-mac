import Foundation
@testable import OmiResolve

enum Fixtures {
    /// Repo root, found from this file's path (Packages/OmiCore/Tests/OmiResolveTests/Fixtures.swift).
    static let repoRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    static let lexicon: RelationshipLexicon = {
        let url = repoRoot.appendingPathComponent("App/Resources/Lexicons/relationships.json")
        do {
            return try RelationshipLexicon(data: Data(contentsOf: url))
        } catch {
            fatalError("relationships.json failed to load: \(error)")
        }
    }()

    static func p(
        _ id: String, _ name: String, nick: [String] = [], roles: [String] = [], labels: [String] = [],
        ch: Set<ContactChannel> = [.whatsapp], freq: Double = 0.2, rec: Double = 0.2, detail: String? = nil
    ) -> PersonCandidate {
        PersonCandidate(id: id, displayName: name, nicknames: nick, roles: Set(roles.map { RelationshipRole($0) }),
                        labels: labels, channels: ch, frequencyScore: freq, recencyScore: rec, detail: detail)
    }

    /// Fake contacts shaped like the owner's real ones (emoji, repeated letters, Devanagari, two Rahuls, family words).
    static let people: [PersonCandidate] = [
        p("sukku", "Sukkuuu 🐣", roles: ["SISTER"], freq: 0.9, rec: 0.9),
        p("mom", "Mom ❤️", ch: [.whatsapp, .phone], freq: 0.95, rec: 0.8),
        p("papa", "Papa ji", ch: [.whatsapp, .phone], freq: 0.7, rec: 0.5),
        p("rahul.m", "Rahul Mehta", freq: 0.7, rec: 0.6, detail: "WhatsApp, last chat yesterday"),
        p("rahul.o", "Rahul (Office)", labels: ["office", "Times Internet"], ch: [.email], freq: 0.3, rec: 0.3,
          detail: "Work email"),
        p("mamaji", "Mama Ji", ch: [.whatsapp, .phone], freq: 0.3),
        p("priya.s", "Priya Sharma", freq: 0.5),
        p("priya.c", "Priya (College)", labels: ["college", "IIITD"], freq: 0.2),
        p("bhaiya", "Bhaiya", freq: 0.6),
        p("amit", "Amit Bhai", freq: 0.1),
        p("sharma.uncle", "Sharma Uncle", freq: 0.1),
        p("nani", "Nani 👵", freq: 0.3),
        p("dadi", "Dadi", freq: 0.2),
        p("chachu", "Chachu", freq: 0.2),
        p("suresh", "सुरेश", freq: 0.2),
        p("arjun", "अर्जुन शर्मा", freq: 0.2),
        p("pooja", "पूजा", freq: 0.2),
        p("aditya", "Aditya Kumar", freq: 0.3),
        p("aditi", "Aditi", freq: 0.3),
        p("zoya", "Zoya Khan", freq: 0.2),
        p("vikram", "Vikram Singh", nick: ["Vicky"], freq: 0.4),
        p("shreya", "Shreya 🌸✨", freq: 0.4),
        p("ankit", "Ankit Gupta", roles: ["BOSS"], labels: ["office"], ch: [.email, .whatsapp], freq: 0.5),
        p("kabir", "Kabir", freq: 0.1),
        p("faizan", "Faizan Ali", freq: 0.1),
        p("gaurav", "Gaurav 🏏", freq: 0.2),
        p("ishaan", "Ishaan", freq: 0.2),
        p("karan", "Karan Malhotra", freq: 0.2),
        p("kunal", "Kunal", freq: 0.2),
        p("lakshmi", "Lakshmi Aunty", freq: 0.1),
        p("manish", "Manish Jain", freq: 0.2),
        p("nikhil", "Nikhil", freq: 0.2),
        p("om", "Om Prakash", freq: 0.1),
        p("rohit", "Rohit", freq: 0.3),
        p("tanvi", "Tanvi", freq: 0.2),
        p("varun", "Varun", freq: 0.2),
        p("waseem", "Waseem", freq: 0.1),
        p("yash", "Yash", freq: 0.2),
        p("bhavesh", "Bhavesh Patel", freq: 0.1),
        p("harsh", "Harsh", freq: 0.2),
        p("meenakshi", "Meenakshi", freq: 0.1),
        p("jatin", "Jatin", freq: 0.1),
        p("neha", "Neha Didi", freq: 0.2),
        p("wifey", "Wifey 💍", freq: 0.6),
    ]
}
