import Foundation
import Testing
@testable import OmiTools

@Suite struct FileToolsTests {
    func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("omi-tools-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    @Test func moveWithConflictsAndUndo() throws {
        let d = try tempDir()
        defer { try? FileManager.default.removeItem(at: d) }
        let a = d.appendingPathComponent("invoice.pdf").path, b = d.appendingPathComponent("b.txt").path
        FileManager.default.createFile(atPath: a, contents: Data("a".utf8))
        FileManager.default.createFile(atPath: b, contents: Data("b".utf8))
        let dest = d.appendingPathComponent("Finance").path
        try FileManager.default.createDirectory(atPath: dest, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dest + "/invoice.pdf", contents: Data("old".utf8))   // conflict

        let r = FileTools.move([a, b], to: dest)
        #expect(r.ok && r.verification == .verified)
        #expect(FileManager.default.fileExists(atPath: dest + "/invoice (2).pdf"))
        guard let undo = r.undo else { Issue.record("no undo"); return }
        #expect(FileTools.undo(undo))
        #expect(FileManager.default.fileExists(atPath: a) && FileManager.default.fileExists(atPath: b))
    }

    @Test func undoRecipeIsCodable() throws {
        let r = UndoRecipe.moveFiles([["/x/a", "/y/a"]])
        #expect(try JSONDecoder().decode(UndoRecipe.self, from: JSONEncoder().encode(r)) == r)
    }

    @Test func volumeReadDoesNotCrash() { _ = SystemTools.outputVolume() }
}
