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

    /// One pass of the script; schedules the next pass at the end.
    private func run() {
        round += 1
        let m = panel.model
        var at = 0.0
        func step(_ seconds: Double, _ action: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + at) { MainActor.assumeIsolated { action() } }
            at += seconds
        }

        // Wake: the pill springs out of the icon.
        step(1.6) { [self] in
            m.speaking = false; m.followUp = false; m.result = nil
            m.state = .listening(final: "", interim: "")
            live = true
            panel.show()
        }
        // Words stream in.
        let words = ["play", "anuv", "jain", "on", "spotify"]
        for i in words.indices {
            step(0.32) {
                let done = words[..<i].joined(separator: " ")
                m.state = .listening(final: done, interim: words[i])
            }
        }
        step(0.6) { m.state = .listening(final: words.joined(separator: " "), interim: "") }
        // Heard + shimmer.
        step(2.2) { [self] in
            live = false
            m.state = .thinking(said: "Play Anuv Jain on Spotify")
        }
        // Answer: reply, result, chips; Omi speaking.
        step(2.4) {
            m.state = .answer(said: "Play Anuv Jain on Spotify", reply: "Playing Tu Keh De Toh.", details: nil)
            m.result = PanelResult(kind: .media, title: "Tu Keh De Toh", subtitle: "Anuv Jain", chip: "Now playing", playing: true,
                                   actions: [.init(id: "next", label: "Next"), .init(id: "more", label: "More like this")])
            m.speaking = true
        }
        // Follow-up window.
        step(1.6) { [self] in m.speaking = false; m.followUp = true; live = true }
        step(0.9) { m.followUp = false; m.state = .listening(final: "who sings it", interim: "") }
        step(1.6) { [self] in live = false; m.state = .thinking(said: "Who sings it?") }
        step(3.0) {
            m.state = .answer(said: "Who sings it?", reply: "Anuv Jain. It's from his 2023 album, Dastakhat.", details: nil)
            m.result = PanelResult(kind: .media, title: "Tu Keh De Toh", subtitle: "Anuv Jain", chip: "Now playing", playing: true)
        }
        // Shrink to the live chip, then melt back.
        step(4.2) { [self] in panel.collapse(after: 3.4) }
        step(1.0) {}
        // Home (what a click on the icon shows).
        step(3.4) { [self] in
            m.state = .idle(greeting: "Good afternoon, Abhigyan.", recent: [
                RecentItem(glyph: "✓", text: "Played Anuv Jain on Spotify", time: "12:41"),
                RecentItem(glyph: "✉︎", text: "Emailed Q4 invoices to Rahul", time: "11:48")],
                suggestions: ["Any unread on WhatsApp?", "Play lo-fi", "What's next today?"], openLoops: [])
            panel.show()
        }
        step(0.9) { [self] in panel.hide() }
        // Confirm: the exact message, Edit / Cancel / Send.
        step(3.6) { [self] in
            m.state = .confirm(ConfirmInfo(badge: "WhatsApp · needs OK", question: "Send this to Rahul?",
                                           fields: [("To", "Rahul Mehta")], bodyText: "Running 10 minutes late, start without me.",
                                           primary: "Send"))
            panel.show()
        }
        // Ask-user choices.
        step(3.2) {
            m.state = .choice(question: "Which Rahul?", options: [
                ChoiceOption("Rahul Mehta", detail: "WhatsApp"), ChoiceOption("Rahul (Office)", detail: "Work email"),
                ChoiceOption("Rahul Verma", detail: "iMessage")])
        }
        step(0.9) { [self] in panel.hide() }
        // A proactive notice.
        step(4.0) { [self] in
            m.state = .card(CardInfo(id: "brief-\(round)", badge: "Morning brief", title: "Three things today.", rows: [
                .init(id: "e1", glyph: "◷", text: "Design review with Priya", detail: "11:30 · Google Meet"),
                .init(id: "m1", glyph: "✉", text: "Rahul replied about Q4 invoices", detail: "Important"),
                .init(id: "l1", glyph: "☐", text: "Send the deck to Ankit", detail: "Due today")],
                actions: [.init(id: "later", label: "Later"), .init(id: "read", label: "Read it to me", primary: true)]))
            panel.show()
        }
        step(1.6) { [self] in panel.hide() }
        step(0) { [self] in run() }
    }
}
