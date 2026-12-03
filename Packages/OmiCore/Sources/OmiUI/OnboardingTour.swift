import SwiftUI

// Setup's "What you can do": four pages, one at a time (Next / Back), each a looping scene in the right-hand hero
// (330×400) drawn with the coming-soon teaser kit. 1 Dictation, 2 Omi does it, 3 Meetings, 4 Premium.

enum TourCopy {
    static let pages = 4

    static func title(_ page: Int, assistant a: String) -> String {
        switch page {
        case 0: "Talk, and it types"
        case 1: "Just ask \(a)"
        case 2: "Meetings, remembered"
        default: "Premium does the heavy lifting"
        }
    }

    static func body(_ page: Int, assistant a: String) -> String {
        switch page {
        case 0: "Hold \u{2303} Control and speak in any app. Nument writes it clean, in English or Hinglish."
        case 1: "Tap \u{2325} Option and say what you need. \(a) opens apps, moves files, reads your mail and calendar, and plays music."
        case 2: "Nument takes notes while you talk, and answers questions about any meeting later."
        default: "WhatsApp, live answers from the web, and \(a) working your apps with its own cursor. Free for 7 days while we launch."
        }
    }

    /// What the guide voice says on the tour (one line for all four pages).
    static func line(assistant a: String) -> String { "Here is what I can do. Four quick screens." }
}

/// Four dots, the current one long.
struct TourDots: View {
    let page: Int
    var body: some View {
        HStack(spacing: 6) {
            ForEach(0..<TourCopy.pages, id: \.self) { i in
                Capsule().fill(i == page ? Paper.ink : Paper.ink4.opacity(0.5))
                    .frame(width: i == page ? 18 : 6, height: 6)
            }
        }
        .animation(.spring(duration: 0.35, bounce: 0.2), value: page)
        .accessibilityLabel("Page \(page + 1) of \(TourCopy.pages)")
    }
}

/// The hero scene for a tour page: loops at 60 fps, or draws one frame at `t` (snapshots, Reduce Motion).
struct TourScene: View {
    let page: Int
    var t: Double?
    @State private var start = Date()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let t {
            canvas(t)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 60, paused: reduceMotion)) { tl in
                canvas(reduceMotion ? TourScenes.poster(page) : tl.date.timeIntervalSince(start))
            }
        }
    }

    private func canvas(_ t: Double) -> some View {
        Canvas(rendersAsynchronously: false) { ctx, size in TourScenes.draw(page, t: t, in: ctx, size: size) }
            .accessibilityHidden(true)
    }
}

enum TourScenes {
    static let stage = CGSize(width: 330, height: 400)
    static func period(_ page: Int) -> Double { [6.0, 6.4, 6.6, 6.4][min(page, 3)] }
    static func poster(_ page: Int) -> Double { [4.5, 4.3, 4.8, 3.9][min(page, 3)] }

    static func draw(_ page: Int, t: Double, in ctx: GraphicsContext, size: CGSize) {
        var c = ctx
        let ink = TeaserInk(dark: false)
        c.fill(Path(CGRect(origin: .zero, size: size)),
               with: .linearGradient(Gradient(colors: [ink.stageTop, ink.stageBottom]), startPoint: .zero,
                                     endPoint: CGPoint(x: size.width, y: size.height)))
        let s = min(size.width / stage.width, size.height / stage.height)
        c.translateBy(x: (size.width - stage.width * s) / 2, y: (size.height - stage.height * s) / 2)
        c.scaleBy(x: s, y: s)
        let pen = Pen(ctx: c, ink: ink)
        let t = t.truncatingRemainder(dividingBy: period(page))
        switch page {
        case 0: dictate(pen, t)
        case 1: omiDoes(pen, t)
        case 2: meetings(pen, t)
        default: premium(pen, t)
        }
    }

