import Foundation
import Testing
@testable import OmiAgent

@Suite struct FastPathFolderTests {
    @Test func opensExistingFolder() throws {
        let home = NSTemporaryDirectory() + "fp-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: home + "/OmiTest/r1", withIntermediateDirectories: true)
        #expect(FastPath.folderPath("OmiTest/r1", home: home) == home + "/OmiTest/r1")
        #expect(FastPath.folderPath("missing", home: home) == nil)
    }

    @Test func compoundGoesToAgent() {
        #expect(FastPath.match("open the Downloads folder and tell me the biggest file") == nil)
    }

    @Test func fileNamesAreNotFolders() {
        #expect(FilesPack.fileExtensions.contains("txt"))
    }

    @Test func dataToolsAreNotReplayed() {
        #expect(AgentRuntime.nonReplayable.contains("computer.do"))
        #expect(AgentRuntime.nonReplayable.contains("screen.read"))
    }
}
