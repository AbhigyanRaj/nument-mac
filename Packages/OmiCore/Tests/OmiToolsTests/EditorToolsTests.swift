import Foundation
import Testing

@testable import OmiTools

@Suite struct EditorToolsTests {
    let cursorURL = URL(fileURLWithPath: "/Applications/Cursor.app")
    let codeURL = URL(fileURLWithPath: "/Applications/Visual Studio Code.app")

    @Test func picksTheNamedOrFirstInstalledEditor() {
        let installed = ["com.microsoft.VSCode": codeURL, "com.todesktop.230313mzl4w4u92": cursorURL]
        #expect(EditorTools.pick(nil, installed: installed)?.name == "Cursor")
        #expect(EditorTools.pick("VS Code", installed: installed)?.name == "Visual Studio Code")
        #expect(EditorTools.pick("xcode", installed: installed)?.name == "Xcode")
        #expect(EditorTools.pick(nil, installed: [:]) == nil)
    }

    @Test func commandsOpenAtTheLine() throws {
        let cursor = try #require(EditorTools.known.first { $0.name == "Cursor" })
        let c = EditorTools.command(cursor, appURL: cursorURL, path: "/p/AgentRuntime.swift", line: 500)
        #expect(c.executable == "/Applications/Cursor.app/Contents/Resources/app/bin/cursor")
        #expect(c.arguments == ["-g", "/p/AgentRuntime.swift:500"])
        let xcode = try #require(EditorTools.known.first { $0.name == "Xcode" })
        #expect(EditorTools.command(xcode, appURL: cursorURL, path: "/p/a.swift", line: 9).arguments == ["-l", "9", "/p/a.swift"])
        #expect(EditorTools.command(cursor, appURL: cursorURL, path: "/p", line: nil).arguments == ["/p"])
    }

    @Test(arguments: [("settings", ""), ("mac ki settings", ""), ("bluetooth settings", "bluetooth"), ("Screen Recording", "screen recording"),
                      ("system settings", "")])
    func spokenPane(_ raw: String, _ expected: String) {
        #expect(SettingsLinks.spokenPane(raw) == expected)
    }
}