    /// Words appearing one by one from `x`, wrapping at `maxX`; returns the end point.
    @discardableResult
    static func words(_ pen: Pen, _ ws: [String], x: CGFloat, y: CGFloat, maxX: CGFloat, size: CGFloat, t: Double,
                      from t0: Double, every dt: Double, color: Color? = nil, weight: Paper.Weight = .regular,
                      lineHeight: CGFloat = 15) -> CGPoint {
        var px = x, py = y
        for (i, w) in ws.enumerated() {
            let k = TK.out(t, t0 + Double(i) * dt, t0 + Double(i) * dt + 0.22)
            let text = pen.ctx.resolve(Text(w).font(Paper.ui(size, weight)).foregroundStyle(color ?? pen.ink.ink))
            let width = text.measure(in: CGSize(width: 300, height: 40)).width
            if px + width > maxX { px = x; py += lineHeight }
            guard k > 0 else { return CGPoint(x: px, y: py) }
            var c = pen.ctx
            c.opacity *= k
            c.draw(text, at: CGPoint(x: px, y: py + 3 * CGFloat(1 - k)), anchor: .leading)
            px += width + size * 0.28
        }
        return CGPoint(x: px, y: py)
    }

    static func chip(_ pen: Pen, _ label: String, symbol: String, center: CGPoint, tint: RGB, alpha: Double = 1) {
        let q = pen.opacity(alpha)
        let text = q.ctx.resolve(Text(label).font(Paper.ui(9.5, .medium)).foregroundStyle(OmiCursorStyle.ink(on: tint).color))
        let w = text.measure(in: CGSize(width: 300, height: 30)).width + 34
        let r = CGRect(x: center.x - w / 2, y: center.y - 11, width: w, height: 22)
        q.fill(r, radius: 11, tint.color.opacity(0.28))
        q.symbol(symbol, CGPoint(x: r.minX + 13, y: r.midY), size: 8.5, color: OmiCursorStyle.ink(on: tint).color)
        q.ctx.draw(text, at: CGPoint(x: r.minX + 23, y: r.midY), anchor: .leading)
    }

    // MARK: 1. Dictation: hold Control, speak, the words land in the message and send

