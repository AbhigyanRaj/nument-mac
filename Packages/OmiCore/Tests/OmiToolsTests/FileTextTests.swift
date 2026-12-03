import Foundation
import Testing

@testable import OmiTools

@Suite struct FileTextTests {
    func temp(_ name: String, _ text: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("filetext-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    @Test func readsTextAndTrimsIt() throws {
        let url = try temp("notes.md", "  Invoice total: Rs 1,499\n\n\n\nDue 5 Dec  \n")
        let t = try FileText.read(path: url.path).get()
        #expect(t.text == "Invoice total: Rs 1,499\n\nDue 5 Dec")
        #expect(!t.truncated)
    }

    @Test func capsLongFiles() throws {
        let url = try temp("long.txt", String(repeating: "a", count: 10_000))
        let t = try FileText.read(path: url.path, maxChars: 100).get()
        #expect(t.text.count == 100 && t.truncated)
    }

    @Test func refusesFoldersKeysAndMissingFiles() throws {
        let url = try temp("x.txt", "x")
        #expect(FileText.read(path: url.deletingLastPathComponent().path) == .failure(.folder))
        #expect(FileText.read(path: "/nope/missing.pdf") == .failure(.notFound))
        let key = try temp("id_rsa", "-----BEGIN KEY-----")
        #expect(FileText.read(path: key.path) == .failure(.privateFile))
        #expect(FileText.isPrivate("/Users/a/project/.env.local"))
    }
}
