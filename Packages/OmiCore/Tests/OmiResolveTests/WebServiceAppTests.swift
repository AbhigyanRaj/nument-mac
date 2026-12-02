import Testing

@testable import OmiResolve

@Suite struct WebServiceAppTests {
    let resolver = AppResolver(apps: [
        AppCandidate(id: "com.apple.mail", name: "Mail"), AppCandidate(id: "com.google.Chrome", name: "Google Chrome"),
        AppCandidate(id: "com.github.GitHubClient", name: "GitHub Desktop"), AppCandidate(id: "net.whatsapp.WhatsApp", name: "WhatsApp"),
    ])

    @Test func websitesNeverFuzzyMatchAnApp() {
        #expect(resolver.pick("gmail") == nil)
        #expect(resolver.pick("youtube") == nil)
        #expect(resolver.pick("github") == nil)
        #expect(resolver.pick("google") == nil)
    }

    @Test func realAppsStillResolve() {
        #expect(resolver.pick("mail")?.id == "com.apple.mail")
        #expect(resolver.pick("whatsapp")?.id == "net.whatsapp.WhatsApp")
        #expect(resolver.pick("chrome")?.id == "com.google.Chrome")
        #expect(resolver.pick("github desktop")?.id == "com.github.GitHubClient")
    }
}

@Suite struct WebServiceNameTests {
    @Test func namesWebsites() {
        #expect(AppResolver.isWebService("Gmail") && AppResolver.isWebService("google docs") && AppResolver.isWebService("YouTube"))
        #expect(!AppResolver.isWebService("WhatsApp") && !AppResolver.isWebService("Mail"))
    }
}
