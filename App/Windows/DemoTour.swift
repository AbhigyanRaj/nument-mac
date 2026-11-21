import AppKit
import OmiUI

/// OMI_DEMO_STATE=tour: the real panel, anchored under the menu-bar icon, looping through a scripted conversation
/// with real springs and morphs. No microphone, wake word, audio or network: the level is a fake signal.
@MainActor
final class DemoTour {
    private let panel: PanelController
    private var levelTimer: Timer?
    private var live = false
    private var round = 0

    init(panel: PanelController) { self.panel = panel }

    func start() {
        levelTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickLevel() }
        }
        run()
    }

    private func tickLevel() {
        let m = panel.model
        guard live else { m.level = max(0, m.level - 0.06); return }
        let t = Date().timeIntervalSinceReferenceDate
        let speech = abs(sin(t * 3.3)) * abs(sin(t * 1.9 + 1.2))
        m.level = min(1, 0.18 + 0.7 * speech + Double.random(in: 0...0.12))
    }

    /// Wake on `app`, then stream `words` into the pill.
    private func say(_ words: [String], app: String, step: (Double, @escaping @MainActor () -> Void) -> Void) {
        let m = panel.model
        step(1.0) { [self] in
            m.speaking = false; m.followUp = false; m.result = nil
            m.state = .listening(final: "", interim: "")
            live = true
            panel.show()
            m.frontApp = app
        }
        for i in words.indices {
            step(0.34) {
                m.state = .listening(final: words[..<i].joined(separator: " "), interim: words[i])
            }
        }
        step(0.5) { m.state = .listening(final: words.joined(separator: " "), interim: "") }
    }

    /// One pass of the script; schedules the next pass at the end.
    private func run() {
        round += 1
        let m = panel.model
        var at = 0.0
        func step(_ seconds: Double, _ action: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + at) { MainActor.assumeIsolated { action() } }
            at += seconds
        }

        // 1. "Tell Rahul I'm running late" from WhatsApp: pill, heard, confirm, sent chip.
        say(["tell", "rahul", "i\u{2019}m", "running", "late"], app: "net.whatsapp.WhatsApp", step: step)
        step(2.0) { [self] in live = false; m.state = .thinking(said: "Tell Rahul I\u{2019}m running late") }
        step(4.2) {
            m.state = .confirm(ConfirmInfo(badge: "WhatsApp · needs OK", question: "Send this to Rahul?",
                                           fields: [("To", "Rahul Mehta")], bodyText: "Running 10 minutes late, start without me.",
                                           primary: "Send"))
        }
        step(1.8) {
            m.state = .done(summary: "Sent to Rahul.", steps: [], undoLabel: nil, cost: nil)
            m.result = PanelResult(kind: .message, title: "Rahul Mehta", subtitle: "WhatsApp", chip: "Sent to Rahul",
                                   appBundleID: "net.whatsapp.WhatsApp")
        }
        step(3.2) { [self] in panel.collapse(after: 2.6) }
        step(3.2) {}

        // 2. "Play Anuv Jain": pill, heard, answer with the song, chips, live chip.
        say(["play", "anuv", "jain"], app: "com.apple.Notes", step: step)
        step(1.8) { [self] in live = false; m.state = .thinking(said: "Play Anuv Jain") }
        step(1.6) {
            m.state = .answer(said: "Play Anuv Jain", reply: "Playing Tu Keh De Toh.", details: nil)
            m.result = PanelResult(kind: .media, title: "Tu Keh De Toh", subtitle: "Anuv Jain", chip: "Now playing", playing: true,
                                   actions: [.init(id: "next", label: "Next"), .init(id: "more", label: "More like this")])
            m.speaking = true
        }
        step(2.6) { [self] in m.speaking = false; m.followUp = true; live = true }
        step(1.4) { [self] in m.followUp = false; live = false }
        step(1.4) { [self] in panel.collapse(after: 3.0) }
        step(3.6) {}

        // 3. "What's next today?": the reply and a calendar result with Join.
        say(["what\u{2019}s", "next", "today"], app: "com.apple.mail", step: step)
        step(1.6) { [self] in live = false; m.state = .thinking(said: "What\u{2019}s next today?") }
        step(3.6) {
            m.state = .answer(said: "What\u{2019}s next today?", reply: "Standup at 11 with Rahul.", details: nil)
            m.result = PanelResult(kind: .event, title: "Standup", subtitle: "11:00 · Google Meet",
                                   actions: [.init(id: "join", label: "Join")], appBundleID: "com.apple.iCal")
        }
        step(1.0) { [self] in panel.hide() }

        // 4. A proactive notice.
        step(4.2) { [self] in
            m.state = .card(CardInfo(id: "brief-\(round)", badge: "Morning brief", title: "Three things today.", rows: [
                .init(id: "e1", glyph: "◷", text: "Design review with Priya", detail: "11:30 · Google Meet"),
                .init(id: "m1", glyph: "✉", text: "Rahul replied about Q4 invoices", detail: "Important"),
                .init(id: "l1", glyph: "☐", text: "Send the deck to Ankit", detail: "Due today")],
                actions: [.init(id: "later", label: "Later"), .init(id: "read", label: "Read it to me", primary: true)]))
            panel.show()
        }
        step(1.4) { [self] in panel.hide() }
        step(0) { [self] in run() }
    }
}
