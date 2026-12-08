import Foundation
import Testing
@testable import OmiFoundation

@Suite struct RetiredFeatureTests {
    /// The server still lists 1.3 features for older builds; this build drops them from the catalog.
    @Test func serverCatalogDropsRetiredFeatures() throws {
        let json = #"""
        {"plan":"free","features":["dictation"],"catalog":[
          {"key":"dictation","title":"Dictation","blurb":"x","tier":"free","tools":[]},
          {"key":"whatsapp","title":"WhatsApp","blurb":"x","tier":"premium","tools":["whatsapp.send_message"]},
          {"key":"coding_agents","title":"Coding agents","blurb":"x","tier":"premium","tools":["dev.code"]},
          {"key":"web_answers","title":"Live web answers","blurb":"x","tier":"premium","tools":["web.search"]},
          {"key":"voice_edits","title":"Voice edits","blurb":"x","tier":"soon","teaser":"voice_edits"}]}
        """#
        let e = try JSONDecoder().decode(Entitlements.self, from: Data(json.utf8))
        #expect(e.catalog.map(\.key) == ["dictation", "web_answers", "voice_edits"])
        #expect(e.feature("voice_edits")?.tier == .free)
        #expect(e.lockedFeature(forTool: "whatsapp.send_message") == nil)
        #expect(e.lockedFeature(forTool: "web.search")?.key == "web_answers")
    }

    @Test func builtInCatalogHasNoRetiredFeature() {
        #expect(FeatureCatalog.all.allSatisfy { !FeatureCatalog.retired.contains($0.key) })
    }
}
