import SwiftUI

// MARK: - Model (filled by the app; OmiUI stays dependency-free)

public struct MeetingRow: Identifiable, Equatable, Sendable {
    public var id: String
    public var title: String
    /// "Today 3:00 PM · 42 min · Zoom"
    public var subtitle: String
    public var isLive: Bool
    public var isWriting: Bool
    public init(id: String, title: String, subtitle: String, isLive: Bool = false, isWriting: Bool = false) {
        self.id = id; self.title = title; self.subtitle = subtitle; self.isLive = isLive; self.isWriting = isWriting
    }
}

public struct TranscriptLine: Identifiable, Equatable, Sendable {
    public var id: Int
    public var time: String
    public var speaker: String
    public var text: String
    public init(id: Int, time: String, speaker: String, text: String) { self.id = id; self.time = time; self.speaker = speaker; self.text = text }
}

public struct MeetingDetail: Equatable, Sendable {
    public var id: String
    public var title: String
    public var subtitle: String
    public var isLive: Bool
    public var isWriting: Bool
    public var summary: [String]
    public var decisions: [String]
    public var yourTasks: [String]
    public var othersTasks: [String]
    public var openQuestions: [String]
    public var transcript: [TranscriptLine]
    public init(id: String, title: String, subtitle: String, isLive: Bool, isWriting: Bool, summary: [String], decisions: [String],
                yourTasks: [String], othersTasks: [String], openQuestions: [String], transcript: [TranscriptLine]) {
        self.id = id; self.title = title; self.subtitle = subtitle; self.isLive = isLive; self.isWriting = isWriting
        self.summary = summary; self.decisions = decisions; self.yourTasks = yourTasks; self.othersTasks = othersTasks
        self.openQuestions = openQuestions; self.transcript = transcript
    }
}

public struct QAItem: Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var question: String
    public var answer: String?
    public init(question: String, answer: String? = nil) { self.question = question; self.answer = answer }
}

public struct DictationRow: Identifiable, Equatable, Sendable {
    public var id: Date { at }
    public var text: String
    public var app: String
    public var at: Date
    public init(text: String, app: String, at: Date) { self.text = text; self.app = app; self.at = at }
}

public struct WordRow: Identifiable, Equatable, Sendable {
    public var id: String { original.lowercased() }
    public var original: String
    public var corrected: String
    public var learned: Bool
    public init(original: String, corrected: String, learned: Bool) { self.original = original; self.corrected = corrected; self.learned = learned }
}

@MainActor
@Observable
public final class NumentAppModel {
    public enum Page: String, CaseIterable, Identifiable, Sendable {
        case meetings = "Meetings", dictations = "Dictations", dictionary = "Dictionary"
        public var id: String { rawValue }
        var symbol: String {
            switch self {
            case .meetings: "person.2.wave.2"
            case .dictations: "text.bubble"
            case .dictionary: "character.book.closed"
            }
        }
    }

    public var page: Page = .meetings
    public var meetings: [MeetingRow] = []
    public var selectedMeetingID: String?
    public var detail: MeetingDetail?
    /// Rolling notes while the selected meeting is live.
    public var liveNotes: [String] = []
    public var isRecording = false
    public var qa: [QAItem] = []
    public var dictations: [DictationRow] = []
    public var words: [WordRow] = []
    public var dictationSearch = ""

    public var onSelectMeeting: (String) -> Void = { _ in }
    public var onAsk: (String) -> Void = { _ in }
    public var onDeleteMeeting: (String) -> Void = { _ in }
    public var onStartNotes: () -> Void = {}
    public var onStopNotes: () -> Void = {}
    public var onCopy: (String) -> Void = { _ in }
    public var onDeleteDictation: (Date) -> Void = { _ in }
    public var onAddWord: (_ original: String, _ corrected: String) -> Void = { _, _ in }
    public var onRemoveWord: (String) -> Void = { _ in }

    public init() {}
}

// MARK: - Window

