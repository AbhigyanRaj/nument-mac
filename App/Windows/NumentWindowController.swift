import AppKit
import OmiASR
import OmiTools
import OmiUI
import SwiftUI

/// The Nument app window: Meetings (live transcript, notes, ask), Dictations and Dictionary. The app shows in the
/// Dock while it's open and goes back to menu-bar only when it closes.
@MainActor
final class NumentWindowController: NSObject, NSWindowDelegate {
    let model = NumentAppModel()
    private var window: NSWindow?
    private var poll: Timer?
    weak var meetings: MeetingCoordinator?
    weak var voice: VoiceCoordinator?
    var learnedWords: LearnedWordStore?

    override init() {
        super.init()
        model.onSelectMeeting = { [weak self] id in self?.select(id) }
        model.onAsk = { [weak self] q in self?.ask(q) }
        model.onDeleteMeeting = { [weak self] id in self?.deleteMeeting(id) }
        model.onStartNotes = { [weak self] in self?.meetings?.startManual(); self?.refreshSoon() }
        model.onStopNotes = { [weak self] in self?.meetings?.stopNow(); self?.refreshSoon() }
        model.onCopy = { text in
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
        }
        model.onDeleteDictation = { [weak self] at in self?.voice?.deleteDictation(at: at); self?.refreshDictations() }
        model.onAddWord = { [weak self] o, c in self?.learnedWords?.learn(o, c, source: "manual"); self?.refreshWords() }
        model.onRemoveWord = { [weak self] o in self?.learnedWords?.remove(original: o); self?.refreshWords() }
    }

