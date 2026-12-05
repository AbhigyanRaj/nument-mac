import CoreGraphics
import Foundation
import Testing

@testable import OmiComputer

@Suite struct CursorEasingTests {
    @Test func cubicEndpointsAndSymmetry() {
        #expect(CursorEasing.cubicInOut(0) == 0)
        #expect(CursorEasing.cubicInOut(1) == 1)
        #expect(abs(CursorEasing.cubicInOut(0.5) - 0.5) < 1e-12)
        #expect(CursorEasing.cubicInOut(-1) == 0)
        #expect(CursorEasing.cubicInOut(2) == 1)
        for t in stride(from: 0.0, through: 1.0, by: 0.05) {
            #expect(abs(CursorEasing.cubicInOut(t) + CursorEasing.cubicInOut(1 - t) - 1) < 1e-9)
        }
    }

    @Test func cubicIsMonotonic() {
        var last = -1.0
        for i in 0...100 {
            let v = CursorEasing.cubicInOut(Double(i) / 100)
            #expect(v >= last)
            last = v
        }
    }

    @Test func criticallyDampedNeverOvershootsFromRest() {
        var y = 100.0, v = 0.0
        for _ in 0..<200 {
            (y, v) = CursorEasing.criticallyDamped(y: y, v: v, omega: 30, t: 1.0 / 120)
            #expect(y >= 0)
        }
        #expect(y < 0.01)
    }

    @Test func stepSizeDoesNotChangeTheCurve() {
        // Exact solution: one 0.1 s step equals ten 0.01 s steps.
        let one = CursorEasing.criticallyDamped(y: 50, v: 0, omega: 30, t: 0.1)
        var y = 50.0, v = 0.0
        for _ in 0..<10 { (y, v) = CursorEasing.criticallyDamped(y: y, v: v, omega: 30, t: 0.01) }
        #expect(abs(one.y - y) < 1e-9)
        #expect(abs(one.v - v) < 1e-9)
    }

    @Test func settleTimeMatchesTheSpring() {
        let t = CursorEasing.settleTime(omega: 30)
        #expect(t > 0.2 && t < 0.25)   // ~0.22 s: fast but visibly a glide
        let r = CursorEasing.criticallyDamped(y: 1, v: 0, omega: 30, t: t)
        #expect(abs(r.y - 0.01) < 1e-6)
    }
}

@Suite struct CursorSpringTests {
    @Test func glidesAndSettlesAt120Hz() {
        var s = CursorSpring(at: .zero)
        s.target = CGPoint(x: 800, y: -300)
        var frames = 0
        while !s.isSettled, frames < 240 {
            s.step(1.0 / 120)
            frames += 1
        }
        #expect(s.isSettled)
        #expect(s.position == s.target)
        #expect(frames < 60)   // under half a second
    }

    @Test func retargetKeepsMomentumWithoutJumping() {
        var s = CursorSpring(at: .zero)
        s.target = CGPoint(x: 400, y: 0)
        for _ in 0..<6 { s.step(1.0 / 120) }
        let before = s.position
        s.target = CGPoint(x: 0, y: 400)
        s.step(1.0 / 120)
        #expect(hypot(s.position.x - before.x, s.position.y - before.y) < 60)
        #expect(s.velocity.dx > 0)   // still carrying the earlier motion
    }

    @Test func longStallIsClamped() {
        var s = CursorSpring(at: .zero)
        s.target = CGPoint(x: 1000, y: 0)
        s.step(5)   // a 5 s hitch advances at most 1/20 s
        #expect(s.position.x < 1000)
        #expect(s.position.x > 0)
    }
}

@Suite struct CursorRegistryTests {
    @Test func mainAliases() {
        #expect(CursorRegistry.normalize("omi") == "main")
        #expect(CursorRegistry.normalize("") == "main")
        #expect(CursorRegistry.normalize("main") == "main")
        #expect(CursorRegistry.normalize("task-1") == "task-1")
    }

    @Test func createMoveRemove() {
        var r = CursorRegistry()
        let main = r.create("omi")
        #expect(main.id == "main")
        #expect(main.colorIndex == 0)
        #expect(main.label == "Omi")
        let mail = r.create("mail", label: "Mail")
        #expect(mail.colorIndex == 1)
        let moved = r.move("mail", to: CGPoint(x: 10, y: 20))
        #expect(moved.lastPoint == CGPoint(x: 10, y: 20))
        #expect(moved.label == "Mail")
        #expect(moved.colorIndex == 1)
        #expect(r.ids == ["mail", "main"])
        #expect(r.remove("mail")?.id == "mail")
        #expect(r["mail"] == nil)
        #expect(r.remove("nope") == nil)
    }

