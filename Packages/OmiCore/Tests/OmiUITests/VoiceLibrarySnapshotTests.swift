import AppKit
import SwiftUI
import Testing
@testable import OmiUI

/// Renders Settings → Voice with a filled voice library to a PNG for eyeballing (OMI_UI_SNAPSHOT=<path>).
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["OMI_UI_SNAPSHOT"] != nil))
struct VoiceLibrarySnapshotTests {
    @Test func renderVoicePage() throws {
        _ = NSApplication.shared
        let m = SettingsModel()
        m.page = .voice
        m.voiceEnglish = "kokoro:af_heart"
        m.englishVoices = [VoiceChoice(id: "kokoro:af_heart", name: "Heart", detail: "Natural · Kokoro 82M")]
        m.activeVoiceEngine = "supertonic"
        m.activeVoiceName = "F1"
        func row(_ id: String, _ pack: String, _ name: String, _ model: String, _ badge: String?, _ pros: String, _ cons: String,
                 _ size: String, _ lic: String, _ attr: String?, _ state: VoiceLibraryRow.State, _ active: Bool = false) -> VoiceLibraryRow {
            VoiceLibraryRow(id: id, packID: pack, name: name, model: model, badge: badge, pros: pros, cons: cons, size: size,
                            licence: lic, attribution: attr, state: state, isActive: active)
        }
        m.voiceLibrary = [
            row("kokoro:af_heart", "kokoro-82m", "Heart", "Kokoro 82M", "Most natural", "Warm and very natural; reads names and times well",
                "About 0.4 s before it starts; about 1 GB of memory", "97 MB", "Apache-2.0", nil, .ready, true),
            row("pocket:alba", "pocket-tts", "Alba", "Pocket TTS", "Most expressive", "Lively and natural; starts in about 0.2 s",
                "Largest download; about 0.8 GB of memory", "370 MB", "CC-BY-4.0", "Pocket TTS by Kyutai (CC BY 4.0), Core ML port by FluidInference", .downloading(0.42)),
            row("phonon:Juniper", "phonon-31m-en", "Juniper", "Phonon 31M", "Fastest", "Speaks almost instantly; light on memory",
                "A little flatter than Heart or Alba", "", "Apache-2.0", nil, .builtIn),
            row("kokoro:af_bella", "kokoro-82m", "Bella", "Kokoro 82M", nil, "Bright and friendly; same download as Heart",
                "About 0.4 s before it starts; about 1 GB of memory", "97 MB", "Apache-2.0", nil, .ready),
            row("supertonic:F1", "supertonic-3", "F1", "Supertonic 3", "Crisp", "Fast, clear and light; adjustable quality",
                "Less natural than the others", "169 MB", "OpenRAIL-M", nil, .notDownloaded),
        ]
        let host = NSHostingView(rootView: SettingsView(model: m).frame(width: 1000, height: 1500))
        host.frame = NSRect(x: 0, y: 0, width: 1000, height: 1500)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: ProcessInfo.processInfo.environment["OMI_UI_SNAPSHOT"]!))
    }
}
