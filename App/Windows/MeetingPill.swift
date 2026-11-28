import AppKit
import OmiUI
import SwiftUI

@MainActor
@Observable
final class MeetingPillModel {
    var title = "Meeting"
    var startedAt = Date()
    var lastLine = ""
    var onOpen: () -> Void = {}
    var onStop: () -> Void = {}
}

/// A small pill under the menu bar while meeting notes are on: red dot, timer, the latest line. Click to open the
/// meeting in Nument; the square stops notes.
@MainActor
final class MeetingPillController {
    let model = MeetingPillModel()
    private var panel: NSPanel?

    func show(title: String, startedAt: Date) {
        model.title = title
        model.startedAt = startedAt
        model.lastLine = ""
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 44), styleMask: [.nonactivatingPanel, .borderless],
                            backing: .buffered, defer: false)
            p.isFloatingPanel = true
            p.level = .statusBar
            p.backgroundColor = .clear
            p.isOpaque = false
            p.hasShadow = true
            p.hidesOnDeactivate = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            p.contentView = NSHostingView(rootView: MeetingPillView(model: model))
            panel = p
        }
        position()
        panel?.orderFrontRegardless()
    }

    func update(lastLine: String) { model.lastLine = lastLine }

    func hide() { panel?.orderOut(nil) }

    private func position() {
        guard let panel, let screen = NSScreen.main else { return }
        let f = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: f.midX - panel.frame.width / 2, y: f.maxY - panel.frame.height - 8))
    }
}

struct MeetingPillView: View {
    @Bindable var model: MeetingPillModel
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(Color(hex: 0xFF3B30)).frame(width: 8, height: 8).opacity(pulse ? 1 : 0.35)
                .onAppear { withAnimation(.easeInOut(duration: 0.9).repeatForever()) { pulse = true } }
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                Text("Notes · " + Self.elapsed(from: model.startedAt, to: ctx.date))
                    .font(.system(size: 12, weight: .semibold).monospacedDigit()).foregroundStyle(Paper.nightInk)
            }
            Text(model.lastLine.isEmpty ? model.title : model.lastLine)
                .font(.system(size: 12)).foregroundStyle(Paper.nightInk2).lineLimit(1).truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button { model.onStop() } label: {
                Image(systemName: "stop.fill").font(.system(size: 10)).foregroundStyle(Paper.nightInk)
                    .frame(width: 24, height: 24).background(Paper.nightLayer, in: Circle())
            }
            .buttonStyle(.plain)
            .help("Stop notes")
        }
        .padding(.horizontal, 14)
        .frame(width: 360, height: 44)
        .background(Paper.night, in: Capsule())
        .overlay(Capsule().strokeBorder(Paper.nightLine))
        .contentShape(Capsule())
        .onTapGesture { model.onOpen() }
    }

    static func elapsed(from start: Date, to now: Date) -> String {
        let s = max(0, Int(now.timeIntervalSince(start)))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
}
