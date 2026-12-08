import SwiftUI

// Setup's "Coming soon": four full pages, one at a time (Next / Skip / Back), each a large looping teaser from the
// Plan page's coming-soon kit: Multi-cursor, Teach once, Promise tracker, Overnight autopilot.

enum TourCopy {
    static let ids = ["multi_cursor", "teach_once", "promise_tracker", "autopilot"]
    static var pages: Int { ids.count }

    static func title(_ page: Int, assistant a: String) -> String {
        switch page {
        case 0: "Several \(a)s at once"
        case 1: "Show it once"
        case 2: "Edit by voice"
        default: "Work done by morning"
        }
    }

    static func body(_ page: Int, assistant a: String) -> String {
        switch page {
        case 0: "\(a) cursors work in different apps at the same time: one writes the mail, one fills the sheet, one answers on Slack."
        case 1: "Do a task once while \(a) watches. After that, just ask and it repeats it for you."
        case 2: "Select any text and say \u{201C}shorter\u{201D} or \u{201C}more formal\u{201D}. It rewrites right where it is."
        default: "Hand \(a) long jobs at night. Your inbox summary, the weekly report and backups are ready when you wake up."
        }
    }

    static func line(assistant a: String) -> String { "Here is a quick look at what is coming next." }
}

/// A tour page: the teaser large on top, the words centred below.
struct TourPage: View {
    @Bindable var model: OnboardingModel
    static let hero = CGSize(width: 560, height: 308)

    var body: some View {
        let page = model.tourPage, a = model.assistant
        let id = TourCopy.ids[min(page, TourCopy.pages - 1)]
        VStack(spacing: 0) {
            Group {
                if let t = model.tourPosterTime { TeaserFrame(id: id, t: t) } else { TeaserAnimation(id: id) }
            }
            .frame(width: Self.hero.width, height: Self.hero.height)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Paper.hairline, lineWidth: 1))
            Eyebrow("Coming soon \u{00B7} \(page + 1) of \(TourCopy.pages)").padding(.top, 22)
            Text(TourCopy.title(page, assistant: a))
                .font(Paper.title(26)).tracking(-0.52).foregroundStyle(Paper.ink)
                .padding(.top, 8)
                .accessibilityAddTraits(.isHeader)
            Text(TourCopy.body(page, assistant: a))
                .font(Paper.ui(13)).foregroundStyle(Paper.ink3).lineSpacing(3.5)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 500)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
            HStack(spacing: 10) {
                let last = page + 1 >= TourCopy.pages
                Button { if model.step == .tour, model.tourPage == page { model.tourNext() } } label: { Text(last ? "Continue" : "Next") }
                    .buttonStyle(PaperPrimaryStyle())
                    .keyboardShortcut(.defaultAction)
                if !last { Button("Skip") { if model.step == .tour { model.next() } }.buttonStyle(PaperTextStyle()) }
            }
            .padding(.top, 16)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 46)
    }
}
