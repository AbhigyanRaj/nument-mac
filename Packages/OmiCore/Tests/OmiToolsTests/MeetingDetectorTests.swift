import Foundation
import Testing

@testable import OmiTools

@Suite struct MeetingDetectorTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func identifiesCallApps() {
        #expect(MeetingApps.identify(bundleID: "us.zoom.xos")?.platform == "zoom")
        #expect(MeetingApps.identify(bundleID: "com.google.Chrome.helper")?.isBrowser == true)
        #expect(MeetingApps.identify(bundleID: "com.microsoft.teams2")?.name == "Microsoft Teams")
        #expect(MeetingApps.identify(bundleID: "com.apple.WebKit.GPU")?.name == "Safari")
        #expect(MeetingApps.identify(bundleID: "com.spotify.client") == nil)
        #expect(MeetingApps.callService(inWindowTitle: "Meet - abc-defg-hij") == "Google Meet")
        #expect(MeetingApps.callService(inWindowTitle: "Inbox - Gmail") == nil)
    }

    @Test func startsAfterTenSecondsAndEndsAfterTwentyQuiet() {
        let zoom = MeetingApps.identify(bundleID: "us.zoom.xos")!
        var d = MeetingDetectorState()
        #expect(d.update(active: [zoom], now: t0) == nil)
        #expect(d.update(active: [zoom], now: t0 + 5) == nil)
        #expect(d.update(active: [zoom], now: t0 + 10) == .started(zoom))
        #expect(d.update(active: [zoom], now: t0 + 60) == nil)
        // Muted for a bit: the mic stays held by Zoom, but even a short gap doesn't end the call.
        #expect(d.update(active: [], now: t0 + 70) == nil)
        #expect(d.update(active: [zoom], now: t0 + 75) == nil)
        #expect(d.update(active: [], now: t0 + 80) == nil)
        #expect(d.update(active: [], now: t0 + 96) == .ended(zoom))
    }

    @Test func briefMicUseIsNotACall() {
        let zoom = MeetingApps.identify(bundleID: "us.zoom.xos")!
        var d = MeetingDetectorState()
        _ = d.update(active: [zoom], now: t0)
        #expect(d.update(active: [], now: t0 + 4) == nil)
        #expect(d.update(active: [zoom], now: t0 + 6) == nil)   // timer restarted
        #expect(d.update(active: [zoom], now: t0 + 15) == nil)
        #expect(d.update(active: [zoom], now: t0 + 16) == .started(zoom))
    }
}