    static func dictate(_ pen: Pen, _ t: Double) {
        let fade = 1 - TK.lin(t, 5.6, 5.95)
        let win = CGRect(x: 24, y: 34, width: 282, height: 222)
        pen.window(win, title: "Messages \u{00B7} Rahul")
        // Their message.
        let theirs = CGRect(x: win.minX + 14, y: win.minY + 34, width: 150, height: 28)
        pen.fill(theirs, radius: 12, pen.ink.soft)
        pen.text("Joining the 4 pm call?", CGPoint(x: theirs.minX + 11, y: theirs.midY), size: 9.5)
        // Compose field.
        let field = CGRect(x: win.minX + 12, y: win.maxY - 40, width: win.width - 24, height: 28)
        pen.fill(field, radius: 14, pen.ink.soft)
        let said = ["Yes,", "running", "ten", "minutes", "late.", "Start", "without", "me."]
        let sent = TK.out(t, 3.55, 3.9)
        if sent < 1 {
            words(pen.opacity((1 - sent) * fade), said, x: field.minX + 12, y: field.midY, maxX: field.maxX - 10, size: 9.5,
                  t: t, from: 0.7, every: 0.3)
        }
        // Sent bubble.
        if sent > 0 {
            let b = CGRect(x: win.maxX - 14 - 196, y: win.minY + 76 + 30 * CGFloat(1 - sent), width: 196, height: 44)
            let q = pen.opacity(sent * fade)
            q.fill(b, radius: 13, pen.ink.accent)
            q.text("Yes, running ten minutes late.", CGPoint(x: b.minX + 11, y: b.minY + 15), size: 9.5, color: .white)
            q.text("Start without me.", CGPoint(x: b.minX + 11, y: b.minY + 30), size: 9.5, color: .white)
            q.text("Delivered", CGPoint(x: b.maxX, y: b.maxY + 9), size: 7.5, color: pen.ink.ink4, anchor: .trailing)
        }
        // The key and the live bars.
        let held = t > 0.35 && t < 3.3
        let press = held ? 1.0 : 0.0
        let key = CGRect(x: 92, y: 292, width: 84, height: 50).offsetBy(dx: 0, dy: CGFloat(press) * 2)
        pen.shadow(key, radius: 11, strength: held ? 0.4 : 1)
        pen.fill(key, radius: 11, held ? pen.ink.accent.opacity(0.12) : pen.ink.surface)
        pen.stroke(key, radius: 11, held ? pen.ink.accent : pen.ink.hairline, width: held ? 1.5 : 1)
        pen.text("\u{2303}", CGPoint(x: key.maxX - 13, y: key.minY + 13), size: 12, weight: .medium, color: held ? pen.ink.accent : pen.ink.ink2, anchor: .center)
        pen.text("control", CGPoint(x: key.minX + 10, y: key.maxY - 12), size: 9, weight: .medium, color: held ? pen.ink.accent : pen.ink.ink2)
        let pill = CGRect(x: 192, y: 300, width: 64, height: 34)
        pen.shadow(pill, radius: 17)
        pen.fill(pill, radius: 17, pen.ink.surface)
        for i in 0..<7 {
            let base = [0.4, 0.8, 0.55, 1.0, 0.65, 0.85, 0.45][i]
            let wob = held ? 0.5 + 0.5 * sin(t * (9 + Double(i)) + Double(i) * 1.4) : 0.18
            let h = CGFloat(max(0.15, base * wob)) * 18
            pen.fill(CGRect(x: pill.minX + 14 + CGFloat(i) * 5.5, y: pill.midY - h / 2, width: 2.6, height: h), radius: 1.3,
                     held ? pen.ink.accent : pen.ink.ink4)
        }
        chip(pen, "Every app \u{00B7} English and Hinglish", symbol: "checkmark", center: CGPoint(x: 165, y: 372),
             tint: OmiCursorStyle.mint, alpha: TK.out(t, 4.0, 4.4) * fade)
    }

    // MARK: 2. Omi does it: the ask, the steps, the file lands in Documents

