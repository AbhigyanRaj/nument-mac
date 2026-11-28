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

/// Meeting notes in progress: the dictation capsule's twin, docked at the bottom centre. Live bars, the latest
/// transcribed words (fading in from the left), the elapsed time, open and stop. Click anywhere to open the meeting.
@MainActor
final class MeetingPillController {
    let model = MeetingPillModel()
    private let panel: NSPanel
    private let host: NSHostingView<MeetingPillView>
    private var lineObserver: Task<Void, Never>?

    init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        host = NSHostingView(rootView: MeetingPillView(model: model))
        host.sizingOptions = [.intrinsicContentSize]
        panel.contentView = host
    }

    #if DEBUG
    static func renderWindowPreview(to url: URL) {
        let app = NumentAppModel()
        app.meetings = [MeetingRow(id: "1", title: "Zoom", subtitle: "", isLive: true),
                        MeetingRow(id: "2", title: "Weekly sync", subtitle: "Today at 11:00 AM · 32 min · Google Meet")]
        app.selectedMeetingID = "1"
        app.isRecording = true
        app.detail = MeetingDetail(id: "1", title: "Zoom", subtitle: "Today at 12:10 AM · Zoom", isLive: true, isWriting: false,
                                   summary: [], decisions: [], yourTasks: [], othersTasks: [], openQuestions: [],
                                   transcript: [TranscriptLine(id: 0, time: "0:06", speaker: "You", text: "Okay, so the plan is we launch on Monday."),
                                                TranscriptLine(id: 1, time: "0:11", speaker: "Others", text: "Priya will own the pricing page.")])
        let m = SettingsModel()
        m.app = app
        m.page = .meetings
        let r = ImageRenderer(content: SettingsView(model: m).frame(width: 1100, height: 680))
        r.scale = 1.5
        if let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) { try? png.write(to: url) }
    }

    static func renderPreview(to url: URL) {
        let m = MeetingPillModel()
        m.title = "Zoom"; m.startedAt = Date().addingTimeInterval(-754)
        let views: [AnyView] = [
            AnyView(MeetingPillView(model: m)),
            AnyView(MeetingPillView(model: { let x = MeetingPillModel(); x.title = "Zoom"; x.startedAt = m.startedAt
                x.lastLine = "So the plan is we launch on Monday, and Priya owns the pricing page"; return x }())),
        ]
        let stack = VStack(spacing: 18) { ForEach(0..<views.count, id: \.self) { views[$0] } }
            .padding(30).background(Color(hex: 0x6B2A2A))
        let r = ImageRenderer(content: stack)
        r.scale = 2
        if let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) { try? png.write(to: url) }
    }
    #endif

    func show(title: String, startedAt: Date) {
        let wasVisible = panel.isVisible
        model.title = title
        model.startedAt = startedAt
        if !wasVisible { model.lastLine = "" }
        place()
        guard !wasVisible else { return }
        // Fade and rise in, like the capsule.
        panel.alphaValue = 0
        var f = panel.frame
        f.origin.y -= 8
        panel.setFrame(f, display: false)
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
            panel.animator().alphaValue = 1
            var to = panel.frame
            to.origin.y += 8
            panel.animator().setFrame(to, display: true)
        }
    }

    func update(lastLine: String) {
        guard lastLine != model.lastLine else { return }
        model.lastLine = lastLine
        relayout()
    }

    func hide() {
        guard panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            panel.animator().alphaValue = 0
        }, completionHandler: { [panel] in
            MainActor.assumeIsolated { panel.orderOut(nil); panel.alphaValue = 1 }
        })
    }

    private func place() {
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let vf = screen?.visibleFrame ?? .zero
        panel.setFrame(NSRect(x: vf.midX - size.width / 2, y: vf.minY + 28, width: size.width, height: size.height), display: true)
        panel.invalidateShadow()
    }

    /// Keeps it centred while the width follows the words.
    private func relayout() {
        guard panel.isVisible else { return }
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        var f = panel.frame
        guard abs(f.width - size.width) > 0.5 else { return }
        f.origin.x = f.midX - size.width / 2
        f.size = size
        panel.setFrame(f, display: true)
        panel.invalidateShadow()
    }
}

struct MeetingPillView: View {
    @Bindable var model: MeetingPillModel

    var body: some View {
        HStack(spacing: 10) {
            LiveBars().frame(width: 26, height: 22)
            content.frame(minWidth: 150, maxWidth: 380, alignment: .leading)
            trailing
        }
        .padding(.leading, 12).padding(.trailing, 7)
        .frame(height: 40)
        .background(Color(hex: 0x141416).opacity(0.96), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.09)))
        .clipShape(Capsule())
        .contentShape(Capsule())
        .onTapGesture { model.onOpen() }
        .fixedSize()
        .animation(.easeOut(duration: 0.12), value: model.lastLine)
    }

    @ViewBuilder private var content: some View {
        if model.lastLine.isEmpty {
            Text("Taking notes · \(model.title)").font(OmiTheme.body(13)).foregroundStyle(.white.opacity(0.55)).lineLimit(1)
        } else {
            // Latest words, fading out on the left as the line grows (same as dictation).
            Text(String(model.lastLine.suffix(70)))
                .font(OmiTheme.body(13)).foregroundStyle(.white.opacity(0.9))
                .lineLimit(1).truncationMode(.head)
                .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.14)],
                                     startPoint: .leading, endPoint: .trailing))
                .id(model.lastLine)
                .transition(.opacity)
        }
    }

    private var trailing: some View {
        HStack(spacing: 6) {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                Text(Self.elapsed(from: model.startedAt, to: ctx.date))
                    .font(OmiTheme.body(11).monospacedDigit()).foregroundStyle(.white.opacity(0.5))
            }
            Button(action: model.onOpen) {
                Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 9, weight: .bold)).foregroundStyle(.white.opacity(0.75))
                    .frame(width: 20, height: 20).background(.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 5))
            }.buttonStyle(.plain).help("Open the live transcript").accessibilityLabel("Open meeting")
            Button(action: model.onStop) {
                Image(systemName: "stop.fill").font(.system(size: 8, weight: .bold)).foregroundStyle(.white.opacity(0.6))
                    .frame(width: 20, height: 20).background(.white.opacity(0.07), in: Circle())
            }.buttonStyle(.plain).help("Stop notes").accessibilityLabel("Stop notes")
        }
    }

    static func elapsed(from start: Date, to now: Date) -> String {
        let s = max(0, Int(now.timeIntervalSince(start)))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// The capsule's five accent bars, breathing gently while notes are on (meeting audio levels aren't metered here).
private struct LiveBars: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2.5) {
                ForEach(0..<5, id: \.self) { i in
                    let base: [Double] = [0.45, 0.8, 1, 0.7, 0.4]
                    let wave = 0.35 + 0.65 * (0.5 + 0.5 * sin(t * 3.1 + Double(i) * 0.9))
                    Capsule().fill(OmiTheme.accent.opacity(0.95))
                        .frame(width: 3, height: max(3, 18 * base[i] * wave))
                }
            }
        }
    }
}