    @Test func moveCreatesAndRelabels() {
        var r = CursorRegistry()
        r.move("sheets", to: .zero, label: "Sheets")
        #expect(r["sheets"]?.label == "Sheets")
        r.create("sheets", label: "Numbers")
        #expect(r["sheets"]?.label == "Numbers")
        r.create("sheets")
        #expect(r["sheets"]?.label == "Numbers")
    }

    @Test func distinctColoursAndReuse() {
        var r = CursorRegistry()
        r.create("main")
        let ids = ["a", "b", "c", "d", "e"]
        for id in ids { r.create(id) }
        let colours = ids.compactMap { r[$0]?.colorIndex }
        #expect(Set(colours).count == ids.count)
        #expect(!colours.contains(0))   // sky stays the main cursor's
        r.remove("b")
        let again = r.create("f")
        #expect(again.colorIndex == 2)   // b's freed colour
        let extra = r.create("g")      // palette full: cycles, never 0
        #expect((1..<CursorRegistry.paletteCount).contains(extra.colorIndex))
    }
}

@Suite struct InputPlanTests {
    @Test func backgroundNeverTakesTheScreen() {
        let all = InputPlan.order(mode: .background, hasElement: true, canPostToProcess: true, targetIsFrontmost: false)
        #expect(all == [.accessibility, .perProcess])
        #expect(!InputPlan.order(mode: .background, hasElement: true, canPostToProcess: true, targetIsFrontmost: true).contains(.foreground))
        #expect(InputPlan.order(mode: .background, hasElement: false, canPostToProcess: false, targetIsFrontmost: true).isEmpty)
        #expect(InputPlan.order(mode: .background, hasElement: true, canPostToProcess: false, targetIsFrontmost: false) == [.accessibility])
    }

    @Test func foregroundIsLastResort() {
        #expect(InputPlan.order(mode: .foregroundAllowed, hasElement: true, canPostToProcess: true, targetIsFrontmost: false)
            == [.accessibility, .perProcess, .foreground])
        #expect(InputPlan.order(mode: .foregroundAllowed, hasElement: false, canPostToProcess: false, targetIsFrontmost: false)
            == [.foreground])
    }

    @Test func frontmostTargetPrefersProvenForegroundPath() {
        #expect(InputPlan.order(mode: .foregroundAllowed, hasElement: true, canPostToProcess: true, targetIsFrontmost: true)
            == [.accessibility, .foreground])
    }

    @Test func accessibilityAlwaysFirst() {
        for mode in InputMode.allCases {
            for post in [true, false] {
                for front in [true, false] {
                    let o = InputPlan.order(mode: mode, hasElement: true, canPostToProcess: post, targetIsFrontmost: front)
                    #expect(o.first == .accessibility)
                    if let f = o.firstIndex(of: .foreground) { #expect(f == o.count - 1) }
                }
            }
        }
    }

    @Test func transportClassification() {
        #expect(InputPlan.transport(bundleID: "com.google.Chrome", principalClass: nil, isElectron: false, isCatalyst: false) == .skyLight)
        #expect(InputPlan.transport(bundleID: "com.google.Chrome.canary", principalClass: nil, isElectron: false, isCatalyst: false) == .skyLight)
        #expect(InputPlan.transport(bundleID: "com.tinyspeck.slackmacgap", principalClass: "AtomApplication", isElectron: false, isCatalyst: false) == .skyLight)
        #expect(InputPlan.transport(bundleID: "com.x", principalClass: nil, isElectron: true, isCatalyst: false) == .skyLight)
        #expect(InputPlan.transport(bundleID: "com.apple.news", principalClass: nil, isElectron: false, isCatalyst: true) == .skyLight)
        #expect(InputPlan.transport(bundleID: "com.apple.TextEdit", principalClass: "NSApplication", isElectron: false, isCatalyst: false) == .pidEvent)
        #expect(InputPlan.transport(bundleID: nil, principalClass: nil, isElectron: false, isCatalyst: false) == .pidEvent)
    }

    @Test func pathsReportBackgroundness() {
        #expect(InputPath.foreground.isBackground == false)
        for p in InputPath.allCases where p != .foreground { #expect(p.isBackground) }
    }

    @Test func executorDefaultsAndOutcomePath() {
        #expect(ActionOutcome(ok: true).path == nil)
        let r = ActionOutcome(InputReport(path: .skyLight, ok: true, detail: "x"))
        #expect(r.path == .skyLight && r.ok && r.detail == "x")
        #expect(ActionOutcome.via(.accessibility).path == .accessibility)
    }

    @Test func skyLightLoaderIsSafe() {
        // Resolving the private symbols must never crash; each entry just reports presence.
        let a = BackgroundInput.skyLightAvailability
        #expect(a.keys.contains("SLEventPostToPid"))
        #expect(a.keys.contains("SLPSPostEventRecordTo"))
    }
}