    static func omiDoes(_ pen: Pen, _ t: Double) {
        let fade = 1 - TK.lin(t, 6.0, 6.35)
        let p = pen.opacity(fade)
        // The ask.
        let ask = CGRect(x: 24, y: 30, width: 282, height: 58)
        p.shadow(ask, radius: 16)
        p.fill(ask, radius: 16, pen.ink.surface)
        p.omiMark(CGPoint(x: ask.minX + 22, y: ask.minY + 20), height: 12, color: pen.ink.accent, t: t < 1.6 ? t : nil)
        words(p, ["Move", "the", "October", "invoice", "to", "Documents"], x: ask.minX + 38, y: ask.minY + 20,
              maxX: ask.maxX - 14, size: 10.5, t: t, from: 0.2, every: 0.2, weight: .medium)
        p.text("You said", CGPoint(x: ask.minX + 38, y: ask.maxY - 15), size: 8, color: pen.ink.ink4)
        // Steps.
        let card = CGRect(x: 24, y: 104, width: 282, height: 112)
        let ca = TK.out(t, 1.4, 1.7)
        let q = p.opacity(ca)
        q.shadow(card, radius: 14)
        q.fill(card, radius: 14, pen.ink.surface)
        let steps = [("Found invoice-oct.pdf in Downloads", 1.7), ("Moved it to Documents", 2.5), ("Done in 1.4 seconds", 3.2)]
        for (i, (label, at)) in steps.enumerated() {
            let y = card.minY + 24 + CGFloat(i) * 32
            let k = TK.out(t, at, at + 0.3)
            let r = q.opacity(max(0.25, k))
            let done = t > at + 0.25
            r.circle(CGPoint(x: card.minX + 22, y: y), 8, done ? pen.ink.green : pen.ink.placeholder)
            if done { r.symbol("checkmark", CGPoint(x: card.minX + 22, y: y), size: 7.5, weight: .bold, color: .white) }
            r.text(label, CGPoint(x: card.minX + 38, y: y), size: 10, weight: i == 2 ? .medium : .regular,
                   color: i == 2 ? pen.ink.green : pen.ink.ink)
        }
        // Documents window with the file arriving.
        let win = CGRect(x: 44, y: 236, width: 242, height: 128)
        p.window(win, title: "Documents")
        let names = ["Budget.xlsx", "Notes.pdf", "Deck.key"]
        for i in 0..<4 {
            let cx = win.minX + 34 + CGFloat(i) * 58, cy = win.minY + 62
            let isNew = i == 3
            let k = isNew ? TK.pop(t, 2.5, 2.9) : 1
            guard k > 0.01 else { continue }
            var c = p.ctx
            c.opacity *= min(1, k)
            c.translateBy(x: cx, y: cy); c.scaleBy(x: k, y: k); c.translateBy(x: -cx, y: -cy)
            let r = Pen(ctx: c, ink: pen.ink)
            let doc = CGRect(x: cx - 14, y: cy - 18, width: 28, height: 34)
            r.fill(doc, radius: 4, isNew ? Color(hex: 0xFDE7E8) : pen.ink.soft)
            r.stroke(doc, radius: 4, isNew ? pen.ink.red.opacity(0.5) : pen.ink.hairline)
            r.text(isNew ? "PDF" : "", CGPoint(x: cx, y: cy), size: 6.5, weight: .semibold, color: pen.ink.red, anchor: .center)
            r.text(isNew ? "invoice-oct" : names[i], CGPoint(x: cx, y: cy + 28), size: 7.5, color: isNew ? pen.ink.ink : pen.ink.ink3, anchor: .center)
            if isNew, t > 2.5 && t < 3.6 {
                OmiCursorStyle.ripple(c, at: CGPoint(x: cx, y: cy), tint: OmiCursorStyle.mint, age: t - 2.55)
            }
        }
        chip(pen, "Apps \u{00B7} files \u{00B7} mail \u{00B7} calendar \u{00B7} music", symbol: "checkmark",
             center: CGPoint(x: 165, y: 384), tint: OmiCursorStyle.sky, alpha: TK.out(t, 3.6, 4.0) * fade)
    }

    // MARK: 3. Meetings: live notes fill in, then a question about it is answered

