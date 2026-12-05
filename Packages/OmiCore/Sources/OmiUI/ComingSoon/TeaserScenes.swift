import SwiftUI

/// The coming-soon animations, one per teaser id, drawn on a 400 × 220 stage. Each is a pure function of `t`
/// (seconds into its loop) so any frame can be rendered on its own; `poster` is the still used under Reduce Motion
/// and on the small cards.
enum TeaserScenes {
    static let stage = CGSize(width: 400, height: 220)

    static let ids = ["multi_cursor", "teach_once", "fastest_way", "instant_replies", "voice_edits", "promise_tracker",
                      "android_phone", "autopilot", "meeting_agent"]

    /// Loop length in seconds (4 to 6 s).
    static func period(_ id: String) -> Double {
        switch id {
        case "multi_cursor", "fastest_way": 5.0
        case "instant_replies": 4.6
        case "autopilot": 6.0
        case "teach_once", "android_phone", "meeting_agent": 5.6
        default: 5.4
        }
    }

    /// The most telling moment, for the still frame.
    static func poster(_ id: String) -> Double {
        switch id {
        case "multi_cursor": 2.6
        case "teach_once": 3.9
        case "fastest_way": 3.4
        case "instant_replies": 3.2
        case "voice_edits": 1.9
        case "promise_tracker": 3.6
        case "android_phone": 4.3
        case "autopilot": 4.9
        case "meeting_agent": 3.9
        default: 2.5
        }
    }

    /// Draws `id` at time `t` into a stage of `size` (scaled to fit, centred).
    static func draw(_ id: String, t: Double, in ctx: GraphicsContext, size: CGSize, dark: Bool) {
        var c = ctx
        let s = min(size.width / stage.width, size.height / stage.height)
        // Fill the whole canvas with the stage colour, then draw the scene centred.
        let ink = TeaserInk(dark: dark)
        if id != "autopilot" {
            c.fill(Path(CGRect(origin: .zero, size: size)),
                   with: .linearGradient(Gradient(colors: [ink.stageTop, ink.stageBottom]), startPoint: .zero,
                                         endPoint: CGPoint(x: size.width, y: size.height)))
        }
        c.translateBy(x: (size.width - stage.width * s) / 2, y: (size.height - stage.height * s) / 2)
        c.scaleBy(x: s, y: s)
        let pen = Pen(ctx: c, ink: ink)
        let t = t.truncatingRemainder(dividingBy: period(id))
        switch id {
        case "multi_cursor": multiCursor(pen, t)
        case "teach_once": teachOnce(pen, t)
        case "fastest_way": fastestWay(pen, t)
        case "instant_replies": instantReplies(pen, t)
        case "voice_edits": voiceEdits(pen, t)
        case "promise_tracker": promiseTracker(pen, t)
        case "android_phone": androidPhone(pen, t)
        case "autopilot": autopilot(pen, t, canvas: size, scale: s)
        case "meeting_agent": meetingAgent(pen, t)
        default: placeholder(pen, t)
        }
    }

    // MARK: - Multi-cursor: three Omi cursors working in three apps at once

    static func multiCursor(_ pen: Pen, _ t: Double) {
        let live = 1 - TK.lin(t, 4.55, 4.95)        // everything resets at the end of the loop
        let w: CGFloat = 118, h: CGFloat = 150, y: CGFloat = 30
        let mail = CGRect(x: 15, y: y, width: w, height: h)
        let sheets = CGRect(x: 141, y: y, width: w, height: h)
        let slack = CGRect(x: 267, y: y, width: w, height: h)
        pen.window(mail, title: "Mail")
        pen.window(sheets, title: "Sheets")
        pen.window(slack, title: "Slack")
        var p = pen.opacity(live)

        // Mail: To, subject, the body typing in, then Send.
        let mx = mail.minX + 10
        p.text("To", CGPoint(x: mx, y: mail.minY + 31), size: 7, color: pen.ink.ink4)
        p.bar(mx + 14, mail.minY + 31, 64 * TK.out(t, 0.55, 0.9), OmiCursorStyle.sky.color.opacity(0.55))
        p.ctx.fill(Path(CGRect(x: mx, y: mail.minY + 39, width: w - 20, height: 0.8)), with: .color(pen.ink.hairline))
        p.bar(mx, mail.minY + 49, 58 * TK.out(t, 1.0, 1.3))
        for (i, lw) in [CGFloat(92), 84, 96, 52].enumerated() {
            let a = 1.45 + Double(i) * 0.45
            p.bar(mx, mail.minY + 66 + CGFloat(i) * 11, lw * TK.lin(t, a, a + 0.42))
        }
        let send = CGRect(x: mail.maxX - 46, y: mail.maxY - 24, width: 36, height: 14)
        let sent = TK.out(t, 3.55, 3.75)
        p.fill(send, radius: 7, sent > 0 ? OmiCursorStyle.sky.color.opacity(0.35 + 0.65 * sent) : pen.ink.soft)
        p.text(sent > 0.5 ? "Sent" : "Send", CGPoint(x: send.midX, y: send.midY), size: 7, weight: .medium,
               color: sent > 0.5 ? OmiCursorStyle.ink(on: OmiCursorStyle.sky).color : pen.ink.ink3, anchor: .center)

        // Sheets: a grid filling cell by cell, then the total.
        let gx = sheets.minX + 9, gy = sheets.minY + 26, cw: CGFloat = 25, ch: CGFloat = 15
        for r in 0..<7 {
            for col in 0..<4 {
                let cell = CGRect(x: gx + CGFloat(col) * cw, y: gy + CGFloat(r) * ch, width: cw, height: ch)
                p.ctx.stroke(Path(cell), with: .color(pen.ink.hairline), lineWidth: 0.7)
                if r == 0 { p.fill(cell.insetBy(dx: 0.5, dy: 0.5), radius: 0, pen.ink.soft); continue }
                let order = Double((r - 1) * 4 + col)
                let k = r == 6 ? TK.out(t, 3.7, 3.95) : TK.out(t, 0.7 + order * 0.13, 0.85 + order * 0.13)
                if k > 0 {
                    let tint = r == 6 ? OmiCursorStyle.mint.color.opacity(0.55) : OmiCursorStyle.mint.color.opacity(0.22)
                    p.ctx.opacity = live * k
                    p.fill(cell.insetBy(dx: 1.5, dy: 1.5), radius: 2, tint)
                    p.bar(cell.minX + 4, cell.midY, (r == 6 ? 15 : 9 + CGFloat((r * 7 + col * 3) % 8)) * CGFloat(k), h: 3,
                          OmiCursorStyle.ink(on: OmiCursorStyle.mint).color.opacity(r == 6 ? 0.8 : 0.35))
                    p.ctx.opacity = live
                }
            }
        }

        // Slack: a message arrives, Omi replies.
        let sx = slack.minX + 9
        for (i, row) in [(0.0, CGFloat(62)), (0.0, 80)].enumerated() {
            let yy = slack.minY + 32 + CGFloat(i) * 22
            p.circle(CGPoint(x: sx + 5, y: yy + 3), 5, [OmiCursorStyle.butter, OmiCursorStyle.blush][i].color.opacity(0.8))
            p.bar(sx + 14, yy, 30, h: 4, pen.ink.ink4.opacity(0.6))
            p.bar(sx + 14, yy + 7, row.1)
        }
        let incoming = TK.pop(t, 0.9, 1.25)
        if incoming > 0 {
            let yy = slack.minY + 76
            p.circle(CGPoint(x: sx + 5, y: yy + 3), 5 * incoming, OmiCursorStyle.blue.color.opacity(0.55))
            p.bar(sx + 14, yy, 26 * incoming, h: 4, pen.ink.ink4.opacity(0.6))
            p.bar(sx + 14, yy + 7, 70 * incoming)
        }
        let reply = TK.pop(t, 3.15, 3.5)
        if reply > 0 {
            let b = CGRect(x: slack.maxX - 10 - 78 * reply, y: slack.minY + 98, width: 78 * reply, height: 17)
            p.fill(b, radius: 8.5, OmiCursorStyle.blush.color.opacity(0.75))
            p.bar(b.minX + 7, b.midY, max(0, b.width - 22), h: 3.5, OmiCursorStyle.ink(on: OmiCursorStyle.blush).color.opacity(0.45))
        }
        let field = CGRect(x: sx, y: slack.maxY - 24, width: w - 18, height: 15)
        p.stroke(field, radius: 7.5, pen.ink.hairline)
        let typing = TK.lin(t, 2.0, 2.9) * (1 - TK.lin(t, 3.1, 3.2))
        p.bar(field.minX + 7, field.midY, 66 * typing, h: 3.5)

        // The three cursors, each on its own task.
        let fadeIn = TK.out(t, 0.0, 0.3) * live
        let sc: CGFloat = 0.62
        let mailTrack = CursorTrack(stops: [
            .init(t: 0.2, p: CGPoint(x: mail.minX + 70, y: mail.minY + 70)),
            .init(t: 0.55, p: CGPoint(x: mx + 22, y: mail.minY + 31), click: true),
            .init(t: 1.05, p: CGPoint(x: mx + 30, y: mail.minY + 49), click: true),
            .init(t: 1.45, p: CGPoint(x: mx + 20, y: mail.minY + 66)),
            .init(t: 3.2, p: CGPoint(x: mx + 60, y: mail.minY + 99)),
            .init(t: 3.55, p: CGPoint(x: send.midX - 4, y: send.midY - 2), click: true),
        ])
        let sheetsTrack = CursorTrack(stops: [
            .init(t: 0.2, p: CGPoint(x: gx + 50, y: gy + 40)),
            .init(t: 0.7, p: CGPoint(x: gx + 8, y: gy + 21), click: true),
            .init(t: 1.6, p: CGPoint(x: gx + 82, y: gy + 36), click: true),
            .init(t: 2.5, p: CGPoint(x: gx + 60, y: gy + 66), click: true),
            .init(t: 3.3, p: CGPoint(x: gx + 85, y: gy + 82), click: true),
            .init(t: 3.7, p: CGPoint(x: gx + 12, y: gy + 96), click: true),
        ], travel: 0.5)
        let slackTrack = CursorTrack(stops: [
            .init(t: 0.2, p: CGPoint(x: sx + 40, y: slack.minY + 52)),
            .init(t: 1.3, p: CGPoint(x: sx + 50, y: slack.minY + 82)),
            .init(t: 1.95, p: CGPoint(x: field.minX + 18, y: field.midY - 1), click: true),
            .init(t: 3.1, p: CGPoint(x: field.minX + 30, y: field.midY + 2), click: true),
            .init(t: 3.9, p: CGPoint(x: sx + 30, y: slack.minY + 60)),
        ])
        let tracks: [(CursorTrack, RGB, String)] = [(mailTrack, OmiCursorStyle.sky, "Omi · Mail"),
                                                    (sheetsTrack, OmiCursorStyle.mint, "Omi · Sheets"),
                                                    (slackTrack, OmiCursorStyle.blush, "Omi · Slack")]
        for (track, tint, label) in tracks {
            track.drawRipples(p.ctx, t: t, tint: tint, scale: sc)
            OmiCursorStyle.draw(pen.ctx, tip: track.point(t), tint: tint, label: label, scale: sc, opacity: fadeIn)
        }
        // "3 at once" counter.
        let chip = CGRect(x: 15, y: 191, width: 112, height: 19)
        pen.fill(chip, radius: 9.5, pen.ink.surface)
        pen.stroke(chip, radius: 9.5, pen.ink.hairline)
        for (i, c) in [OmiCursorStyle.sky, OmiCursorStyle.mint, OmiCursorStyle.blush].enumerated() {
            pen.circle(CGPoint(x: chip.minX + 11 + CGFloat(i) * 7, y: chip.midY), 3.6, c.color)
        }
        pen.text("3 tasks at once", CGPoint(x: chip.minX + 36, y: chip.midY), size: 8, weight: .medium, color: pen.ink.ink2)
    }

