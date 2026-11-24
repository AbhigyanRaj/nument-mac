import CoreGraphics

/// Where the post-setup coach mark goes (App/Windows/CoachMark.swift). Pure, so it's unit-tested.
public enum CoachMarkPlacement {
    /// Where the coach mark goes: its top edge just under the menu bar (the screen's visible frame, so it is never
    /// hidden behind the menu bar or the notch), its arrow under the status item, kept inside the screen.
    /// `buttonRect` is the status item in screen coordinates (nil when it isn't placed yet: top-right corner).
    public static func place(buttonRect: CGRect?, screen: CGRect, visible: CGRect, menuBarHeight: CGFloat = 24,
                          size: CGSize) -> (origin: CGPoint, anchor: CGPoint) {
        // Auto-hiding menu bar: the visible frame reaches the top, but the bar still drops over it.
        let menuBarBottom = min(visible.maxY, screen.maxY - menuBarHeight)
        var anchor = CGPoint(x: screen.maxX - 200, y: menuBarBottom)
        if let r = buttonRect { anchor = CGPoint(x: r.midX, y: min(r.minY, menuBarBottom)) }
        // A status item pushed off the menu bar (too many icons) reports a frame outside the screen.
        if anchor.x < screen.minX || anchor.x > screen.maxX { anchor.x = screen.maxX - 200 }
        let top = min(anchor.y, menuBarBottom) - 4
        var x = anchor.x - size.width / 2
        x = min(max(x, visible.minX + 8), visible.maxX - size.width - 8)
        let y = max(top - size.height, visible.minY + 8)
        return (CGPoint(x: x, y: y), anchor)
    }

}