    static func meetings(_ pen: Pen, _ t: Double) {
        let fade = 1 - TK.lin(t, 6.2, 6.55)
        let p = pen.opacity(fade)
        let win = CGRect(x: 24, y: 26, width: 282, height: 118)
        p.window(win, title: "Weekly sync")
        let people: [(String, RGB)] = [("R", OmiCursorStyle.sky), ("A", OmiCursorStyle.blush), ("M", OmiCursorStyle.mint)]
        for (i, (initial, tint)) in people.enumerated() {
            let tile = CGRect(x: win.minX + 12 + CGFloat(i) * 88, y: win.minY + 28, width: 82, height: 78)
            p.fill(tile, radius: 8, pen.ink.soft)
            let talking = Int(t / 1.1) % 3 == i && t < 3.4
            if talking { p.stroke(tile, radius: 8, OmiCursorStyle.mint.color, width: 2) }
            p.circle(CGPoint(x: tile.midX, y: tile.midY - 4), 15, tint.color)
            p.text(initial, CGPoint(x: tile.midX, y: tile.midY - 4), size: 11, weight: .semibold,
                   color: OmiCursorStyle.ink(on: tint).color, anchor: .center)
        }
        p.circle(CGPoint(x: win.maxX - 58, y: win.minY + 9), 3, pen.ink.red)
        p.text("Recording", CGPoint(x: win.maxX - 52, y: win.minY + 9), size: 7.5, weight: .medium, color: pen.ink.red)
        // Live notes.
        let notes = CGRect(x: 24, y: 158, width: 282, height: 112)
        p.shadow(notes, radius: 14)
        p.fill(notes, radius: 14, pen.ink.surface)
        p.omiMark(CGPoint(x: notes.minX + 18, y: notes.minY + 18), height: 9, color: pen.ink.accent, t: t < 3.4 ? t : nil)
        p.text("Live notes", CGPoint(x: notes.minX + 30, y: notes.minY + 18), size: 9.5, weight: .semibold)
        let lines = [("Launch moves to 12 Dec", 0.6), ("Rahul owns pricing", 1.5), ("Ananya sends the deck by Friday", 2.4)]
        for (i, (l, at)) in lines.enumerated() {
            let k = TK.out(t, at, at + 0.35)
            guard k > 0 else { continue }
            let q = p.opacity(k)
            let y = notes.minY + 44 + CGFloat(i) * 22
            q.circle(CGPoint(x: notes.minX + 20, y: y), 2.4, pen.ink.accent)
            q.text(l, CGPoint(x: notes.minX + 30 + 6 * CGFloat(1 - k), y: y), size: 10)
        }
        // Ask about it later.
        let qa = TK.out(t, 3.3, 3.6)
        if qa > 0 {
            let qr = CGRect(x: 24, y: 286, width: 282, height: 34)
            let q = p.opacity(qa)
            q.shadow(qr, radius: 17)
            q.fill(qr, radius: 17, pen.ink.surface)
            q.omiMark(CGPoint(x: qr.minX + 18, y: qr.midY), height: 9, color: pen.ink.ink)
            words(q, ["Who", "owns", "pricing?"], x: qr.minX + 32, y: qr.midY, maxX: qr.maxX, size: 10, t: t, from: 3.4, every: 0.18,
                  weight: .medium)
        }
        let ans = TK.pop(t, 4.25, 4.6)
        if ans > 0.01 {
            let ar = CGRect(x: 24, y: 330, width: 282, height: 44)
            var c = p.ctx
            c.opacity *= min(1, ans)
            c.translateBy(x: ar.minX, y: ar.minY); c.scaleBy(x: 0.85 + 0.15 * ans, y: 0.85 + 0.15 * ans); c.translateBy(x: -ar.minX, y: -ar.minY)
            let q = Pen(ctx: c, ink: pen.ink)
            q.fill(ar, radius: 14, pen.ink.accent)
            q.text("Rahul. He took pricing in today\u{2019}s weekly sync,", CGPoint(x: ar.minX + 14, y: ar.minY + 15), size: 9.5, color: .white)
            q.text("and shares numbers on Monday.", CGPoint(x: ar.minX + 14, y: ar.minY + 30), size: 9.5, color: .white)
        }
    }

    // MARK: 4. Premium: Omi's cursor replies on WhatsApp for you; the three big Premium features