    // MARK: - Teach once: record the steps, then Omi replays them

    static func teachOnce(_ pen: Pen, _ t: Double) {
        let live = 1 - TK.lin(t, 5.15, 5.55)
        let win = CGRect(x: 15, y: 34, width: 214, height: 168)
        let panel = CGRect(x: 241, y: 34, width: 144, height: 168)
        pen.window(win, title: "Sheets · May")
        pen.shadow(panel, radius: 10)
        pen.fill(panel, radius: 10, pen.ink.surface)
        pen.stroke(panel, radius: 10, pen.ink.hairline)

        // The sheet: a header row, a filter chip, rows, a total.
        let gx = win.minX + 12, gy = win.minY + 28
        pen.fill(CGRect(x: gx, y: gy, width: win.width - 24, height: 12), radius: 3, pen.ink.soft)
        for r in 0..<6 {
            let yy = gy + 22 + CGFloat(r) * 14
            pen.bar(gx + 4, yy, 46)
            pen.bar(gx + 70, yy, 34)
            pen.bar(gx + 140, yy, 26)
        }
        let filtered = TK.out(t, 1.0, 1.25) * live
        if filtered > 0 {
            for r in [1, 3, 4] {
                let yy = gy + 22 + CGFloat(r) * 14
                pen.opacity(filtered).fill(CGRect(x: gx, y: yy - 6, width: win.width - 24, height: 12), radius: 3,
                                           OmiCursorStyle.sky.color.opacity(0.16))
            }
        }
        let total = TK.out(t, 1.5, 1.7) * live
        pen.opacity(max(total, 0.0)).fill(CGRect(x: gx + 134, y: win.maxY - 26, width: 42, height: 14), radius: 4,
                                          OmiCursorStyle.mint.color.opacity(0.45))
        pen.opacity(total).text("₹48,200", CGPoint(x: gx + 155, y: win.maxY - 19), size: 7, weight: .semibold,
                                color: OmiCursorStyle.ink(on: OmiCursorStyle.mint).color, anchor: .center)

        // Steps captured on the right.
        let steps = ["Open the May sheet", "Filter: paid", "Copy the total", "Paste into Mail"]
        let captured = [0.55, 1.05, 1.55, 2.05]
        pen.text("Steps", CGPoint(x: panel.minX + 12, y: panel.minY + 15), size: 8.5, weight: .semibold, color: pen.ink.ink)
        let replayStart = 3.15
        for (i, s) in steps.enumerated() {
            let k = TK.pop(t, captured[i], captured[i] + 0.35) * live
            guard k > 0.01 else { continue }
            let yy = panel.minY + 36 + CGFloat(i) * 24
            let row = CGRect(x: panel.minX + 8 + CGFloat(1 - k) * 14, y: yy - 9, width: panel.width - 16, height: 18)
            let p = pen.opacity(min(1, k))
            p.fill(row, radius: 6, pen.ink.soft)
            let done = TK.out(t, replayStart + Double(i) * 0.4 + 0.25, replayStart + Double(i) * 0.4 + 0.4)
            if done > 0 {
                p.circle(CGPoint(x: row.minX + 10, y: row.midY), 5, pen.ink.green.opacity(done))
                p.symbol("checkmark", CGPoint(x: row.minX + 10, y: row.midY), size: 5.5, weight: .bold, color: .white.opacity(done))
            } else {
                p.text("\(i + 1)", CGPoint(x: row.minX + 10, y: row.midY), size: 7, weight: .medium, color: pen.ink.ink3, anchor: .center)
            }
            p.text(s, CGPoint(x: row.minX + 20, y: row.midY), size: 7.5, color: pen.ink.ink2)
        }
        // Replay progress.
        let prog = TK.lin(t, replayStart, replayStart + 1.7) * live
        let track = CGRect(x: panel.minX + 12, y: panel.maxY - 20, width: panel.width - 24, height: 3)
        pen.fill(track, radius: 1.5, pen.ink.placeholder)
        pen.fill(CGRect(x: track.minX, y: track.minY, width: track.width * prog, height: 3), radius: 1.5, pen.ink.accent)

        // The status pill: Recording → Saved → Replaying.
        let pill = CGRect(x: 15, y: 8, width: 132, height: 19)
        pen.fill(pill, radius: 9.5, pen.ink.surface)
        pen.stroke(pill, radius: 9.5, pen.ink.hairline)
        let center = CGPoint(x: pill.minX + 11, y: pill.midY)
        if t < 2.55 {
            let pulse = 0.5 + 0.5 * sin(t * 6)
            pen.circle(center, 4.5 + 1.5 * pulse, pen.ink.red.opacity(0.18))
            pen.circle(center, 3.4, pen.ink.red)
            pen.text("Recording · you show it once", CGPoint(x: pill.minX + 20, y: pill.midY), size: 7.5, weight: .medium, color: pen.ink.ink2)
        } else if t < replayStart {
            pen.circle(center, 4.5, pen.ink.green)
            pen.symbol("checkmark", center, size: 5.5, weight: .bold, color: .white)
            pen.text("Saved as \u{201C}Monthly report\u{201D}", CGPoint(x: pill.minX + 20, y: pill.midY), size: 7.5, weight: .medium, color: pen.ink.ink2)
        } else {
            pen.circle(center, 4.5, pen.ink.accent)
            pen.symbol("play.fill", CGPoint(x: center.x + 0.5, y: center.y), size: 4.5, weight: .bold, color: .white)
            pen.text("Omi replays it for you", CGPoint(x: pill.minX + 20, y: pill.midY), size: 7.5, weight: .medium, color: pen.ink.ink2)
        }

        // Your cursor while recording, Omi's on the replay (twice as fast).
        let targets = [CGPoint(x: win.minX + 60, y: win.minY + 9), CGPoint(x: gx + 30, y: gy + 6),
                       CGPoint(x: gx + 150, y: win.maxY - 19), CGPoint(x: win.maxX - 30, y: win.minY + 30)]
        let you = CursorTrack(stops: [.init(t: 0.1, p: CGPoint(x: win.midX, y: win.midY))]
                              + targets.enumerated().map { .init(t: captured[$0.offset], p: $0.element, click: true) })
        let omi = CursorTrack(stops: [.init(t: replayStart, p: CGPoint(x: win.midX, y: win.midY))]
                              + targets.enumerated().map { .init(t: replayStart + 0.25 + Double($0.offset) * 0.4, p: $0.element, click: true) },
                              travel: 0.25)
        if t < 2.7 {
            you.drawRipples(pen.ctx, t: t, tint: OmiCursorStyle.butter, scale: 0.66)
            OmiCursorStyle.draw(pen.ctx, tip: you.point(t), tint: OmiCursorStyle.butter, label: "You", scale: 0.66,
                                opacity: TK.out(t, 0, 0.3) * (1 - TK.lin(t, 2.4, 2.7)))
        } else if t >= replayStart - 0.2 {
            omi.drawRipples(pen.ctx, t: t, tint: OmiCursorStyle.sky, scale: 0.66)
            OmiCursorStyle.draw(pen.ctx, tip: omi.point(t), tint: OmiCursorStyle.sky, label: "Omi", scale: 0.66,
                                opacity: TK.out(t, replayStart - 0.2, replayStart + 0.1) * live)
        }
    }

