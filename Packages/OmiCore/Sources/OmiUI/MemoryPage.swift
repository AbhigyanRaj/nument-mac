import SwiftUI

// Settings → Memory: what Omi knows (people, projects, preferences, promises), with search, edit, pin and forget.

public struct MemoryLoopRow: Identifiable, Sendable, Equatable {
    public let id: Int64
    public var text: String, detail: String
    public init(id: Int64, text: String, detail: String = "") { self.id = id; self.text = text; self.detail = detail }
}

struct MemoryPage: View {
    @Bindable var x: SettingsExtras
    @State private var query = ""
    @State private var editing: Int64?
    @State private var draft = ""

    /// Groups in reading order; anything else follows alphabetically.
    static let order = ["People", "Projects", "Preferences", "About you", "Plans and routines", "Noted", "Other"]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            TextField("Search what Omi knows…", text: $query).textFieldStyle(.plain).font(OmiType.body(14.5))
                .padding(.horizontal, 14).frame(height: 38).background(OmiColor.fill, in: Capsule())
            let loops = x.loops.filter { query.isEmpty || $0.text.localizedCaseInsensitiveContains(query) }
            if !loops.isEmpty {
                SettingsCard {
                    header("Promises and open loops", count: loops.count)
                    ForEach(loops) { l in
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "circle.dashed").foregroundStyle(Color.accentColor).padding(.top, 2)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(l.text).font(OmiType.body(14.5)).foregroundStyle(OmiColor.primary)
                                if !l.detail.isEmpty { Text(l.detail).font(OmiType.meta()).foregroundStyle(OmiColor.tertiary) }
                            }
                            Spacer()
                            Button { x.onCloseLoop(l.id) } label: { Image(systemName: "checkmark.circle") }.buttonStyle(.plain)
                                .foregroundStyle(OmiColor.tertiary).help("Mark done")
                        }
                        .padding(.vertical, 8)
                        .overlay(alignment: .bottom) { Rectangle().fill(OmiColor.separator.opacity(0.7)).frame(height: 0.5) }
                    }
                }
            }
            let shown = x.facts.filter { query.isEmpty || $0.text.localizedCaseInsensitiveContains(query) || $0.category.localizedCaseInsensitiveContains(query) }
            let groups = Dictionary(grouping: shown, by: \.category).sorted { a, b in
                let ia = Self.order.firstIndex(of: a.key) ?? Self.order.count, ib = Self.order.firstIndex(of: b.key) ?? Self.order.count
                return ia == ib ? a.key < b.key : ia < ib
            }
            if groups.isEmpty && loops.isEmpty {
                SettingsCard {
                    Text(query.isEmpty ? "Nothing yet. Omi learns as you talk, or say “remember that…”." : "Nothing matches “\(query)”.")
                        .font(OmiType.body()).foregroundStyle(OmiColor.secondary).padding(.vertical, 14)
                }
            }
            ForEach(groups, id: \.key) { cat, rows in
                SettingsCard {
                    header(cat, count: rows.count)
                    ForEach(rows.sorted { ($0.pinned ? 0 : 1, -$0.id) < ($1.pinned ? 0 : 1, -$1.id) }) { f in factRow(f) }
                }
            }
            if !x.nicknames.isEmpty {
                SettingsCard {
                    header("Names Omi knows", count: x.nicknames.count)
                    ForEach(x.nicknames, id: \.0) { n in
                        HStack { Text("“\(n.0)”").font(OmiType.body()); Image(systemName: "arrow.right").foregroundStyle(OmiColor.tertiary); Text(n.1).font(OmiType.body()) }.padding(.vertical, 6)
                    }
                }
            }
        }
    }

    private func header(_ title: String, count: Int) -> some View {
        HStack {
            Text(title).font(OmiType.label(13)).foregroundStyle(OmiColor.secondary)
            Spacer()
            Text("\(count)").font(OmiType.meta()).foregroundStyle(OmiColor.tertiary)
        }
        .padding(.top, 12)
    }

    @ViewBuilder private func factRow(_ f: MemoryFactRow) -> some View {
        HStack(alignment: .top, spacing: 10) {
            if editing == f.id {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("", text: $draft, axis: .vertical).textFieldStyle(.plain).font(OmiType.body(14.5))
                        .padding(8).background(OmiColor.fill, in: RoundedRectangle(cornerRadius: 8))
                        .onSubmit { save(f) }
                    HStack(spacing: 8) {
                        Button("Save") { save(f) }.buttonStyle(SoftButtonStyle())
                            .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Button("Cancel") { editing = nil }.buttonStyle(.plain).foregroundStyle(OmiColor.secondary)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text(f.text).font(OmiType.body(14.5)).foregroundStyle(OmiColor.primary)
                    Text(f.tentative ? "\(f.source) · not sure yet" : f.source).font(OmiType.meta()).foregroundStyle(OmiColor.tertiary)
                }
                Spacer()
                Button { draft = f.text; editing = f.id } label: { Image(systemName: "pencil") }.buttonStyle(.plain)
                    .foregroundStyle(OmiColor.tertiary).help("Edit")
                Button { x.onPin(f.id, !f.pinned) } label: { Image(systemName: f.pinned ? "pin.fill" : "pin") }.buttonStyle(.plain)
                    .foregroundStyle(f.pinned ? Color.accentColor : OmiColor.tertiary).help(f.pinned ? "Unpin" : "Always keep in mind")
                Button { x.onForget(f.id) } label: { Image(systemName: "trash") }.buttonStyle(.plain).foregroundStyle(OmiColor.tertiary).help("Forget")
            }
        }
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) { Rectangle().fill(OmiColor.separator.opacity(0.7)).frame(height: 0.5) }
    }

    private func save(_ f: MemoryFactRow) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if text != f.text {
            if let i = x.facts.firstIndex(where: { $0.id == f.id }) { x.facts[i].text = text }   // shows right away
            x.onEditFact(f.id, text)
        }
        editing = nil
    }
}