    static func premium(_ pen: Pen, _ t: Double) {
        let fade = 1 - TK.lin(t, 6.0, 6.35)
        let p = pen.opacity(fade)
        // Badge.
        let badge = CGRect(x: 24, y: 14, width: 78, height: 22)
        p.fill(badge, radius: 11, pen.ink.accent.opacity(0.14))
        p.symbol("sparkles", CGPoint(x: badge.minX + 13, y: badge.midY), size: 8.5, color: pen.ink.accent)
        p.text("Premium", CGPoint(x: badge.minX + 23, y: badge.midY), size: 9.5, weight: .semibold, color: pen.ink.accent)
        // WhatsApp window.
        let win = CGRect(x: 24, y: 46, width: 282, height: 214)
        p.window(win, title: "WhatsApp")
        let list = CGRect(x: win.minX, y: win.minY + 19, width: 92, height: win.height - 19)
        p.ctx.fill(Path(CGRect(x: list.maxX, y: list.minY, width: 1, height: list.height)), with: .color(pen.ink.hairline))
        let chats: [(String, RGB)] = [("Rahul", OmiCursorStyle.sky), ("Mom", OmiCursorStyle.blush), ("Team", OmiCursorStyle.butter)]
        let opened = t > 1.05
        for (i, (name, tint)) in chats.enumerated() {
            let row = CGRect(x: list.minX + 4, y: list.minY + 6 + CGFloat(i) * 34, width: list.width - 8, height: 30)
            if i == 0 && opened { p.fill(row, radius: 7, pen.ink.accent.opacity(0.10)) }
            p.circle(CGPoint(x: row.minX + 14, y: row.midY), 9, tint.color)
            p.text(name, CGPoint(x: row.minX + 28, y: row.midY - 5), size: 8.5, weight: .medium)
            p.bar(row.minX + 28, row.midY + 6, 40, h: 4)
        }
        let pane = CGRect(x: list.maxX + 10, y: list.minY + 8, width: win.maxX - list.maxX - 20, height: list.height - 16)
        if opened {
            let b1 = CGRect(x: pane.minX, y: pane.minY + 4, width: 128, height: 26)
            p.fill(b1, radius: 11, pen.ink.soft)
            p.text("Where are you?", CGPoint(x: b1.minX + 10, y: b1.midY), size: 9)
        }
        let compose = CGRect(x: pane.minX, y: pane.maxY - 26, width: pane.width - 30, height: 24)
        p.fill(compose, radius: 12, pen.ink.soft)
        let sendBtn = CGPoint(x: pane.maxX - 12, y: compose.midY)
        p.circle(sendBtn, 11, OmiCursorStyle.mint.color)
        p.symbol("arrow.up", sendBtn, size: 8.5, weight: .bold, color: .white)
        let reply = ["On", "my", "way,", "10", "minutes."]
        let sent = TK.out(t, 3.55, 3.85)
        if sent < 1 {
            words(p.opacity(1 - sent), reply, x: compose.minX + 10, y: compose.midY, maxX: compose.maxX - 6, size: 9,
                  t: t, from: 2.0, every: 0.22)
        }
        if sent > 0 {
            let b2 = CGRect(x: pane.maxX - 120, y: pane.minY + 44 + 20 * CGFloat(1 - sent), width: 120, height: 26)
            let q = p.opacity(sent)
            q.fill(b2, radius: 11, OmiCursorStyle.mint.color.opacity(0.35))
            q.text("On my way, 10 minutes.", CGPoint(x: b2.minX + 10, y: b2.midY), size: 9)
        }
        // Omi's cursor.
        let rahul = CGPoint(x: list.minX + 50, y: list.minY + 21)
        let track = CursorTrack(stops: [
            .init(t: 0, p: CGPoint(x: 250, y: 330)), .init(t: 1.0, p: rahul, click: true),
            .init(t: 1.85, p: CGPoint(x: compose.minX + 40, y: compose.midY), click: true),
            .init(t: 3.45, p: sendBtn, click: true), .init(t: 5.4, p: CGPoint(x: 250, y: 330)),
        ], travel: 0.55)
        track.drawRipples(p.ctx, t: t, tint: OmiCursorStyle.sky, scale: 1)
        OmiCursorStyle.draw(p.ctx, tip: track.point(t), tint: OmiCursorStyle.sky, label: "Omi", scale: 0.9, opacity: TK.out(t, 0.1, 0.4))
        // The three big ones.
        let feats: [(String, String, RGB)] = [("WhatsApp", "message.fill", OmiCursorStyle.mint), ("Web answers", "globe", OmiCursorStyle.sky),
                                              ("Omi cursor", "cursorarrow.rays", OmiCursorStyle.butter)]
        for (i, f) in feats.enumerated() {
            chip(pen, f.0, symbol: f.1, center: CGPoint(x: 66 + CGFloat(i) * 99, y: 292), tint: f.2, alpha: TK.out(t, 0.3 + Double(i) * 0.15, 0.7 + Double(i) * 0.15) * fade)
        }
        p.text("Free for 7 days while we launch", CGPoint(x: 165, y: 330), size: 10, weight: .medium, color: pen.ink.ink3, anchor: .center)
    }
}
