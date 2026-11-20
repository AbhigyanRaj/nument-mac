import Testing
@testable import OmiInput

private func down(_ t: Int64, others: Bool = false) -> InputEvent { .init(.modifier(key: .control, isDown: true, otherModifiersDown: others), at: t) }
private func up(_ t: Int64) -> InputEvent { .init(.modifier(key: .control, isDown: false, otherModifiersDown: false), at: t) }

private func run(_ events: [InputEvent], until end: Int64 = 2_000, recognizer: GestureRecognizer = .init()) -> [Gesture] {
    var r = recognizer
    var out: [Gesture] = []
    for e in events { out += r.handle(e) }
    out += r.tick(now: end)
    return out
}

@Suite struct GestureRecognizerTests {
    @Test func singleTap() { #expect(run([down(0), up(90)]) == [.tapStarted, .singleTap]) }

    @Test(arguments: [120, 200, 240])
    func doubleTapWithinWindow(gap: Int) {
        let g = Int64(gap)
        #expect(run([down(0), up(80), down(80 + g), up(150 + g)]) == [.tapStarted, .doubleTap])
    }

    @Test func secondTapTooLateIsTwoSingles() {
        #expect(run([down(0), up(80), down(700), up(760)]) == [.tapStarted, .singleTap, .tapStarted, .singleTap])
    }

    @Test func controlCIsNotATap() {
        #expect(run([down(0), .init(.keyDown, at: 40), up(120)]).isEmpty)
    }

    @Test func controlClickIsNotATap() {
        #expect(run([down(0), .init(.mouseDown, at: 60), up(150)]).isEmpty)
    }

    @Test func longHoldIsNotATap() { #expect(run([down(0), up(500)]).isEmpty) }

    @Test func chordWithShiftIsNotATap() {
        #expect(run([down(0, others: true), up(100)]).isEmpty)
        let shift = InputEvent(.modifier(key: .other, isDown: true, otherModifiersDown: true), at: 30)
        #expect(run([down(0), shift, up(100)]).isEmpty)
    }

    @Test func tripleTapIsDouble() {
        #expect(run([down(0), up(60), down(120), up(180), down(240), up(300)]) == [.tapStarted, .doubleTap])
    }

    @Test func typingAfterReleaseStillCountsAsTap() {
        #expect(run([down(0), up(80), .init(.keyDown, at: 120)]) == [.tapStarted, .singleTap])
    }

    @Test func fasterSingleTapMode() {
        #expect(run([down(0), up(80)], recognizer: .init(fasterSingleTap: true)) == [.singleTap])
    }

    @Test func otherGestureKey() {
        var r = GestureRecognizer(key: .rightOption)
        var out = r.handle(.init(.modifier(key: .rightOption, isDown: true, otherModifiersDown: false), at: 0))
        out += r.handle(.init(.modifier(key: .rightOption, isDown: false, otherModifiersDown: false), at: 70))
        out += r.tick(now: 1_000)
        #expect(out == [.tapStarted, .singleTap])
        #expect(run([down(0), up(80)], recognizer: .init(key: .rightOption)).isEmpty)
    }
}

@Suite struct TwoKeyTests {
    @Test func optionAndControlAreIndependentSingleTaps() {
        var opt = GestureRecognizer(key: .option, fasterSingleTap: true)
        var ctl = GestureRecognizer(key: .control, fasterSingleTap: true)
        let events: [InputEvent] = [
            .init(.modifier(key: .option, isDown: true, otherModifiersDown: false), at: 0),
            .init(.modifier(key: .option, isDown: false, otherModifiersDown: false), at: 80),
            .init(.modifier(key: .control, isDown: true, otherModifiersDown: false), at: 500),
            .init(.modifier(key: .control, isDown: false, otherModifiersDown: false), at: 560),
        ]
        var o: [Gesture] = [], c: [Gesture] = []
        for e in events { o += opt.handle(e); c += ctl.handle(e) }
        #expect(o == [.singleTap] && c == [.singleTap])
    }

    @Test func optionAsTypingModifierIsIgnored() {
        var opt = GestureRecognizer(key: .option, fasterSingleTap: true)
        var out = opt.handle(.init(.modifier(key: .option, isDown: true, otherModifiersDown: false), at: 0))
        out += opt.handle(.init(.keyDown, at: 40))            // ⌥E (typing é)
        out += opt.handle(.init(.modifier(key: .option, isDown: false, otherModifiersDown: false), at: 120))
        #expect(out.isEmpty)
    }
}
