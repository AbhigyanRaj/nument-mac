import Testing
@testable import OmiResolve

@Suite("Apps, projects, Chrome profiles")
struct EntityResolverTests {
    static let apps = AppResolver(apps: [
        AppCandidate(id: "com.microsoft.VSCode", name: "Visual Studio Code"),
        AppCandidate(id: "com.google.Chrome", name: "Google Chrome", isRunning: true),
        AppCandidate(id: "com.google.Chrome.canary", name: "Google Chrome Canary"),
        AppCandidate(id: "net.whatsapp.WhatsApp", name: "WhatsApp"),
        AppCandidate(id: "com.apple.Music", name: "Music"),
        AppCandidate(id: "com.spotify.client", name: "Spotify"),
        AppCandidate(id: "com.tinyspeck.slackmacgap", name: "Slack"),
        AppCandidate(id: "com.cognition.devin", name: "Devin"),
        AppCandidate(id: "com.apple.Safari", name: "Safari"),
        AppCandidate(id: "com.apple.systempreferences", name: "System Settings"),
        AppCandidate(id: "com.apple.Notes", name: "Notes"),
        AppCandidate(id: "com.apple.Terminal", name: "Terminal"),
        AppCandidate(id: "com.handy.app", name: "Handy"),
        AppCandidate(id: "com.google.android.studio", name: "Android Studio"),
    ])

    @Test(arguments: [
        ("devin", "com.cognition.devin"), ("Devin", "com.cognition.devin"), ("vs code", "com.microsoft.VSCode"),
        ("vscode", "com.microsoft.VSCode"), ("code", "com.microsoft.VSCode"), ("chrome", "com.google.Chrome"),
        ("google chrome", "com.google.Chrome"), ("chrome canary", "com.google.Chrome.canary"),
        ("whatsapp", "net.whatsapp.WhatsApp"), ("whats app", "net.whatsapp.WhatsApp"), ("watsapp", "net.whatsapp.WhatsApp"),
        ("music", "com.apple.Music"), ("spotify", "com.spotify.client"), ("slack", "com.tinyspeck.slackmacgap"),
        ("Slack app", "com.tinyspeck.slackmacgap"), ("settings", "com.apple.systempreferences"),
        ("system settings", "com.apple.systempreferences"), ("notes", "com.apple.Notes"), ("terminal", "com.apple.Terminal"),
        ("handy", "com.handy.app"), ("android studio", "com.google.android.studio"), ("safari", "com.apple.Safari"),
        ("spotfy", "com.spotify.client"), ("slak", "com.tinyspeck.slackmacgap"),
    ])
    func appPicks(_ query: String, _ id: String) {
        #expect(Self.apps.resolve(query).picked?.id == id, "\(query)")
    }

    @Test(arguments: ["slack and message rahul", "photoshop", "open the window", "xyz"])
    func appNoPick(_ query: String) {
        #expect(Self.apps.pick(query) == nil, "\(query)")
    }

    @Test func learnedAppAlias() {
        let r = AppResolver(apps: [AppCandidate(id: "com.cognition.devin", name: "Devin")],
                            learnedAliases: [Alias(key: "ide", entityID: "com.cognition.devin", source: .learned)])
        #expect(r.pick("ide")?.id == "com.cognition.devin")
    }

    static let projects = ProjectResolver(projects: [
        ProjectCandidate(id: "1", name: "nument", path: "~/Desktop/nument"),
        ProjectCandidate(id: "2", name: "nument-backend", path: "~/Desktop/nument-backend"),
        ProjectCandidate(id: "3", name: "veraawell-api", path: "~/code/veraawell-api"),
        ProjectCandidate(id: "4", name: "voicely-omi", path: "~/Desktop/voicely-omi", otherNames: ["Omi"]),
        ProjectCandidate(id: "5", name: "webterm", path: "~/Desktop/webterm"),
        ProjectCandidate(id: "6", name: "galaxy", path: "~/Desktop/galaxy", otherNames: ["GalaxyMirror"]),
    ])

    @Test(arguments: [
        ("nument", "1"), ("nument backend", "2"), ("nument-backend", "2"), ("veraawell api", "3"),
        ("veraawell", "3"), ("voicely", "4"), ("omi", "4"), ("omi project", "4"), ("webterm", "5"),
        ("galaxy mirror", "6"), ("verawell api", "3"),
    ])
    func projectPicks(_ query: String, _ id: String) {
        #expect(Self.projects.resolve(query).picked?.id == id, "\(query)")
    }

    @Test func projectNotFound() {
        #expect(Self.projects.resolve("kubernetes cluster").isNotFound)
    }

    static let profiles = ChromeProfileResolver(profiles: [
        ChromeProfile(id: "Default", name: "Abhigyan", email: "abhigyan@gmail.com"),
        ChromeProfile(id: "Profile 1", name: "Abhigyan (iiitd.ac.in)", email: "abhigyan21@iiitd.ac.in"),
        ChromeProfile(id: "Profile 2", name: "Work", email: "abhigyan@timesinternet.in", aliases: ["times"]),
    ])

    @Test(arguments: [
        ("college", "Profile 1"), ("college wala chrome", "Profile 1"), ("IIITD wala", "Profile 1"),
        ("iiitd profile", "Profile 1"), ("personal", "Default"), ("main", "Default"), ("personal chrome", "Default"),
        ("work", "Profile 2"), ("office wala", "Profile 2"), ("times", "Profile 2"), ("default", "Default"),
    ])
    func profilePicks(_ query: String, _ id: String) {
        #expect(Self.profiles.resolve(query).picked?.id == id, "\(query)")
    }

    @Test func exactProfileNameWins() {
        #expect(Self.profiles.resolve("abhigyan").picked?.id == "Default")
    }

    @Test func twoPersonalProfilesAsk() {
        let r = ChromeProfileResolver(profiles: [
            ChromeProfile(id: "Profile 3", name: "Gaming", email: "gamer@gmail.com"),
            ChromeProfile(id: "Profile 4", name: "Shopping", email: "shop@gmail.com"),
        ])
        #expect(r.resolve("personal").isAsk)
    }
}

@Suite("Spoken app names for computer.do")
struct SpokenAppNameTests {
    static let apps = AppResolver(apps: [
        AppCandidate(id: "com.anthropic.claudefordesktop", name: "Claude"),
        AppCandidate(id: "com.vpnsuper.mac", name: "VPN Super"),
        AppCandidate(id: "com.apple.finder", name: "Finder"),
        AppCandidate(id: "com.google.Chrome", name: "Google Chrome"),
        AppCandidate(id: "com.apple.Terminal", name: "Terminal"),
    ])

    @Test(arguments: [("Cloud", "com.anthropic.claudefordesktop"), ("claude", "com.anthropic.claudefordesktop"),
                      ("VPN", "com.vpnsuper.mac"), ("my VPN", "com.vpnsuper.mac"), ("finder", "com.apple.finder"),
                      ("chrome", "com.google.Chrome")])
    func resolves(_ spoken: String, _ id: String) {
        #expect(Self.apps.resolve(spoken).picked?.id == id, "\(spoken)")
    }
}
