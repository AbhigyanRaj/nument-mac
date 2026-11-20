import Darwin
import Foundation
import OmiBridge
import Testing
@testable import OmiTools

@Suite struct ChromeToolsTests {
    @Test(arguments: [
        ("github.com", "https://github.com"),
        ("https://x.com/a", "https://x.com/a"),
        ("best biryani near me", "https://www.google.com/search?q=best%20biryani%20near%20me"),
        ("node.js docs", "https://www.google.com/search?q=node.js%20docs"),
    ])
    func urlFor(_ input: String, _ expected: String) { #expect(ChromeTools.urlFor(input) == expected) }

    @Test func profilesReadDoesNotCrash() { _ = ChromeProfiles.list() }

    @Test func notConnectedGivesHelpfulMessage() async {
        let server = BridgeServer(socketPath: "/tmp/omi-ct-\(UUID().uuidString.prefix(6)).sock", verifier: SameUserVerifier())
        let r = await ChromeTools(bridge: server).readPage()
        #expect(!r.ok && r.summary.contains("Settings → Chrome"))
    }
}