public struct NumentAppView: View {
    @Bindable var model: NumentAppModel
    public init(model: NumentAppModel) { self.model = model }

    public var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(Paper.hairline).frame(width: 1)
            Group {
                switch model.page {
                case .meetings: MeetingsPage(model: model)
                case .dictations: DictationsPage(model: model)
                case .dictionary: DictionaryPage(model: model)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Paper.canvas)
        .frame(minWidth: 860, minHeight: 560)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Nument").font(.system(size: 13, weight: .semibold)).foregroundStyle(Paper.ink).padding(.horizontal, 10).padding(.top, 40).padding(.bottom, 10)
            ForEach(NumentAppModel.Page.allCases) { p in
                Button { model.page = p } label: {
                    HStack(spacing: 8) {
                        Image(systemName: p.symbol).frame(width: 18)
                        Text(p.rawValue)
                        Spacer()
                        if p == .meetings, model.isRecording { Circle().fill(Color(hex: 0xFF3B30)).frame(width: 7, height: 7) }
                    }
                    .font(.system(size: 12.5))
                    .foregroundStyle(model.page == p ? Paper.ink : Paper.ink2)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(model.page == p ? Paper.accentSoft : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.horizontal, 8)
        .frame(width: 190)
        .background(Paper.soft)
    }
}

// MARK: - Meetings

struct MeetingsPage: View {
    @Bindable var model: NumentAppModel

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Meetings").font(.system(size: 15, weight: .semibold)).foregroundStyle(Paper.ink)
                    Spacer()
                    if model.isRecording {
                        Button("Stop notes") { model.onStopNotes() }.buttonStyle(SoftButtonStyle())
                    } else {
                        Button("Start notes") { model.onStartNotes() }.buttonStyle(SoftButtonStyle())
                    }
                }
                .padding(.horizontal, 16).padding(.top, 40).padding(.bottom, 12)
                if model.meetings.isEmpty {
                    Text("Join a call in Zoom, Google Meet, Teams or Slack and Nument offers to take notes. You can also start notes by hand for an in-person meeting.")
                        .font(.system(size: 12.5)).foregroundStyle(Paper.ink3).padding(16)
                    Spacer()
                } else {
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(model.meetings) { m in
                                Button { model.onSelectMeeting(m.id) } label: { row(m) }.buttonStyle(.plain)
                                    .contextMenu { Button("Delete meeting", role: .destructive) { model.onDeleteMeeting(m.id) } }
                            }
                        }
                        .padding(.horizontal, 8)
                    }
                }
            }
            .frame(width: 280)
            Rectangle().fill(Paper.hairline).frame(width: 1)
            if let d = model.detail {
                MeetingDetailView(model: model, detail: d)
            } else {
                VStack { Spacer(); Text("Pick a meeting").foregroundStyle(Paper.ink4); Spacer() }.frame(maxWidth: .infinity)
            }
        }
    }

    private func row(_ m: MeetingRow) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                if m.isLive { LiveDot() }
                Text(m.title).font(.system(size: 13, weight: .medium)).foregroundStyle(Paper.ink).lineLimit(1)
            }
            Text(m.isLive ? "Taking notes now" : m.isWriting ? "Writing notes…" : m.subtitle)
                .font(.system(size: 11.5)).foregroundStyle(Paper.ink3).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(model.selectedMeetingID == m.id ? Paper.accentSoft : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .contentShape(Rectangle())
    }
}

struct LiveDot: View {
    @State private var on = false
    var body: some View {
        Circle().fill(Color(hex: 0xFF3B30)).frame(width: 7, height: 7).opacity(on ? 1 : 0.35)
            .onAppear { withAnimation(.easeInOut(duration: 0.9).repeatForever()) { on = true } }
    }
}

