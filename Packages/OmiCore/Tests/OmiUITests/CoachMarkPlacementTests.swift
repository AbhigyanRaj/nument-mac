import CoreGraphics
import Testing
@testable import OmiUI

/// The coach mark after setup hangs under the menu bar, never behind it (reported on 0.9.4: title clipped).
struct CoachMarkPlacementTests {
    let screen = CGRect(x: 0, y: 0, width: 1470, height: 956)
    let visible = CGRect(x: 0, y: 0, width: 1470, height: 919)   // 37 pt menu bar (notch)
    let size = CGSize(width: 260, height: 132)

    @Test func topStaysBelowTheMenuBar() {
        let button = CGRect(x: 1300, y: 919, width: 24, height: 37)
        let p = CoachMarkPlacement.place(buttonRect: button, screen: screen, visible: visible, menuBarHeight: 37, size: size)
        #expect(p.origin.y + size.height <= visible.maxY)
        #expect(p.anchor.x == button.midX)
        #expect(p.origin.x + size.width <= visible.maxX - 8)
    }

    @Test func buttonReportedInsideTheMenuBarIsClamped() {
        // A status item frame that still sits inside the bar (or above it, auto-hide) must not lift the panel.
        let button = CGRect(x: 1300, y: 930, width: 24, height: 22)
        let p = CoachMarkPlacement.place(buttonRect: button, screen: screen, visible: screen, menuBarHeight: 37, size: size)
        #expect(p.origin.y + size.height <= screen.maxY - 37)
    }

    @Test func noButtonFallsBackToTopRight() {
        let p = CoachMarkPlacement.place(buttonRect: nil, screen: screen, visible: visible, menuBarHeight: 37, size: size)
        #expect(p.origin.y + size.height <= visible.maxY)
        #expect(p.origin.x > screen.midX)
    }

    @Test func offscreenButtonIsIgnored() {
        let p = CoachMarkPlacement.place(buttonRect: CGRect(x: -500, y: 919, width: 24, height: 37), screen: screen, visible: visible, menuBarHeight: 37, size: size)
        #expect(p.origin.x >= visible.minX + 8)
        #expect(p.anchor.x > screen.midX)
    }
}
