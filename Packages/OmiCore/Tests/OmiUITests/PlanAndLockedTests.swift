import AppKit
import CoreText
import Foundation
import OmiFoundation
import SwiftUI
import Testing
@testable import OmiUI

// MARK: - Copy and state (always run)

@MainActor
struct LockedCopyTests {
    func feature(_ key: String) -> Entitlements.Feature { FeatureCatalog.all.first { $0.key == key }! }

    @Test func titlesReadNaturally() {
        #expect(LockedCopy.title(feature("web_answers")) == "Live web answers are Premium")
        #expect(LockedCopy.title(feature("whatsapp")) == "WhatsApp is Premium")
        #expect(LockedCopy.title(feature("background_jobs")) == "Background jobs are Premium")
        #expect(LockedCopy.title(feature("thinking_model")) == "Thinking model is Premium")
    }

    @Test func reasonNamesTheCost() {
        #expect(LockedCopy.reason(feature("web_answers"))
                == "Nument is independent and bootstrapped. Every web answer costs us real money, so it lives in Premium.")
        #expect(LockedCopy.reason(feature("whatsapp")).contains("WhatsApp runs on paid AI for every message it reads"))
    }

    @Test func everyPremiumFeatureHasItsOwnReasonAndNoun() {
        for f in FeatureCatalog.all where f.tier == .premium {
            #expect(LockedCopy.reasons[f.key] != nil, "no reason for \(f.key)")
            #expect(LockedCopy.nouns[f.key] != nil, "no recap noun for \(f.key)")
        }
    }

    @Test func spokenLineIsOneCalmSentence() {
        #expect(LockedCopy.spokenLine(for: feature("web_answers"))
                == "Live web answers are part of Premium. I\u{2019}ve put the details on your screen.")
    }

    @Test func recapLineBiggestFirst() {
        let line = LockedCopy.recapLine(["background_jobs": 2, "whatsapp": 14, "web_answers": 9, "files_read": 0])
        #expect(line == "Your Premium week: 14 WhatsApp messages, 9 web answers, 2 long jobs")
        #expect(LockedCopy.recapLine(["whatsapp": 1]) == "Your Premium week: 1 WhatsApp message")
    }

    @Test func noDashesOrEmojiInCopy() {
        var all: [String] = Array(LockedCopy.reasons.values) + LockedCopy.titles.values
        all += LockedCopy.nouns.values.flatMap { [$0.0, $0.1] }
        for f in FeatureCatalog.all { all += [LockedCopy.title(f), LockedCopy.reason(f), LockedCopy.spokenLine(for: f)] }
        for s in all {
            #expect(!s.contains("\u{2014}") && !s.contains("\u{2013}"), "dash in \(s)")
            #expect(!s.unicodeScalars.contains { $0.properties.isEmojiPresentation }, "emoji in \(s)")
        }
    }

    @Test func rupeesUseIndianGrouping() {
        #expect(Rupees.string(1_999) == "\u{20B9}1,999")
        #expect(Rupees.string(100_000) == "\u{20B9}1,00,000")
        #expect(Rupees.string(0.42, decimals: true) == "\u{20B9}0.42")
        #expect(Rupees.string(5, decimals: true) == "\u{20B9}5")
    }
}

@MainActor
struct LockedPanelModelTests {
    @Test func showLockedThenRequestFlipsToRequestedAndCallsBack() {
        let m = PanelModel()
        var asked: [String] = []
        m.onRequestPremium = { asked.append($0) }
        let web = FeatureCatalog.all.first { $0.key == "web_answers" }!
        m.showLocked(feature: web, state: .offer, prices: .init(), studentEligible: true)
        guard case .locked(let info) = m.state else { Issue.record("not locked"); return }
        #expect(info.state == .offer && info.studentEligible)
        m.requestLocked()
        guard case .locked(let after) = m.state else { Issue.record("not locked"); return }
        #expect(after.state == .requested)
        #expect(asked == ["web_answers"])
    }

    @Test func compactChipOpensTheFullCard() {
        let m = PanelModel()
        m.showLocked(feature: FeatureCatalog.all.first { $0.key == "whatsapp" }!, state: .compact)
        m.expandLocked()
        guard case .locked(let info) = m.state else { Issue.record("not locked"); return }
        #expect(info.state == .offer)
    }
}