struct MeetingDetailView: View {
    @Bindable var model: NumentAppModel
    let detail: MeetingDetail
    @State private var question = ""
    @State private var tab = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    if detail.isLive { LiveDot() }
                    Text(detail.title).font(.system(size: 18, weight: .semibold)).foregroundStyle(Paper.ink)
                }
                Text(detail.isLive ? "Live · " + detail.subtitle : detail.subtitle).font(.system(size: 12)).foregroundStyle(Paper.ink3)
                Picker("", selection: $tab) { Text("Notes").tag(0); Text("Transcript").tag(1) }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 220).padding(.top, 10)
            }
            .padding(.horizontal, 22).padding(.top, 40).padding(.bottom, 12)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if tab == 0 { notes } else { transcript }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22).padding(.bottom, 20)
            }
            askBar
        }
        .onAppear { tab = defaultTab() }
        .onChange(of: detail.id) { tab = defaultTab() }
        .onChange(of: detail.isLive) { tab = defaultTab() }
    }

    @ViewBuilder private var notes: some View {
        if detail.isLive {
            section("Live notes", model.liveNotes.isEmpty ? ["Notes appear here every few minutes while the meeting runs."] : model.liveNotes)
        } else if detail.isWriting {
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Writing your notes…").foregroundStyle(Paper.ink3) }
        } else if detail.summary.isEmpty && detail.decisions.isEmpty && detail.yourTasks.isEmpty {
            Text(detail.transcript.isEmpty ? "Nothing was transcribed in this meeting." : "No notes yet. The transcript is ready.").foregroundStyle(Paper.ink3)
        } else {
            section("Summary", detail.summary)
            section("Decisions", detail.decisions)
            section("Your tasks", detail.yourTasks)
            section("Others' tasks", detail.othersTasks)
            section("Open questions", detail.openQuestions)
        }
        if !model.qa.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Questions").font(.system(size: 12, weight: .semibold)).foregroundStyle(Paper.ink3)
                ForEach(model.qa) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.question).font(.system(size: 13, weight: .medium)).foregroundStyle(Paper.ink)
                        if let a = item.answer {
                            Text(a).font(.system(size: 13)).foregroundStyle(Paper.ink2).textSelection(.enabled)
                        } else {
                            HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Thinking…").font(.system(size: 12)).foregroundStyle(Paper.ink4) }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private func section(_ title: String, _ lines: [String]) -> some View {
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Paper.ink3)
                ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("·").foregroundStyle(Paper.ink4)
                        Text(l).font(.system(size: 13.5)).foregroundStyle(Paper.ink).textSelection(.enabled)
                    }
                }
            }
        }
    }

    @ViewBuilder private var transcript: some View {
        if detail.transcript.isEmpty {
            Text(detail.isLive ? "Listening… lines appear a few seconds after they're spoken." : "No transcript.").foregroundStyle(Paper.ink3)
        } else {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(detail.transcript) { line in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(line.time).font(.system(size: 11, design: .monospaced)).foregroundStyle(Paper.ink4).frame(width: 44, alignment: .leading)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(line.speaker).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(line.speaker == "You" ? Paper.accent : Paper.ink3)
                            Text(line.text).font(.system(size: 13.5)).foregroundStyle(Paper.ink).textSelection(.enabled)
                        }
                    }
                }
            }
        }
    }

    /// A live meeting opens on its transcript; a finished one on its notes.
    func defaultTab() -> Int { detail.isLive ? 1 : 0 }

    private var askBar: some View {
        HStack(spacing: 8) {
            TextField("Ask about this meeting, like \u{201C}what did we decide on pricing?\u{201D}", text: $question)
                .textFieldStyle(.plain).font(.system(size: 13))
                .onSubmit(send)
            Button("Ask", action: send).buttonStyle(SoftButtonStyle()).disabled(question.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Paper.soft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(14)
    }

    private func send() {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        question = ""
        tab = 0
        model.onAsk(q)
    }
}

// MARK: - Dictations

struct DictationsPage: View {
    @Bindable var model: NumentAppModel

    private var rows: [DictationRow] {
        let q = model.dictationSearch.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? model.dictations : model.dictations.filter { $0.text.lowercased().contains(q) || $0.app.lowercased().contains(q) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Dictations").font(.system(size: 15, weight: .semibold)).foregroundStyle(Paper.ink)
                Spacer()
                TextField("Search", text: $model.dictationSearch).textFieldStyle(.roundedBorder).frame(width: 220)
            }
            .padding(.horizontal, 22).padding(.top, 40).padding(.bottom, 12)
            if rows.isEmpty {
                Text(model.dictations.isEmpty ? "What you dictate shows up here, newest first. Stored only on this Mac." : "Nothing matches.")
                    .font(.system(size: 12.5)).foregroundStyle(Paper.ink3).padding(.horizontal, 22)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(rows) { d in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(d.text).font(.system(size: 13.5)).foregroundStyle(Paper.ink).textSelection(.enabled)
                                HStack {
                                    Text([d.app, Self.when(d.at)].filter { !$0.isEmpty }.joined(separator: " · "))
                                        .font(.system(size: 11.5)).foregroundStyle(Paper.ink4)
                                    Spacer()
                                    Button("Copy") { model.onCopy(d.text) }.buttonStyle(.plain).font(.system(size: 11.5)).foregroundStyle(Paper.accent)
                                    Button("Delete") { model.onDeleteDictation(d.at) }.buttonStyle(.plain).font(.system(size: 11.5)).foregroundStyle(Paper.ink3)
                                }
                            }
                            .padding(12)
                            .background(Paper.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Paper.hairline))
                        }
                    }
                    .padding(.horizontal, 22).padding(.bottom, 20)
                }
            }
        }
    }

    static func when(_ date: Date) -> String {
        guard date > .distantPast.addingTimeInterval(1) else { return "" }
        let f = DateFormatter()
        f.doesRelativeDateFormatting = true
        f.dateStyle = .medium
        f.timeStyle = .short
        return f.string(from: date)
    }
}

