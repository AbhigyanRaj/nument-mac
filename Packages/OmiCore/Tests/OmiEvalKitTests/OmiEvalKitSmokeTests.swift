import Foundation
import Testing
@testable import OmiEvalKit

@Test func omiEvalKitLoads() {
    #expect(OmiEvalKitModule.name == "OmiEvalKit")
}

@Test func devanagariReplyCheck() {
    #expect(Language.devanagariProblem("ठीक है, कैंसल कर दिया।") == nil)
    #expect(Language.devanagariProblem("Rahul Mehta को भेज दूँ?") == nil)
    #expect(Language.devanagariProblem("Theek hai, cancel kar diya.") != nil)
    #expect(Language.devanagariProblem("Page ka gist: Rust systems mein तेजी se adopt ho raha hai") != nil)
    #expect(Language.devanagariProblem("हाँ, ho gaya hai bilkul ठीक") != nil)
    #expect(Language.devanagariProblem("राहुल मेहता को भेज दिया: “Slides shaam tak bhej dunga.”") == nil)
}

@Test func devanagariRegexMatcherWorks() {
    #expect(Assertions.matchesRegex("ML notes aaj raat bhej dunga", #"^\P{Devanagari}+$"#))
    #expect(!Assertions.matchesRegex("ML नोट्स आज रात", #"^\P{Devanagari}+$"#))
    #expect(Assertions.matchesRegex("यह अभी नहीं हो पाएगा।", Assertions.canNotPattern))
}