    // MARK: - Fastest way: six steps shrink to two, the meter swings to fast

    static func fastestWay(_ pen: Pen, _ t: Double) {
        let live = 1 - TK.lin(t, 4.55, 4.95)
        let panel = CGRect(x: 15, y: 18, width: 220, height: 184)
        pen.shadow(panel, radius: 12)
        pen.fill(panel, radius: 12, pen.ink.surface)
        pen.stroke(panel, radius: 12, pen.ink.hairline)

        let collapse = TK.io(t, 1.35, 2.35) * live
        let steps = ["Open Chrome", "Go to the bank site", "Sign in", "Open Accounts", "Find Statements", "Download the PDF"]
        let shortcut = ["Open the statements link", "Download the PDF"]
        pen.text(collapse > 0.5 ? "Your fastest way" : "Your way today", CGPoint(x: panel.minX + 14, y: panel.minY + 17),
                 size: 9, weight: .semibold, color: pen.ink.ink)
        let count = collapse > 0.5 ? "2 steps" : "6 steps"
        pen.text(count, CGPoint(x: panel.maxX - 14, y: panel.minY + 17), size: 8, weight: .medium,
                 color: collapse > 0.5 ? pen.ink.green : pen.ink.ink3, anchor: .trailing)
        var y = panel.minY + 34
        for (i, s) in steps.enumerated() {
            let middle = i > 0 && i < 5
            let appear = TK.pop(t, 0.1 + Double(i) * 0.12, 0.4 + Double(i) * 0.12) * live
            let rowH: CGFloat = middle ? 24 * CGFloat(1 - collapse) : 24
            if rowH > 1, appear > 0.01 {
                let a = middle ? (1 - collapse) : 1
                let r = CGRect(x: panel.minX + 10, y: y, width: panel.width - 20, height: min(20, rowH - 4))
                let p = pen.opacity(min(1, appear) * a)
                p.fill(r, radius: 6, middle ? pen.ink.soft : OmiCursorStyle.mint.color.opacity(0.10 + 0.14 * collapse))
                if r.height > 10 {
                    let label = !middle && collapse > 0.5 ? shortcut[i == 0 ? 0 : 1] : s
                    p.text("\(i == 0 ? 1 : (middle ? i + 1 : (collapse > 0.5 ? 2 : 6)))", CGPoint(x: r.minX + 10, y: r.midY),
                           size: 7.5, weight: .semibold, color: pen.ink.ink3, anchor: .center)
                    p.text(label, CGPoint(x: r.minX + 20, y: r.midY), size: 8, color: pen.ink.ink2)
                    if middle, collapse > 0.05 {
                        p.ctx.fill(Path(CGRect(x: r.minX + 20, y: r.midY, width: 90 * CGFloat(min(1, collapse * 2)), height: 0.8)),
                                   with: .color(pen.ink.ink3))
                    }
                }
            }
            y += rowH
        }
        if collapse > 0.6 {
            let k = TK.pop(t, 2.3, 2.65) * live
            let chip = CGRect(x: panel.minX + 10, y: y + 6, width: 118, height: 22)
            let q = pen.opacity(min(1, k))
            q.fill(chip, radius: 11, OmiCursorStyle.mint.color.opacity(0.22))
            q.symbol("bolt.fill", CGPoint(x: chip.minX + 12, y: chip.midY), size: 8, color: OmiCursorStyle.ink(on: OmiCursorStyle.mint).color)
            q.text("34 s saved every time", CGPoint(x: chip.minX + 21, y: chip.midY), size: 8, weight: .medium,
                   color: OmiCursorStyle.ink(on: OmiCursorStyle.mint).color)
            pen.opacity(TK.out(t, 2.2, 2.6) * live).text("Learned from your last 5 runs", CGPoint(x: panel.minX + 14, y: panel.maxY - 14),
                                                          size: 7.5, color: pen.ink.ink3)
        }

        // The speed meter.
        let c = CGPoint(x: 318, y: 126), r: CGFloat = 56
        let v = 0.16 + 0.76 * TK.io(t, 1.4, 2.5) * live
        let start = Angle.degrees(180), end = Angle.degrees(360)
        var track = Path(); track.addArc(center: c, radius: r, startAngle: start, endAngle: end, clockwise: false)
        pen.ctx.stroke(track, with: .color(pen.ink.placeholder), style: StrokeStyle(lineWidth: 9, lineCap: .round))
        var fillArc = Path(); fillArc.addArc(center: c, radius: r, startAngle: start, endAngle: .degrees(180 + 180 * v), clockwise: false)
        pen.ctx.stroke(fillArc, with: .linearGradient(Gradient(colors: [OmiCursorStyle.butter.color, OmiCursorStyle.mint.color]),
                                                       startPoint: CGPoint(x: c.x - r, y: c.y), endPoint: CGPoint(x: c.x + r, y: c.y)),
                       style: StrokeStyle(lineWidth: 9, lineCap: .round))
        for i in 0...8 {
            let a = Double.pi + Double.pi * Double(i) / 8
            let p1 = CGPoint(x: c.x + cos(a) * (r - 13), y: c.y + sin(a) * (r - 13))
            let p2 = CGPoint(x: c.x + cos(a) * (r - 17), y: c.y + sin(a) * (r - 17))
            var tick = Path(); tick.move(to: p1); tick.addLine(to: p2)
            pen.ctx.stroke(tick, with: .color(pen.ink.ink4), lineWidth: 1)
        }
        let na = Double.pi + Double.pi * v
        var needle = Path()
        needle.move(to: c)
        needle.addLine(to: CGPoint(x: c.x + cos(na) * (r - 20), y: c.y + sin(na) * (r - 20)))
        pen.ctx.stroke(needle, with: .color(pen.ink.ink), style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
        pen.circle(c, 4, pen.ink.ink)
        let seconds = Int((41 - 34 * TK.io(t, 1.4, 2.5) * live).rounded())
        pen.text("\(seconds) s", CGPoint(x: c.x, y: c.y + 22), size: 17, weight: .semibold, color: pen.ink.ink, anchor: .center)
        pen.text("to get your statement", CGPoint(x: c.x, y: c.y + 40), size: 7.5, color: pen.ink.ink3, anchor: .center)
        pen.text("slow", CGPoint(x: c.x - r, y: c.y + 12), size: 7, color: pen.ink.ink4, anchor: .center)
        pen.text("fast", CGPoint(x: c.x + r, y: c.y + 12), size: 7, color: pen.ink.ink4, anchor: .center)
    }

    // MARK: - Instant replies: you finish speaking, the answer is already there

    static func instantReplies(_ pen: Pen, _ t: Double) {
        let live = 1 - TK.lin(t, 4.15, 4.55)
        let speaking = t < 1.9
        let words = ["What's", "the", "weather", "in", "Delhi?"]
        // Your words: a pill with live bars.
        let pill = CGRect(x: 92, y: 42, width: 216, height: 36)
        let appear = TK.out(t, 0.05, 0.35) * live
        let p = pen.opacity(appear)
        p.shadow(pill, radius: 18, strength: 0.8)
        p.fill(pill, radius: 18, pen.ink.surface)
        p.stroke(pill, radius: 18, pen.ink.hairline)
        for i in 0..<5 {
            let base = [0.45, 0.85, 0.6, 1.0, 0.5][i]
            let wob = speaking ? 0.55 + 0.45 * sin(t * (8 + Double(i)) + Double(i) * 1.3) : 0.25
            let h = CGFloat(max(0.18, base * wob)) * 16
            p.fill(CGRect(x: pill.minX + 14 + CGFloat(i) * 4.5, y: pill.midY - h / 2, width: 2.5, height: h), radius: 1.25, pen.ink.ink)
        }
        var x = pill.minX + 44
        for (i, w) in words.enumerated() {
            let k = TK.out(t, 0.3 + Double(i) * 0.3, 0.5 + Double(i) * 0.3)
            guard k > 0 else { break }
            let text = p.ctx.resolve(Text(w).font(Paper.ui(10.5, .medium)).foregroundStyle(pen.ink.ink))
            let size = text.measure(in: CGSize(width: 200, height: 30))
            var c = p.ctx
            c.opacity *= k
            c.draw(text, at: CGPoint(x: x, y: pill.midY + 4 * CGFloat(1 - k)), anchor: .leading)
            x += size.width + 2.6
        }

        // The reply: pops the moment you stop.
        let pop = TK.pop(t, 1.95, 2.3) * live
        if pop > 0.01 {
            let bubble = CGRect(x: 92, y: 98, width: 216, height: 60)
            var c = pen.ctx
            c.translateBy(x: bubble.minX, y: bubble.minY)
            c.scaleBy(x: 0.7 + 0.3 * pop, y: 0.7 + 0.3 * pop)
            c.translateBy(x: -bubble.minX, y: -bubble.minY)
            c.opacity = min(1, pop) * live
            let q = Pen(ctx: c, ink: pen.ink)
            q.shadow(bubble, radius: 14)
            q.fill(bubble, radius: 14, pen.ink.surface)
            q.stroke(bubble, radius: 14, pen.ink.hairline)
            q.omiMark(CGPoint(x: bubble.minX + 17, y: bubble.minY + 18), height: 10, color: pen.ink.ink)
            q.text("24° and sunny in Delhi.", CGPoint(x: bubble.minX + 30, y: bubble.minY + 18), size: 11, weight: .medium)
            q.text("Light breeze till the evening.", CGPoint(x: bubble.minX + 30, y: bubble.minY + 36), size: 9.5, color: pen.ink.ink3)
            q.symbol("sun.max.fill", CGPoint(x: bubble.maxX - 20, y: bubble.minY + 22), size: 17, color: OmiCursorStyle.butter.color)
        }
        // The timing tag.
        let tag = TK.pop(t, 2.25, 2.55) * live
        if tag > 0.01 {
            let r = CGRect(x: 140, y: 170, width: 120, height: 20)
            let q = pen.opacity(min(1, tag))
            q.fill(r, radius: 10, OmiCursorStyle.mint.color.opacity(0.22))
            q.symbol("bolt.fill", CGPoint(x: r.minX + 13, y: r.midY), size: 8, color: OmiCursorStyle.ink(on: OmiCursorStyle.mint).color)
            q.text("answered in 0.3 s", CGPoint(x: r.minX + 22, y: r.midY), size: 8.5, weight: .medium,
                   color: OmiCursorStyle.ink(on: OmiCursorStyle.mint).color)
        }
    }

    // MARK: - Voice edits: select, say "shorter", the text rewrites itself

    static func voiceEdits(_ pen: Pen, _ t: Double) {
        let live = 1 - TK.lin(t, 4.95, 5.35)
        let win = CGRect(x: 40, y: 24, width: 320, height: 164)
        pen.window(win, title: "Notes")
        let x0 = win.minX + 18
        pen.text("Hi team,", CGPoint(x: x0, y: win.minY + 38), size: 10, color: pen.ink.ink2)
        let lines = ["I wanted to quickly let everyone know that, after", "a lot of back and forth, the launch is now moving",
                     "to next Friday, the 12th of December."]
        let short = "The launch moves to Friday, 12 Dec."
        let rewrite = TK.io(t, 2.45, 3.0) * live
        let lineY = [win.minY + 60, win.minY + 76, win.minY + 92]
        // Selection sweeping over the three lines.
        let sel = TK.lin(t, 0.35, 1.25) * live
        if rewrite < 1 {
            for (i, l) in lines.enumerated() {
                let text = pen.ctx.resolve(Text(l).font(Paper.ui(10)).foregroundStyle(pen.ink.ink2))
                let w = text.measure(in: CGSize(width: 400, height: 30)).width
                let k = TK.clamp(sel * 3 - Double(i))
                if k > 0 {
                    pen.opacity(1 - rewrite).fill(CGRect(x: x0 - 2, y: lineY[i] - 7.5, width: (w + 4) * CGFloat(k), height: 15), radius: 3,
                                                  pen.ink.accent.opacity(0.18))
                }
                var c = pen.ctx
                c.opacity = 1 - rewrite
                c.addFilter(.blur(radius: 3 * rewrite))
                c.draw(text, at: CGPoint(x: x0, y: lineY[i] - 6 * CGFloat(rewrite)), anchor: .leading)
            }
        }
        if rewrite > 0 {
            let text = pen.ctx.resolve(Text(short).font(Paper.ui(10, .medium)).foregroundStyle(pen.ink.ink))
            let w = text.measure(in: CGSize(width: 400, height: 30)).width
            let glow = 1 - TK.lin(t, 3.0, 4.0)
            pen.opacity(rewrite).fill(CGRect(x: x0 - 2, y: lineY[0] - 7.5, width: w + 4, height: 15), radius: 3,
                                      OmiCursorStyle.mint.color.opacity(0.18 + 0.2 * glow))
            var c = pen.ctx
            c.opacity = rewrite
            c.draw(text, at: CGPoint(x: x0, y: lineY[0] + 6 * CGFloat(1 - rewrite)), anchor: .leading)
            // A few sparkles.
            for (i, d) in [(CGFloat(-6), CGFloat(-10)), (w + 6, -8), (w * 0.6, 10)].enumerated() {
                let k = TK.span(t, 2.7 + Double(i) * 0.1, 3.6 + Double(i) * 0.1, fade: 0.2)
                pen.opacity(k).symbol("sparkle", CGPoint(x: x0 + d.0, y: lineY[0] + d.1), size: 7 + CGFloat(i), color: OmiCursorStyle.butter.color)
            }
        }
        let after = TK.io(t, 2.45, 3.0) * live
        pen.text("Thanks!", CGPoint(x: x0, y: TK.lerp(win.minY + 116, win.minY + 84, after)), size: 10, color: pen.ink.ink2)

        // The voice pill.
        let vp = TK.span(t, 1.3, 3.0, fade: 0.25) * live
        if vp > 0.01 {
            let r = CGRect(x: 236, y: 140, width: 104, height: 30)
            let q = pen.opacity(vp)
            q.shadow(r, radius: 15)
            q.fill(r, radius: 15, pen.ink.surface)
            q.stroke(r, radius: 15, pen.ink.hairline)
            let talking = t > 1.45 && t < 2.35
            for i in 0..<5 {
                let base = [0.45, 0.85, 0.6, 1.0, 0.5][i]
                let wob = talking ? 0.55 + 0.45 * sin(t * (9 + Double(i)) + Double(i)) : 0.3
                let h = CGFloat(max(0.2, base * wob)) * 13
                q.fill(CGRect(x: r.minX + 12 + CGFloat(i) * 4, y: r.midY - h / 2, width: 2.2, height: h), radius: 1.1, pen.ink.accent)
            }
            let said = TK.out(t, 1.55, 1.9)
            q.opacity(said).text("\u{201C}shorter\u{201D}", CGPoint(x: r.minX + 40, y: r.midY), size: 10.5, weight: .semibold)
        }
        // What changed.
        let done = TK.pop(t, 3.05, 3.4) * live
        if done > 0.01 {
            let r = CGRect(x: 250, y: 148, width: 92, height: 22)
            let q = pen.opacity(min(1, done))
            q.fill(r, radius: 11, OmiCursorStyle.mint.color.opacity(0.22))
            q.symbol("checkmark", CGPoint(x: r.minX + 12, y: r.midY), size: 7.5, weight: .bold,
                     color: OmiCursorStyle.ink(on: OmiCursorStyle.mint).color)
            q.text("27 words to 7", CGPoint(x: r.minX + 21, y: r.midY), size: 8.5, weight: .medium,
                   color: OmiCursorStyle.ink(on: OmiCursorStyle.mint).color)
        }
    }

    // MARK: - Promise tracker: "I'll send it tonight" becomes a reminder

    static func promiseTracker(_ pen: Pen, _ t: Double) {
        let live = 1 - TK.lin(t, 4.95, 5.35)
        let chat = CGRect(x: 15, y: 16, width: 206, height: 186)
        pen.window(chat, title: "Rahul")
        // Incoming.
        let inc = CGRect(x: chat.minX + 10, y: chat.minY + 30, width: 128, height: 22)
        pen.fill(inc, radius: 11, pen.ink.soft)
        pen.text("Can you send the deck?", CGPoint(x: inc.minX + 10, y: inc.midY), size: 8.5, color: pen.ink.ink2)
        // Yours.
        let k = TK.pop(t, 0.45, 0.8) * live
        let mine = CGRect(x: chat.maxX - 10 - 136, y: chat.minY + 62, width: 136, height: 22)
        if k > 0.01 {
            let q = pen.opacity(min(1, k))
            q.fill(mine.offsetBy(dx: 0, dy: 6 * CGFloat(1 - k)), radius: 11, OmiCursorStyle.sky.color.opacity(0.35))
            q.text("Sure, I'll send it tonight", CGPoint(x: mine.minX + 10, y: mine.midY + 6 * CGFloat(1 - k)), size: 8.5,
                   color: OmiCursorStyle.ink(on: OmiCursorStyle.sky).color)
        }
        // The promise gets noticed.
        let phrase = CGRect(x: mine.minX + 33, y: mine.maxY - 5, width: 95, height: 1.6)
        let mark = TK.out(t, 1.25, 1.75) * live
        pen.fill(CGRect(x: phrase.minX, y: phrase.minY, width: phrase.width * mark, height: phrase.height), radius: 0.8,
                 OmiCursorStyle.butter.color.omiMix(with: .orange, by: 0.25))
        let noticed = TK.span(t, 1.55, 2.6, fade: 0.2) * live
        if noticed > 0.01 {
            let tag = CGRect(x: mine.minX + 18, y: mine.maxY + 6, width: 92, height: 16)
            let q = pen.opacity(noticed)
            q.fill(tag, radius: 8, pen.ink.surface)
            q.stroke(tag, radius: 8, pen.ink.hairline)
            q.omiMark(CGPoint(x: tag.minX + 10, y: tag.midY), height: 7, color: pen.ink.ink)
            q.text("Promise noticed", CGPoint(x: tag.minX + 18, y: tag.midY), size: 7.5, weight: .medium, color: pen.ink.ink2)
        }
        // More chat underneath, for life.
        let later = TK.pop(t, 3.4, 3.7) * live
        if later > 0.01 {
            let r = CGRect(x: chat.minX + 10, y: chat.minY + 118, width: 76, height: 22)
            pen.opacity(min(1, later)).fill(r, radius: 11, pen.ink.soft)
            pen.opacity(min(1, later)).text("Thank you!", CGPoint(x: r.minX + 10, y: r.midY), size: 8.5, color: pen.ink.ink2)
        }

        // It flies across and becomes a reminder.
        let fly = TK.io(t, 2.0, 2.75) * live
        let from = CGPoint(x: phrase.midX, y: phrase.minY), to = CGPoint(x: 312, y: 92)
        if fly > 0.01, fly < 0.99 {
            let p = TK.curve(from, CGPoint(x: 268, y: 30), to, fly)
            pen.circle(p, 4.5, OmiCursorStyle.butter.color)
            for i in 1...4 {
                let q = TK.curve(from, CGPoint(x: 268, y: 30), to, max(0, fly - Double(i) * 0.05))
                pen.circle(q, 4.5 - CGFloat(i) * 0.8, OmiCursorStyle.butter.color.opacity(0.5 - Double(i) * 0.1))
            }
        }
        let card = TK.pop(t, 2.65, 3.05) * live
        if card > 0.01 {
            let r = CGRect(x: 236, y: 58, width: 152, height: 92)
            var c = pen.ctx
            c.translateBy(x: r.midX, y: r.midY)
            c.scaleBy(x: 0.8 + 0.2 * card, y: 0.8 + 0.2 * card)
            c.translateBy(x: -r.midX, y: -r.midY)
            c.opacity = min(1, card) * live
            let q = Pen(ctx: c, ink: pen.ink)
            q.shadow(r, radius: 12)
            q.fill(r, radius: 12, pen.ink.surface)
            q.stroke(r, radius: 12, pen.ink.hairline)
            let ring = TK.span(t, 3.2, 4.0, fade: 0.3)
            let icon = CGRect(x: r.minX + 12, y: r.minY + 12, width: 22, height: 22)
            q.fill(icon, radius: 6, OmiCursorStyle.butter.color.opacity(0.45))
            var bell = q
            bell.ctx.translateBy(x: icon.midX, y: icon.midY)
            bell.ctx.rotate(by: .degrees(14 * sin(t * 18) * ring))
            bell.symbol("bell.fill", .zero, size: 10, color: OmiCursorStyle.ink(on: OmiCursorStyle.butter).color)
            q.text("REMINDER", CGPoint(x: icon.maxX + 8, y: icon.midY), size: 7, weight: .semibold, color: pen.ink.ink3)
            q.text("Send the deck to Rahul", CGPoint(x: r.minX + 12, y: r.minY + 51), size: 9.5, weight: .semibold)
            q.symbol("clock", CGPoint(x: r.minX + 17, y: r.minY + 71), size: 7.5, color: pen.ink.ink3)
            q.text("Tonight, 9:00 PM", CGPoint(x: r.minX + 25, y: r.minY + 71), size: 8, color: pen.ink.ink3)
        }
    }

    // MARK: - Android phone: your phone, right on your Mac

    static func androidPhone(_ pen: Pen, _ t: Double) {
        let live = 1 - TK.lin(t, 5.15, 5.55)
        let phone = CGRect(x: 30, y: 24, width: 86, height: 172)
        let win = CGRect(x: 166, y: 14, width: 220, height: 192)
        func screen(_ q: Pen, _ r: CGRect, notify: Double, reply: Double) {
            q.fill(r, radius: r.width * 0.12, .clear)
            q.ctx.fill(Path(roundedRect: r, cornerRadius: r.width * 0.12, style: .continuous),
                       with: .linearGradient(Gradient(colors: [Color(hex: 0xCFE0FB), Color(hex: 0xF6D9E6)]),
                                             startPoint: CGPoint(x: r.minX, y: r.minY), endPoint: CGPoint(x: r.maxX, y: r.maxY)))
            let u = r.width / 80
            q.text("9:41", CGPoint(x: r.minX + 8 * u, y: r.minY + 8 * u), size: 6 * u, weight: .semibold, color: Color(hex: 0x1F1F1F))
            let colors: [RGB] = [OmiCursorStyle.sky, OmiCursorStyle.mint, OmiCursorStyle.butter, OmiCursorStyle.blush,
                                 OmiCursorStyle.coral, OmiCursorStyle.blue]
            let s = 12 * u
            for i in 0..<12 {
                let col = i % 4, row = i / 4
                let x = r.minX + 10 * u + CGFloat(col) * 16 * u, y = r.minY + 68 * u + CGFloat(row) * 19 * u
                q.fill(CGRect(x: x, y: y, width: s, height: s), radius: 3.5 * u, colors[(i * 5) % colors.count].color.opacity(0.85))
            }
            // The dock.
            q.fill(CGRect(x: r.minX + 5 * u, y: r.maxY - 26 * u, width: r.width - 10 * u, height: 20 * u), radius: 8 * u,
                   Color.white.opacity(0.45))
            for col in 0..<4 {
                let x = r.minX + 10 * u + CGFloat(col) * 16 * u
                q.fill(CGRect(x: x, y: r.maxY - 22 * u, width: s, height: s), radius: 3.5 * u,
                       colors[(col * 2 + 1) % colors.count].color.opacity(0.9))
            }
            if notify > 0.01 {
                let n = CGRect(x: r.minX + 5 * u, y: r.minY + (14 + 6 * CGFloat(notify)) * u - 10 * u * CGFloat(1 - notify),
                               width: r.width - 10 * u, height: 22 * u)
                let qq = q.opacity(min(1, notify))
                qq.fill(n, radius: 6 * u, Color.white.opacity(0.95))
                qq.circle(CGPoint(x: n.minX + 8 * u, y: n.midY), 4 * u, OmiCursorStyle.mint.color)
                qq.text("Rahul", CGPoint(x: n.minX + 15 * u, y: n.minY + 7 * u), size: 5.5 * u, weight: .semibold, color: Color(hex: 0x1F1F1F))
                qq.text("Running 10 min late", CGPoint(x: n.minX + 15 * u, y: n.minY + 15 * u), size: 5 * u, color: Color(hex: 0x555555))
            }
            if reply > 0.01 {
                let b = CGRect(x: r.maxX - 5 * u - 44 * u * CGFloat(reply), y: r.minY + 46 * u, width: 44 * u * CGFloat(reply), height: 13 * u)
                q.opacity(min(1, reply)).fill(b, radius: 6.5 * u, OmiCursorStyle.sky.color)
                if reply > 0.8 {
                    q.text("On my way", CGPoint(x: b.midX, y: b.midY), size: 5.5 * u, weight: .medium,
                           color: OmiCursorStyle.ink(on: OmiCursorStyle.sky).color, anchor: .center)
                }
            }
        }
        let notify = TK.pop(t, 2.3, 2.65) * live
        let reply = TK.pop(t, 3.95, 4.3) * live
        // The phone.
        pen.shadow(phone, radius: 16)
        pen.fill(phone, radius: 16, Color(hex: 0x23242B))
        screen(pen, phone.insetBy(dx: 4, dy: 4), notify: notify, reply: reply)
        pen.circle(CGPoint(x: phone.midX, y: phone.minY + 9), 2, Color(hex: 0x0E0F12))

        // Link between phone and Mac: little dots travelling.
        let link = TK.span(t, 0.4, 5.1, fade: 0.4) * live
        for i in 0..<6 {
            let k = ((t * 0.9) + Double(i) / 6).truncatingRemainder(dividingBy: 1)
            let p = TK.curve(CGPoint(x: phone.maxX + 4, y: phone.midY), CGPoint(x: 141, y: 84), CGPoint(x: win.minX - 4, y: phone.midY), k)
            pen.opacity(link * sin(k * .pi)).circle(p, 2.2, pen.ink.accent)
        }

        // The Mac window with the mirrored phone.
        pen.window(win, title: "Your phone")
        let show = TK.out(t, 1.0, 1.7) * live
        if show > 0.01 {
            let full = CGRect(x: win.midX - 40, y: win.minY + 24, width: 80, height: 160)
            var c = pen.ctx
            c.translateBy(x: full.midX, y: full.midY)
            c.scaleBy(x: 0.6 + 0.4 * show, y: 0.6 + 0.4 * show)
            c.translateBy(x: -full.midX, y: -full.midY)
            c.opacity = show
            let q = Pen(ctx: c, ink: pen.ink)
            q.fill(full.insetBy(dx: -3, dy: -3), radius: 13, Color(hex: 0x23242B))
            screen(q, full, notify: notify, reply: reply)
        } else {
            pen.text("Connecting\u{2026}", CGPoint(x: win.midX, y: win.midY), size: 9, color: pen.ink.ink3, anchor: .center)
        }
        // Omi's cursor taps the notification on the Mac.
        let track = CursorTrack(stops: [
            .init(t: 2.6, p: CGPoint(x: win.maxX - 30, y: win.maxY - 30)),
            .init(t: 3.45, p: CGPoint(x: win.midX + 4, y: win.minY + 54), click: true),
            .init(t: 4.4, p: CGPoint(x: win.midX + 26, y: win.minY + 100)),
        ], travel: 0.55)
        let ca = TK.out(t, 2.6, 2.9) * live
        track.drawRipples(pen.ctx, t: t, tint: OmiCursorStyle.sky, scale: 0.66)
        OmiCursorStyle.draw(pen.ctx, tip: track.point(t), tint: OmiCursorStyle.sky, label: "Omi", scale: 0.66, opacity: ca)
    }

    // MARK: - Overnight autopilot: moon, jobs ticking, sunrise, Ready

    static func autopilot(_ pen: Pen, _ t: Double, canvas: CGSize, scale: CGFloat) {
        let dawn = TK.io(t, 3.4, 4.5) * (1 - TK.io(t, 5.4, 6.0))
        let night = RGB(hex: 0x1B1E3D), nightLow = RGB(hex: 0x3B3566)
        let day = RGB(hex: 0xFFE3C8), dayLow = RGB(hex: 0xFFF4E8)
        // Sky fills the whole canvas (drawn before the stage transform would clip it).
        var sky = pen.ctx
        sky.scaleBy(x: 1 / scale, y: 1 / scale)
        let full = CGRect(x: -canvas.width, y: -canvas.height, width: canvas.width * 3, height: canvas.height * 3)
        sky.fill(Path(full), with: .linearGradient(Gradient(colors: [night.mix(day, dawn).color, nightLow.mix(dayLow, dawn).color]),
                                                   startPoint: CGPoint(x: 0, y: 0), endPoint: CGPoint(x: 0, y: canvas.height)))
        // Stars.
        let starA = 1 - dawn
        if starA > 0.01 {
            let stars: [(CGFloat, CGFloat, Double)] = [(30, 30, 0), (80, 70, 1.3), (140, 22, 2.1), (210, 46, 0.7), (262, 18, 1.8),
                                                       (300, 60, 2.6), (350, 28, 0.4), (372, 84, 1.1), (24, 110, 2.9), (112, 124, 0.9)]
            for (x, y, ph) in stars {
                let tw = 0.45 + 0.55 * (0.5 + 0.5 * sin(t * 2.4 + ph * 2))
                pen.opacity(starA * tw).circle(CGPoint(x: x, y: y), 1.2, .white)
            }
        }
        // Moon sets.
        let moonY = 46 + 50 * CGFloat(TK.io(t, 3.0, 4.4) - TK.io(t, 5.4, 6.0))
        let moonA = 1 - TK.lin(t, 3.4, 4.2) + TK.lin(t, 5.5, 6.0)
        if moonA > 0.01 {
            var m = pen.ctx
            m.opacity = moonA
            m.addFilter(.shadow(color: Color(hex: 0xFFF3C4).opacity(0.5), radius: 10))
            var moon = Path(ellipseIn: CGRect(x: 44, y: moonY - 16, width: 32, height: 32))
            moon = moon.subtracting(Path(ellipseIn: CGRect(x: 54, y: moonY - 22, width: 30, height: 30)))
            m.fill(moon, with: .color(Color(hex: 0xFFF3C4)))
        }
        // Sun rises.
        let sunY = TK.lerp(250, 168, TK.out(t, 3.6, 4.7)) + TK.lerp(0, 90, TK.io(t, 5.4, 6.0))
        if dawn > 0.01 {
            var s = pen.ctx
            s.opacity = dawn
            s.fill(Path(ellipseIn: CGRect(x: 330 - 52, y: sunY - 52, width: 104, height: 104)),
                   with: .radialGradient(Gradient(colors: [Color(hex: 0xFFC46B).opacity(0.55), Color(hex: 0xFFC46B).opacity(0)]),
                                         center: CGPoint(x: 330, y: sunY), startRadius: 10, endRadius: 52))
            s.fill(Path(ellipseIn: CGRect(x: 330 - 20, y: sunY - 20, width: 40, height: 40)), with: .color(Color(hex: 0xFFB547)))
        }
        // The job card.
        let card = CGRect(x: 112, y: 36, width: 176, height: 118)
        let glass = Color.white.opacity(0.10 + 0.78 * dawn)
        var c = pen.ctx
        c.addFilter(.shadow(color: .black.opacity(0.10 + 0.05 * dawn), radius: 10, y: 6))
        c.fill(Path(roundedRect: card, cornerRadius: 14, style: .continuous), with: .color(glass))
        pen.stroke(card, radius: 14, Color.white.opacity(0.16 * (1 - dawn) + 0.6 * dawn))
        let inkTop = RGB(hex: 0xF3F2EE).mix(RGB(hex: 0x1F1F1F), dawn)
        let inkSub = RGB(hex: 0xB9B6D6).mix(RGB(hex: 0x6B6B6B), dawn)
        let jobs = ["Summarize 42 emails", "Draft the weekly report", "Back up your photos"]
        let doneAt = [1.1, 2.0, 2.9]
        let reset = 1 - TK.lin(t, 5.5, 5.8)
        let doneCount = reset > 0.5 ? doneAt.filter { t >= $0 }.count : 0
        pen.text(dawn > 0.5 ? "Done while you slept" : "Working overnight", CGPoint(x: card.minX + 14, y: card.minY + 18), size: 9.5,
                 weight: .semibold, color: inkTop.color)
        pen.text("\(doneCount) of 3", CGPoint(x: card.maxX - 14, y: card.minY + 18), size: 8, weight: .medium, color: inkSub.color,
                 anchor: .trailing)
        for (i, j) in jobs.enumerated() {
            let y = card.minY + 44 + CGFloat(i) * 25
            let center = CGPoint(x: card.minX + 20, y: y)
            let done = TK.pop(t, doneAt[i], doneAt[i] + 0.3) * reset
            if done > 0.01 {
                pen.circle(center, 6.5 * CGFloat(min(1.15, done)), Color(hex: 0x4ADE80).omiMix(with: Color(hex: 0x16A34A), by: dawn))
                pen.symbol("checkmark", center, size: 6.5, weight: .bold, color: .white)
            } else {
                // A small spinner.
                var arc = Path()
                let a0 = Angle.radians(t * 6)
                arc.addArc(center: center, radius: 5.5, startAngle: a0, endAngle: a0 + .degrees(260), clockwise: false)
                pen.ctx.stroke(arc, with: .color(inkSub.color), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
            }
            pen.text(j, CGPoint(x: card.minX + 34, y: y), size: 9, color: (done > 0.5 ? inkTop : inkSub).color)
        }
        // Ready.
        let ready = TK.pop(t, 4.45, 4.8) * (1 - TK.lin(t, 5.4, 5.7))
        if ready > 0.01 {
            let r = CGRect(x: 200 - 56, y: 166, width: 112, height: 26)
            var cc = pen.ctx
            cc.translateBy(x: r.midX, y: r.midY)
            cc.scaleBy(x: 0.7 + 0.3 * ready, y: 0.7 + 0.3 * ready)
            cc.translateBy(x: -r.midX, y: -r.midY)
            cc.opacity = min(1, ready)
            let q = Pen(ctx: cc, ink: TeaserInk(dark: false))
            q.shadow(r, radius: 13)
            q.fill(r, radius: 13, .white)
            q.circle(CGPoint(x: r.minX + 15, y: r.midY), 6.5, Color(hex: 0x16A34A))
            q.symbol("checkmark", CGPoint(x: r.minX + 15, y: r.midY), size: 6.5, weight: .bold, color: .white)
            q.text("Ready · 7:00 AM", CGPoint(x: r.minX + 27, y: r.midY), size: 9.5, weight: .semibold, color: Color(hex: 0x1F1F1F))
        }
    }

    // MARK: - Meeting agent: Omi in the call, taking notes

    static func meetingAgent(_ pen: Pen, _ t: Double) {
        let live = 1 - TK.lin(t, 5.15, 5.55)
        let win = CGRect(x: 15, y: 14, width: 238, height: 192)
        var dark = pen.ctx
        dark.addFilter(.shadow(color: .black.opacity(0.2), radius: 10, y: 6))
        dark.fill(Path(roundedRect: win, cornerRadius: 12, style: .continuous), with: .color(Color(hex: 0x1C1D23)))
        let tiles = [CGRect(x: win.minX + 8, y: win.minY + 8, width: 107, height: 74),
                     CGRect(x: win.minX + 123, y: win.minY + 8, width: 107, height: 74),
                     CGRect(x: win.minX + 8, y: win.minY + 90, width: 107, height: 74),
                     CGRect(x: win.minX + 123, y: win.minY + 90, width: 107, height: 74)]
        let people: [(String, String, RGB)] = [("R", "Rahul", OmiCursorStyle.sky), ("A", "Ananya", OmiCursorStyle.blush),
                                               ("M", "Meera", OmiCursorStyle.mint)]
        let speaker = Int(t / 1.4) % 3
        for (i, r) in tiles.enumerated() {
            pen.fill(r, radius: 8, Color(hex: 0x2A2B33))
            if i < 3 {
                let p = people[i]
                let c = CGPoint(x: r.midX, y: r.midY - 4)
                if i == speaker {
                    let pulse = 0.5 + 0.5 * sin(t * 7)
                    pen.circle(c, 21 + 2 * CGFloat(pulse), p.2.color.opacity(0.25))
                    pen.stroke(r, radius: 8, p.2.color.opacity(0.9), width: 1.5)
                }
                pen.circle(c, 17, p.2.color)
                pen.text(p.0, c, size: 13, weight: .semibold, color: OmiCursorStyle.ink(on: p.2).color, anchor: .center)
                pen.text(p.1, CGPoint(x: r.minX + 7, y: r.maxY - 8), size: 7, weight: .medium, color: .white.opacity(0.8))
            } else {
                pen.fill(r.insetBy(dx: 0, dy: 0), radius: 8, Color(hex: 0x2F3140))
                pen.circle(CGPoint(x: r.midX, y: r.midY - 4), 17, Color(hex: 0xF3F2EE))
                pen.omiMark(CGPoint(x: r.midX, y: r.midY - 4), height: 13, color: Color(hex: 0x1F1F1F), t: t)
                pen.text("Omi", CGPoint(x: r.minX + 7, y: r.maxY - 8), size: 7, weight: .medium, color: .white.opacity(0.8))
                let rec = 0.6 + 0.4 * sin(t * 4)
                pen.circle(CGPoint(x: r.maxX - 34, y: r.maxY - 8), 2.6, pen.ink.red.opacity(rec))
                pen.text("Notes", CGPoint(x: r.maxX - 28, y: r.maxY - 8), size: 7, weight: .medium, color: .white.opacity(0.8))
            }
        }
        // Call controls.
        for (i, hex) in [UInt32(0x3A3B44), 0x3A3B44, 0xE5484D].enumerated() {
            pen.circle(CGPoint(x: win.midX - 18 + CGFloat(i) * 18, y: win.maxY - 13), 6, Color(hex: hex))
        }

        // The notes, typed live.
        let notes = CGRect(x: 263, y: 14, width: 124, height: 192)
        pen.shadow(notes, radius: 12)
        pen.fill(notes, radius: 12, pen.ink.surface)
        pen.stroke(notes, radius: 12, pen.ink.hairline)
        pen.omiMark(CGPoint(x: notes.minX + 16, y: notes.minY + 17), height: 9, color: pen.ink.ink)
        pen.text("Live notes", CGPoint(x: notes.minX + 26, y: notes.minY + 17), size: 9, weight: .semibold)
        let items = ["Launch moves to 12 Dec", "Rahul owns pricing", "Ananya: new deck", "Recap goes out tonight"]
        for (i, s) in items.enumerated() {
            let a = 0.7 + Double(i) * 1.0
            let k = TK.lin(t, a, a + 0.7) * live
            guard k > 0 else { continue }
            let y = notes.minY + 42 + CGFloat(i) * 30
            let shown = String(s.prefix(Int((Double(s.count) * k).rounded())))
            pen.circle(CGPoint(x: notes.minX + 13, y: y), 2.2, pen.ink.accent)
            pen.text(shown, CGPoint(x: notes.minX + 21, y: y), size: 8, color: pen.ink.ink2)
            if k < 1 {
                let text = pen.ctx.resolve(Text(shown).font(Paper.ui(8)))
                let w = text.measure(in: CGSize(width: 200, height: 20)).width
                pen.fill(CGRect(x: notes.minX + 22 + w, y: y - 5, width: 1.2, height: 10), radius: 0.6, pen.ink.accent)
            }
        }
        let ask = TK.pop(t, 4.4, 4.75) * live
        if ask > 0.01 {
            let r = CGRect(x: notes.minX + 8, y: notes.maxY - 30, width: notes.width - 16, height: 20)
            pen.opacity(min(1, ask)).fill(r, radius: 10, pen.ink.accent.opacity(0.12))
            pen.opacity(min(1, ask)).text("Ask: what did we decide?", CGPoint(x: r.midX, y: r.midY), size: 7.5, weight: .medium,
                                          color: pen.ink.accent, anchor: .center)
        }
    }

    // MARK: - Unknown id: a calm shimmer, so a new server teaser never shows a blank stage

    static func placeholder(_ pen: Pen, _ t: Double) {
        let c = CGPoint(x: 200, y: 110)
        for i in 0..<3 {
            let k = (t / 2.4 + Double(i) / 3).truncatingRemainder(dividingBy: 1)
            pen.opacity(1 - k).circle(c, 16 + 70 * CGFloat(k), pen.ink.accent.opacity(0.12))
        }
        pen.omiMark(c, height: 22, color: pen.ink.ink, t: t)
    }
}