    /// `activate: false` brings the window up without taking focus (a call is on: never steal the meeting's window).
    func show(page: NumentAppModel.Page? = nil, activate: Bool = true) {
        if let page { model.page = page }
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 700),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "Nument"
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.minSize = NSSize(width: 860, height: 560)
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.contentView = NSHostingView(rootView: NumentAppView(model: model))
            w.center()
            window = w
        }
        NSApp.setActivationPolicy(.regular)
        refreshAll()
        if activate {
            NSApp.activate()
            window?.makeKeyAndOrderFront(nil)
        } else {
            window?.orderFrontRegardless()
        }
        startPolling()
    }

    func showMeeting(_ id: String?, activate: Bool = true) {
        show(page: .meetings, activate: activate)
        if let id { select(id) }
    }

    func windowWillClose(_ notification: Notification) {
        poll?.invalidate(); poll = nil
        NSApp.setActivationPolicy(.accessory)
    }

    var isVisible: Bool { window?.isVisible == true }

    // MARK: Refresh

    private func startPolling() {
        poll?.invalidate()
        // Live transcript: re-read every 2 s while the window is open.
        poll = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isVisible else { return }
                if self.model.page == .meetings { self.refreshMeetings() }
            }
        }
    }

    func refreshSoon() {
        Task { @MainActor [weak self] in try? await Task.sleep(for: .milliseconds(600)); self?.refreshMeetings() }
    }

    func refreshAll() {
        refreshMeetings()
        refreshDictations()
        refreshWords()
    }

    func refreshDictations() {
        model.dictations = (voice?.dictationEntries ?? []).map { DictationRow(text: $0.text, app: $0.app, at: $0.at) }
    }

    func refreshWords() {
        model.words = (learnedWords?.all ?? []).map { WordRow(original: $0.original, corrected: $0.corrected, learned: $0.source == "auto") }
    }

    func refreshMeetings() {
        guard let mc = meetings else { return }
        let store = mc.store
        let liveID = mc.liveMeetingID, writing = mc.summarizing
        model.isRecording = mc.isRecording
        model.liveNotes = mc.liveNotes
        Task { @MainActor [weak self] in
            guard let self else { return }
            let rows = (try? await store.recentMeetings(limit: 100)) ?? []
            self.model.meetings = rows.map { m in
                MeetingRow(id: m.id, title: m.title ?? "Meeting", subtitle: Self.subtitle(m), isLive: m.id == liveID, isWriting: writing.contains(m.id))
            }
            if self.model.selectedMeetingID == nil || !rows.contains(where: { $0.id == self.model.selectedMeetingID }) {
                self.model.selectedMeetingID = liveID ?? rows.first?.id
                self.model.qa = []
            }
            if let id = self.model.selectedMeetingID { await self.loadDetail(id) } else { self.model.detail = nil }
        }
    }

    private func select(_ id: String) {
        if model.selectedMeetingID != id { model.qa = [] }
        model.selectedMeetingID = id
        Task { await loadDetail(id) }
    }

    private func loadDetail(_ id: String) async {
        guard let mc = meetings, let m = try? await mc.store.meeting(id) else { return }
        let segments = (try? await mc.store.segments(id)) ?? []
        let notes = m.summaryJSON.flatMap { try? JSONDecoder().decode(MeetingNotes.self, from: Data($0.utf8)) }
        let lines = segments.enumerated().compactMap { i, s -> TranscriptLine? in
            guard let t = s.text, !t.isEmpty else { return nil }
            let sec = Int(s.startMs / 1000)
            return TranscriptLine(id: i, time: String(format: "%d:%02d", sec / 60, sec % 60), speaker: s.speaker, text: t)
        }
        let task = { (a: MeetingNotes.ActionItem) -> String in
            var t = a.text
            if let who = a.who, a.owner == .others { t = "\(who): " + t }
            if let due = a.due { t += " (by \(due))" }
            return t
        }
        model.detail = MeetingDetail(
            id: id, title: m.title ?? "Meeting", subtitle: Self.subtitle(m), isLive: id == mc.liveMeetingID,
            isWriting: mc.summarizing.contains(id), summary: notes?.summary ?? [], decisions: notes?.decisions ?? [],
            yourTasks: notes?.yourActionItems.map(task) ?? [], othersTasks: notes?.othersActionItems.map(task) ?? [],
            openQuestions: notes?.openQuestions ?? [], transcript: lines)
    }

    private func ask(_ question: String) {
        guard let mc = meetings, let qa = mc.qa, let id = model.selectedMeetingID else { return }
        let item = QAItem(question: question)
        model.qa.append(item)
        let live = id == mc.liveMeetingID ? mc.liveNotes : []
        Task { @MainActor [weak self] in
            let answer: String
            do { answer = try await qa.answer(question, meetingID: id, liveNotes: live) } catch { answer = "Couldn't answer right now. Check your connection and try again." }
            guard let self, let i = self.model.qa.firstIndex(where: { $0.id == item.id }) else { return }
            self.model.qa[i].answer = answer
        }
    }

    private func deleteMeeting(_ id: String) {
        guard let mc = meetings, id != mc.liveMeetingID else { return }
        Task { @MainActor [weak self] in
            try? await mc.store.deleteMeeting(id)
            if self?.model.selectedMeetingID == id { self?.model.selectedMeetingID = nil; self?.model.detail = nil }
            self?.refreshMeetings()
        }
    }

    static func subtitle(_ m: MeetingRecord) -> String {
        let f = DateFormatter()
        f.doesRelativeDateFormatting = true
        f.dateStyle = .medium
        f.timeStyle = .short
        var parts = [f.string(from: m.startedAt)]
        if let end = m.endedAt { parts.append("\(max(1, Int(end.timeIntervalSince(m.startedAt) / 60))) min") }
        let app: String = switch m.platform {
        case "meet": "Google Meet"; case "zoom": "Zoom"; case "teams": "Teams"; case "slack": "Slack"; case "facetime": "FaceTime"
        case "webex": "Webex"; case "discord": "Discord"; case "whatsapp": "WhatsApp"; case "manual": "In person"; default: ""
        }
        if !app.isEmpty { parts.append(app) }
        return parts.joined(separator: " · ")
    }
}