@MainActor
struct PlanModelTests {
    @Test func adminPreviewChangesWhatIsShownButNotTheRealPlan() {
        let m = PlanModel()
        m.entitlements = .everything
        var seen: [Entitlements.Plan?] = []
        m.onSeeAs = { seen.append($0) }
        m.setSeeAs(.free)
        #expect(m.shown.plan == .free)
        #expect(!m.shown.allows("web_answers") && m.shown.allows("dictation"))
        #expect(m.shown.isAdmin)                       // the switch stays visible
        #expect(m.entitlements.plan == .admin)
        m.setSeeAs(.student)
        #expect(m.shown.allows("web_answers") && m.shown.daysLeft() == 7)
        m.setSeeAs(.admin)
        #expect(m.seeAs == nil && m.shown.plan == .admin)
        #expect(seen == [.free, .student, nil])
    }

    @Test func nonAdminsCannotPreview() {
        let m = PlanModel()
        m.seeAs = .premium
        #expect(m.shown.plan == .free)
    }

    @Test func requestAndWantAreOptimisticUntilTheServerAgrees() {
        let m = PlanModel()
        var requested: [String] = [], wanted: [String] = []
        m.onRequestPremium = { requested.append($0) }
        m.onWant = { wanted.append($0) }
        m.request()
        #expect(m.requestPending && requested == ["plan"])
        m.want("multi_cursor"); m.want("multi_cursor")
        #expect(m.wants("multi_cursor") && wanted == ["multi_cursor"])
        var e = Entitlements.free
        e.request = .init(status: .declined, feature: "plan", plan: .premium, createdAt: Date())
        e.interests = ["multi_cursor"]
        m.entitlements = e
        #expect(!m.requestPending)
        #expect(m.wants("multi_cursor") && m.wantedNow.isEmpty)
    }

    @Test func everyComingSoonFeatureHasATeaser() {
        for f in FeatureCatalog.all where f.tier == .soon {
            #expect(TeaserScenes.ids.contains(f.teaser ?? ""), "no teaser for \(f.key)")
            #expect((4.0...6.0).contains(TeaserScenes.period(f.teaser ?? "")))
        }
    }
}

// MARK: - Snapshots (OMI_UI_SNAPSHOT_PLAN=<folder>)

/// Renders Settings → Plan (free, admin), the locked card states and teaser frames to PNGs for eyeballing.
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["OMI_UI_SNAPSHOT_PLAN"] != nil))
struct PlanSnapshotTests {
    var dir: URL { URL(fileURLWithPath: ProcessInfo.processInfo.environment["OMI_UI_SNAPSHOT_PLAN"]!) }

