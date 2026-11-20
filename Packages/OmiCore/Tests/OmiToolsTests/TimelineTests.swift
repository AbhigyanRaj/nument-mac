import Foundation
import OmiStore
import Testing
@testable import OmiTools

@Suite struct TimelineTests {
    @Test func storesAndFindsPagesAndClips() async throws {
        let store = TimelineStore(try OmiDatabase.inMemory())
        let now = Date()
        try await store.insert([
            .init(kind: .page, app: "Chrome", title: "Delhi to Bengaluru flights | Yatra", url: "https://yatra.com/flights", startedAt: now.addingTimeInterval(-86_400)),
            .init(kind: .window, app: "Preview", title: "Invoice_Q4.pdf", startedAt: now.addingTimeInterval(-3_600)),
        ])
        let flights = try await store.query(text: "bengaluru flights")
        #expect(flights.first?.url == "https://yatra.com/flights")
        let recent = try await store.query(text: nil, from: now.addingTimeInterval(-7_200))
        #expect(recent.map(\.title) == ["Invoice_Q4.pdf"])

        try await store.insertClip(.init(text: nil, url: "https://docs.google.com/x", sourceApp: "Chrome", copiedAt: now))
        try await store.insertClip(.init(text: "deploy command: bun run deploy", url: nil, sourceApp: "Terminal", copiedAt: now))
        #expect(try await store.searchClips("google").first?.url == "https://docs.google.com/x")
        #expect(try await store.searchClips(nil).count == 2)
    }

    @Test func policyBlocksSecretsAndPrivateSources() {
        let p = TimelinePolicy()
        #expect(!p.allowsClip(text: "Your OTP is 482913", types: [], sourceApp: "com.apple.MobileSMS"))
        #expect(!p.allowsClip(text: "hunter2", types: ["org.nspasteboard.ConcealedType"], sourceApp: nil))
        #expect(!p.allowsClip(text: "x", types: [], sourceApp: "com.1password.1password"))
        #expect(p.allowsClip(text: "meet at 5", types: ["public.utf8-plain-text"], sourceApp: "net.whatsapp.WhatsApp"))
        #expect(!p.allowsURL("https://netbanking.hdfcbank.com/login"))
        #expect(p.allowsURL("https://github.com/x"))
    }
}
