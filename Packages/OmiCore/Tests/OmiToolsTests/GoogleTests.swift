import Foundation
import Testing
@testable import OmiTools

@Suite struct GoogleTests {
    @Test func mimeEncodesHindiSubjectAndBody() {
        let m = MIME.plain(to: "a@b.com", subject: "कल की मीटिंग", body: "Haan, 5 baje milte hain 👍", inReplyTo: "<x@y>")
        #expect(m.contains("Subject: =?UTF-8?B?"))
        #expect(m.contains("In-Reply-To: <x@y>"))
        let body = m.components(separatedBy: "\r\n\r\n")[1].replacingOccurrences(of: "\r\n", with: "")
        #expect(String(data: Data(base64Encoded: body)!, encoding: .utf8) == "Haan, 5 baje milte hain 👍")
    }

    @Test func parsesCalendarDates() {
        #expect(CalendarClient.parse("2026-11-21") != nil)
        #expect(CalendarClient.parse("2026-11-21T16:00:00+05:30") != nil)
        #expect(CalendarClient.parse("2026-11-21T16:00:00.000Z") != nil)
    }

    @Test func base64URLHasNoPadding() { #expect(!Data([1, 2, 3, 4]).base64URL.contains("=")) }
}
