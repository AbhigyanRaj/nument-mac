import Foundation
import Testing
@testable import OmiTools

/// Chrome profiles from a Local State fixture (Settings → Chrome and onboarding list these).
@Suite struct ChromeProfilesTests {
    /// Trimmed from a real Local State: extra keys, a profile without an email, two-digit profile numbers.
    static let fixture = #"""
    {
      "browser": { "enabled_labs_experiments": [] },
      "profile": {
        "last_used": "Profile 1",
        "info_cache": {
          "Profile 10": { "name": "Work", "user_name": "me@company.in", "gaia_name": "Me", "is_using_default_name": false },
          "Default": { "name": "Abhigyan", "user_name": "abhigyan@gmail.com", "active_time": 1.7e9 },
          "Profile 2": { "name": "Guest-ish", "user_name": "" },
          "Profile 1": { "name": "iiitd.ac.in", "user_name": "Abhigyan@IIITD.ac.in" },
          "Profile 3": { "user_name": "x@y.z" }
        }
      }
    }
    """#

    @Test func parsesProfilesInChromeOrder() {
        let p = ChromeProfiles.parse(localState: Data(Self.fixture.utf8))
        #expect(p.map(\.directory) == ["Default", "Profile 1", "Profile 2", "Profile 3", "Profile 10"])
        #expect(p[0] == ChromeProfile(directory: "Default", name: "Abhigyan", email: "abhigyan@gmail.com"))
        #expect(p[1].name == "iiitd.ac.in" && p[1].email == "Abhigyan@IIITD.ac.in")
        #expect(p[2].email.isEmpty)
        #expect(p[3].name == "Profile 3", "no name falls back to the folder")
        #expect(p[4].name == "Work")
    }

    @Test func badOrMissingLocalStateGivesNoProfiles() {
        #expect(ChromeProfiles.parse(localState: Data("not json".utf8)).isEmpty)
        #expect(ChromeProfiles.parse(localState: Data(#"{"profile":{}}"#.utf8)).isEmpty)
    }

    @Test func connectionMatchesBridgeEmails() {
        let p = ChromeProfiles.parse(localState: Data(Self.fixture.utf8))
        // Case-insensitive email match.
        #expect(ChromeProfiles.connected(p, sessionEmails: ["abhigyan@iiitd.ac.in"]) == ["Profile 1"])
        #expect(ChromeProfiles.connected(p, sessionEmails: ["abhigyan@gmail.com", "me@company.in"]) == ["Default", "Profile 10"])
        // A session without an email belongs to the only profile without one.
        #expect(ChromeProfiles.connected(p, sessionEmails: [""]) == ["Profile 2"])
        #expect(ChromeProfiles.connected(p, sessionEmails: []).isEmpty)
        #expect(ChromeProfiles.connected(p, sessionEmails: ["someone@else.com"]).isEmpty)
    }
}
