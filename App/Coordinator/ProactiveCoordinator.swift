import AppKit
import ApplicationServices
import OmiAgent
import OmiFoundation
import OmiStore
import OmiTools
import OmiUI

/// Shows the proactive engine's cards in the panel (D1–D3, B3): the morning brief on the first activity of the day,
/// nudges, fired watchers and reminders, the weekly memory review. Never interrupts: nothing shows while `isBusy()`
/// (listening, thinking, dictating, speaking, in a call) or while the panel shows something else.
///
/// Wiring (AppDelegate, after the VoiceCoordinator exists):
///     let proactive = ProactiveCoordinator.make(env: env, panel: panel, settings: settingsStore.snapshot)
///     proactive.isBusy = { [weak voice] in voice.map { $0.mode != .idle || $0.isSpeaking || $0.inCall() } ?? true }
///     proactive.start()
@MainActor
final class ProactiveCoordinator {
    let engine: ProactiveEngine
    private let panel: PanelController
    /// Omi must not interrupt now (VoiceCoordinator mode != .idle, speaking, or in a Meet/Zoom call).
    var isBusy: () -> Bool = { false }
    /// Says one line in Omi's voice (VoiceCoordinator.speakNotice). nil → cards only.
    var speak: ((String) -> Void)?
    private var prefs: ProactivePrefs
    private var timer: Timer?
    private var queue: [ProactiveCard] = []
    private var showing: ProactiveCard?
    private var hideTask: Task<Void, Never>?
    private var polling = false
    private var observers: [NSObjectProtocol] = []
    /// The last promise nudge and when it showed, so a spoken "done" / "later" right after it applies to it.
    private var recentPromise: (card: ProactiveCard, at: Date)?

    init(engine: ProactiveEngine, panel: PanelController, prefs: ProactivePrefs) {
        self.engine = engine
        self.panel = panel
        self.prefs = prefs
    }

    /// Builds the engine from the app's services: Google (when connected), WhatsApp (only when it's open), memory,
    /// the shell (build watchers) and one LLM client for the brief line.
    static func make(env: AppEnvironment, panel: PanelController, settings: SettingsSnapshot) -> ProactiveCoordinator {
        let google = env.google
        let whatsapp = AppWhatsApp()
        let memory = env.memory
        let sources = ProactiveSources(
            calendar: { @Sendable in await MainActor.run { google.calendar() } },
            gmail: { @Sendable in await MainActor.run { google.mail() } },
            whatsapp: { whatsapp },
            whatsappReady: { @Sendable in
                await MainActor.run {
                    AXIsProcessTrusted()
                        && !NSRunningApplication.runningApplications(withBundleIdentifier: WhatsAppDriver.bundleID).isEmpty
                }
            },
            memory: memory,
            knownEntities: { (try? await memory.knownPeople()) ?? [] },
            // The Mac's own calendars and reminders, only once the owner has allowed them (a poll never asks).
            localEvents: { from, to in
                guard let ek = AppleEventKit.shared, AppleEventKit.calendarAuthorized,
                      let events = try? await ek.events(from: from, to: to) else { return nil }
                return events.map(ProactiveSources.event)
            },
            reminders: {
                guard let ek = AppleEventKit.shared, AppleEventKit.remindersAuthorized else { return nil }
                return try? await ek.reminders()
            })
        let res = Bundle.main.resourceURL ?? URL(fileURLWithPath: ".")
        let engine = ProactiveEngine(
            store: ProactiveStore(env.database), sources: sources,
            llm: try? Brain.makeLLM(secrets: env.secrets, database: env.database), prompts: try? PromptLibrary(resources: res),
            ownerName: settings.ownerName, prefs: prefs(settings))
        let c = ProactiveCoordinator(engine: engine, panel: panel, prefs: prefs(settings))
        c.timeline = env.timeline
        return c
    }

