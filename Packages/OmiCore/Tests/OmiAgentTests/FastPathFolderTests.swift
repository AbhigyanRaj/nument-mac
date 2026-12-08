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

    @Test func homeFoldersWithoutTheWordFolder() {
        let home = NSHomeDirectory()
        for (say, dir) in [("open downloads", "Downloads"), ("open my documents", "Documents"), ("show my desktop", "Desktop"),
                           ("downloads kholo", "Downloads"), ("show my pictures in finder", "Pictures")] {
            let m = FastPath.match(say)
            #expect(m?.tool == "files.open", "\(say)")
            #expect(m?.args["path"] == home + "/" + dir, "\(say)")
        }
        #expect(FastPath.match("open home")?.args["path"] == home)
        for miss in ["open downloads and delete the zip", "downloads", "open download manager", "what's on my desktop"] {
            #expect(FastPath.match(miss)?.ruleID != "fast.open_folder", "\(miss)")
        }
    }

    @Test func rulesOnlySystemToolsAreHidden() {
        for name in ["system.lock_screen", "system.wifi"] {
            let def = SystemPack.all.first { $0.name == name }
            #expect(def != nil, "\(name)")
            #expect(def?.exposedToModel == false)
        }
    }

    @Test func fileNamesAreNotFolders() {
        #expect(FilesPack.fileExtensions.contains("txt"))
    }
}

@Suite struct CancelledActionTests {
    @Test func unrelatedAskDoesNotRetry() {
        #expect(!AgentRuntime.asksToRetry("open TextEdit and compute 45 times 12", tool: "whatsapp.send_message"))
        #expect(AgentRuntime.asksToRetry("send it again", tool: "whatsapp.send_message"))
        #expect(AgentRuntime.asksToRetry("whatsapp myself hi", tool: "whatsapp.send_message"))
    }
}