    init() {
        setenv("OMI_GLASS_STYLE", "opaque", 1)
        // The app's fonts, so the shots match the real look.
        let fonts = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../App/Resources/Fonts").standardized
        for f in (try? FileManager.default.contentsOfDirectory(at: fonts, includingPropertiesForKeys: nil)) ?? [] {
            CTFontManagerRegisterFontsForURL(f as CFURL, .process, nil)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    /// ImageRenderer (pure SwiftUI views: cards, canvases).
    func render<V: View>(_ view: V, _ name: String, dark: Bool = false) throws {
        let r = ImageRenderer(content: view.environment(\.colorScheme, dark ? .dark : .light))
        r.scale = 2
        let image = try #require(r.nsImage)
        let rep = try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        try #require(rep.representation(using: .png, properties: [:])).write(to: dir.appendingPathComponent(name))
    }

    /// A hosting view in a window (Settings pages: the segmented control and toggles are AppKit-backed, which
    /// ImageRenderer can't draw).
    func host<V: View>(_ view: V, size: NSSize, _ name: String) throws {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try #require(rep.representation(using: .png, properties: [:])).write(to: dir.appendingPathComponent(name))
    }

    func settings(_ e: Entitlements, today: PlanUsage?, month: PlanUsage?) -> SettingsModel {
        let m = SettingsModel()
        m.page = .plan
        m.plan.entitlements = e
        m.plan.today = today
        m.plan.month = month
        return m
    }

    @Test func planPages() throws {
        var free = Entitlements.free
        free.premiumTries = 6
        free.studentEligible = true
        free.interests = ["multi_cursor"]
        try host(SettingsView(model: settings(free, today: PlanUsage(used: 1.2, cap: 5, note: "Resets at midnight"),
                                              month: PlanUsage(used: 14.5, cap: 60))),
                 size: NSSize(width: 1000, height: 1400), "plan-free.png")
        var admin = Entitlements.everything
        admin.foundingNumber = 1
        try host(SettingsView(model: settings(admin, today: PlanUsage(used: 3.4, cap: nil), month: PlanUsage(used: 61.25, cap: nil))),
                 size: NSSize(width: 1000, height: 1400), "plan-admin.png")
        let student = settings(admin, today: PlanUsage(used: 2.1, cap: 8), month: PlanUsage(used: 20, cap: 80))
        student.plan.seeAs = .student
        try host(SettingsView(model: student), size: NSSize(width: 1000, height: 1400), "plan-student.png")
        var asked = Entitlements.free
        asked.request = .init(status: .pending, feature: "whatsapp", plan: .premium, createdAt: Date())
        try host(SettingsView(model: settings(asked, today: PlanUsage(used: 0.4, cap: 5), month: PlanUsage(used: 3, cap: 60))),
                 size: NSSize(width: 1000, height: 1400), "plan-requested.png")
    }

    @Test func setupTour() throws {
        for page in 0..<TourCopy.pages {
            let m = OnboardingModel()
            m.name = "Abhigyan"
            m.step = .tour
            m.tourPage = page
            m.tourPosterTime = TeaserScenes.poster(TourCopy.ids[page])
            try host(OnboardingView(model: m, passive: true), size: NSSize(width: OnboardingView.size.width, height: OnboardingView.size.height),
                     "setup-tour-\(page + 1).png")
        }
    }

    @Test func setupVoicesPreparing() throws {
        for preparing in [true, false] {
            let m = OnboardingModel()
            m.name = "Abhigyan"
            m.step = .language
            m.voices = [.init(id: "phonon:Juniper", name: "Juniper", detail: "Warm, natural"),
                        .init(id: "phonon:Harper", name: "Harper", detail: "Bright, friendly"),
                        .init(id: "phonon:Miles", name: "Miles", detail: "Calm, lower")]
            m.chosenVoice = "phonon:Juniper"
            m.voicesPreparing = preparing
            try host(OnboardingView(model: m, passive: true), size: OnboardingView.size, "setup-voices-\(preparing ? "preparing" : "ready").png")
        }
    }

    @Test func lockedCardStates() throws {
        let web = FeatureCatalog.all.first { $0.key == "web_answers" }!
        let wa = FeatureCatalog.all.first { $0.key == "whatsapp" }!
        let states: [(String, Entitlements.Feature, LockedState)] = [
            ("offer", web, .offer), ("requested", web, .requested), ("approved", wa, .approved(days: 7)),
            ("expired", wa, .expired(recap: ["whatsapp": 14, "web_answers": 9, "background_jobs": 2])), ("compact", wa, .compact),
        ]
        for dark in [false, true] {
            for (name, f, state) in states {
                let info = LockedInfo(feature: f, state: state, studentEligible: true)
                let card = Group {
                    if state == .compact {
                        LockedChip(info: info, onOpen: {}).paperLayer(Capsule())
                    } else {
                        LockedFeatureCard(info: info, animated: false, onRequest: {}, onSeePremium: {})
                            .paperLayer(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .frame(width: PanelView.width)
                    }
                }
                let view = card.padding(24).background(dark ? Color(hex: 0x2B2D3A) : Color(hex: 0xDCE3EE))
                    .foregroundStyle(dark ? Paper.nightInk : Color(hex: 0x1F1F1F), dark ? Paper.nightInk2 : Color(hex: 0x6B6B6B),
                                     dark ? Paper.nightInk2.opacity(0.75) : Color(hex: 0x6B6B6B).opacity(0.75))
                try render(view, "locked-\(name)\(dark ? "-dark" : "").png", dark: dark)
            }
        }
    }

    @Test func teaserFrames() throws {
        try render(TeaserFrame(id: "multi_cursor", t: TeaserScenes.poster("multi_cursor")).frame(width: 400, height: 220),
                   "teaser-multi_cursor.png")
        try render(TeaserFrame(id: "autopilot", t: 1.5).frame(width: 400, height: 220), "teaser-autopilot-night.png")
        try render(TeaserFrame(id: "autopilot", t: TeaserScenes.poster("autopilot")).frame(width: 400, height: 220),
                   "teaser-autopilot.png")
        try render(ComingSoonSheet(feature: FeatureCatalog.all.first { $0.key == "promise_tracker" }!, wanted: false,
                                   onWant: {}, onClose: {}, playing: false).padding(30).background(Color(hex: 0xEDEDF0)),
                   "sheet-promise_tracker.png")
    }
}