    static func prefs(_ s: SettingsSnapshot) -> ProactivePrefs {
        var p = ProactivePrefs()
        p.briefEnabled = s.proactiveBriefEnabled
        p.briefMinutes = s.proactiveBriefMinutes
        p.speak = s.proactiveSpeak
        p.nudgesEnabled = s.proactiveNudges && s.labsProactive   // suggestions are a Labs feature in 1.1
        p.maxNudgesPerHour = s.proactiveMaxNudgesPerHour
        p.quietStartMinutes = s.proactiveQuietStart
        p.quietEndMinutes = s.proactiveQuietEnd
        p.memoryReview = s.proactiveMemoryReview
        return p
    }

    /// Settings changed (SettingsWindowController.onSettingsChanged).
    func apply(_ s: SettingsSnapshot) {
        let p = Self.prefs(s)
        prefs = p
        let name = s.ownerName
        Task { [engine] in
            await engine.update(prefs: p)
            await engine.update(ownerName: name)
        }
    }

    /// Polls every 30 s; also checks right after the screen unlocks or the Mac wakes.
    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        let dnc = DistributedNotificationCenter.default()
        observers.append(dnc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.noteActivity() }
        })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self?.noteActivity() } }
        })
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.poll() }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        for o in observers { DistributedNotificationCenter.default().removeObserver(o); NSWorkspace.shared.notificationCenter.removeObserver(o) }
        observers = []
    }

    /// The owner is here (⌥ tap, wake word, unlock). Optional: the 30 s poll also notices keyboard and mouse input.
    func noteActivity() {
        Task { [weak self] in
            guard let self, let card = await self.engine.noteActivity() else { return }
            self.enqueue([card])
        }
    }

    /// Seconds since the last keyboard / mouse / trackpad event.
    static func idleSeconds() -> Double {
        guard let any = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
    }

    private var interruptible: Bool {
        if isBusy() { return false }
        if panel.isVisible, showing == nil { return false }   // the owner is reading an answer
        return true
    }

    /// The local activity timeline, for routine suggestions (set by `make`).
    var timeline: TimelineStore?
    private var routines: [String: RoutineSuggestion] = [:]

    /// Once a day, while the owner is active: the strongest repeated routine becomes a "one word" offer.
    private func checkRoutines() {
        let d = UserDefaults.standard
        guard let timeline, Date().timeIntervalSince1970 - d.double(forKey: "routine.lastCheck") > 20 * 3600 else { return }
        d.set(Date().timeIntervalSince1970, forKey: "routine.lastCheck")
        let dismissed = Set(d.stringArray(forKey: "routine.dismissed") ?? [])
        Task { [weak self] in
            let ideas = await RoutineMiner().suggestions(from: TimelineActivitySource(store: timeline), now: Date())
            guard let self, let s = ideas.first(where: { $0.confidence >= 0.6 && !dismissed.contains($0.id) }) else { return }
            self.routines[s.id] = s
            let card = ProactiveCard(id: "routine:" + s.id, kind: .routine, badge: "Routine", title: s.message, spoken: nil,
                                     actions: [.init("routine_save", "Make it one word", primary: true), .init("routine_no", "Not now")])
            self.enqueue([card])
        }
    }

    private func poll() {
        if showing != nil, !isShowingCard { showing = nil }   // Esc, or the owner started talking
        guard !polling, interruptible else { return }
        polling = true
        let active = Self.idleSeconds() < 120
        if active { checkRoutines() }
        Task { [weak self] in
            guard let self else { return }
            defer { self.polling = false }
            var cards: [ProactiveCard] = []
            if active, let card = await self.engine.noteActivity() { cards.append(card) }
            cards += await self.engine.tick()
            self.enqueue(cards)
        }
    }

    private var isShowingCard: Bool {
        guard panel.isVisible, case .card(let info) = panel.model.state else { return false }
        return info.id == showing?.id
    }

    private func enqueue(_ cards: [ProactiveCard]) {
        for c in cards where c.id != showing?.id && !queue.contains(where: { $0.id == c.id }) { queue.append(c) }
        showNext()
    }

    private func showNext() {
        guard showing == nil || !isShowingCard, interruptible, !queue.isEmpty else { return }
        let card = queue.removeFirst()
        show(card)
        if card.kind == .openLoop || card.kind == .replyNudge { recentPromise = (card, Date()) }
        Task { [engine] in await engine.delivered(card) }
        if prefs.speak, let line = card.spoken, !line.isEmpty { speak?(line) }
    }

    private func show(_ card: ProactiveCard) {
        showing = card
        panel.model.onCardAction = { [weak self] action, row in self?.handle(action, row: row) }
        panel.model.state = .card(Self.info(card))
        panel.show()
        panel.reposition()
        hideTask?.cancel()
        let seconds: Double = [.brief, .memoryReview].contains(card.kind) ? 120 : 60
        let id = card.id
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled, self.showing?.id == id, self.isShowingCard else { return }
            self.close()
        }
    }

    private func close() {
        hideTask?.cancel()
        if isShowingCard { panel.hide() }
        showing = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.showNext() }
    }

    /// The owner spoke right after a promise nudge: "done" / "ho gaya" or "later" / "baad mein" is handled here
    /// (returns the line to say); anything else returns nil and goes to the agent as usual.
    func interceptUtterance(_ said: String) -> String? {
        guard let recent = recentPromise, Date().timeIntervalSince(recent.at) < 120,
              let action = PromiseReply.action(for: said) else { return nil }
        recentPromise = nil
        let card = recent.card
        Task { [engine] in _ = await engine.perform(action, on: card) }
        if showing?.id == card.id { hideTask?.cancel(); if isShowingCard { panel.hide() }; showing = nil }
        return action == "loop_done" ? "Nice, marked it done." : "Okay, I'll remind you later."
    }

    private func handle(_ action: String, row: String?) {
        guard let card = showing else { return }
        if card.kind == .routine, let s = routines[String(card.id.dropFirst("routine:".count))] {
            if action == "routine_save" {
                let name = (s.minuteOfDay ?? 600) < 720 ? "morning routine" : "evening routine"
                Task { [weak self] in
                    _ = try? await TeachSetup.book?.save(s.asSkill(name: name, now: Date()))
                    self?.hideTask?.cancel()
                    self?.panel.model.state = .done(summary: "Saved. Say \"run my \(name)\" any time.", steps: [], undoLabel: nil, cost: nil)
                    self?.showing = nil
                }
            } else {
                let d = UserDefaults.standard
                d.set((d.stringArray(forKey: "routine.dismissed") ?? []) + [s.id], forKey: "routine.dismissed")
                close()
            }
            return
        }
        if action == "loop_done" || action == "loop_later" { recentPromise = nil }
        Task { [weak self] in
            guard let self else { return }
            switch await self.engine.perform(action, row: row, on: card) {
            case .none: break
            case .close: self.close()
            case .openURL(let s):
                if MeetingLinks.first(in: s) != nil {
                    _ = await MeetingLinks.open(s)   // Zoom links in the Zoom app, like calendar.join_meeting
                } else if let url = URL(string: s) {
                    NSWorkspace.shared.open(url)
                }
                self.close()
            case .openApp(let bundleID):
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) { NSWorkspace.shared.open(url) }
                self.close()
            case .update(let next):
                self.showing = next
                self.panel.model.state = .card(Self.info(next))
                self.panel.reposition()
            case .notice(let text):
                self.hideTask?.cancel()
                self.panel.model.state = .done(summary: text, steps: [], undoLabel: nil, cost: nil)
                self.panel.reposition()
                self.showing = nil
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(2))
                    guard let self, case .done = self.panel.model.state, !self.isBusy() else { return }
                    self.panel.hide()
                    self.showNext()
                }
            }
        }
    }

    static func info(_ c: ProactiveCard) -> CardInfo {
        CardInfo(
            id: c.id, badge: c.badge, title: c.title,
            rows: c.rows.map { r in
                CardInfo.Row(id: r.id, glyph: r.glyph, text: r.text, detail: r.detail,
                             actions: r.actions.map { CardInfo.Action(id: $0.id, label: $0.label, primary: $0.primary) })
            },
            actions: c.actions.map { CardInfo.Action(id: $0.id, label: $0.label, primary: $0.primary) })
    }
}
