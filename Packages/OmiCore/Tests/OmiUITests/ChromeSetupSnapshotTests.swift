import AppKit
import SwiftUI
import Testing
@testable import OmiUI

/// Renders Settings → Chrome and the onboarding Chrome step to PNGs for eyeballing
/// (OMI_UI_SNAPSHOT_CHROME=<folder>).
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["OMI_UI_SNAPSHOT_CHROME"] != nil))
struct ChromeSetupSnapshotTests {
    static func rows() -> [ChromeProfileRow] {
        [
            ChromeProfileRow(id: "Default", name: "Abhigyan", email: "abhigyan@gmail.com", connected: true),
            ChromeProfileRow(id: "Profile 1", name: "iiitd.ac.in", email: "abhigyan@iiitd.ac.in", connected: false),
            ChromeProfileRow(id: "Profile 2", name: "Work", email: "", connected: false),
        ]
    }

    func render<V: View>(_ view: V, size: NSSize, to name: String) throws {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["OMI_UI_SNAPSHOT_CHROME"]!)
        try png.write(to: dir.appendingPathComponent(name))
    }

    @Test func settingsPage() throws {
        let m = SettingsModel()
        m.page = .chrome
        m.chrome.profiles = Self.rows()
        m.chrome.settingUp = "Profile 1"
        try render(SettingsView(model: m), size: NSSize(width: 1000, height: 760), to: "settings-chrome.png")
    }

    @Test func onboardingStep() throws {
        let m = OnboardingModel()
        m.step = .chrome
        m.chrome.profiles = Self.rows()
        m.chrome.settingUp = "Profile 1"
        try render(OnboardingView(model: m), size: NSSize(width: 900, height: 600), to: "onboarding-chrome.png")
    }
}