// MARK: - Dictionary

struct DictionaryPage: View {
    @Bindable var model: NumentAppModel
    @State private var original = ""
    @State private var corrected = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Dictionary").font(.system(size: 15, weight: .semibold)).foregroundStyle(Paper.ink)
                Text("Fix a word once after dictating and Nument remembers it. You can also add names and words here.")
                    .font(.system(size: 12.5)).foregroundStyle(Paper.ink3)
            }
            .padding(.horizontal, 22).padding(.top, 40).padding(.bottom, 14)
            HStack(spacing: 8) {
                TextField("Heard as (e.g. super base)", text: $original).textFieldStyle(.roundedBorder)
                Image(systemName: "arrow.right").foregroundStyle(Paper.ink4)
                TextField("Write as (e.g. Supabase)", text: $corrected).textFieldStyle(.roundedBorder)
                Button("Add") {
                    model.onAddWord(original, corrected.isEmpty ? original : corrected)
                    original = ""; corrected = ""
                }
                .buttonStyle(SoftButtonStyle())
                .disabled(original.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(.horizontal, 22).padding(.bottom, 14)
            if model.words.isEmpty {
                Text("No words yet.").font(.system(size: 12.5)).foregroundStyle(Paper.ink4).padding(.horizontal, 22)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(model.words) { w in
                            HStack {
                                Text(w.original).font(.system(size: 13)).foregroundStyle(Paper.ink3)
                                Image(systemName: "arrow.right").font(.system(size: 10)).foregroundStyle(Paper.ink4)
                                Text(w.corrected).font(.system(size: 13, weight: .medium)).foregroundStyle(Paper.ink)
                                if w.learned { Text("learned").font(.system(size: 10.5)).foregroundStyle(Paper.ink4) }
                                Spacer()
                                Button("Remove") { model.onRemoveWord(w.original) }.buttonStyle(.plain).font(.system(size: 11.5)).foregroundStyle(Paper.ink3)
                            }
                            .padding(.vertical, 9)
                            Rectangle().fill(Paper.hairline).frame(height: 1)
                        }
                    }
                    .padding(.horizontal, 22).padding(.bottom, 20)
                }
            }
        }
    }
}
