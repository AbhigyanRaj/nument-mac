import Foundation
import OmiBridge

// Google Meet signals from the Chrome extension (Extension/chrome/src/content/meet.ts, Appendix D events):
//   meet.call    {state: "started"|"ended", code, title?, url?, at}
//   meet.speaker {code, name: String|null, self: Bool, at}     (name null = nobody highlighted)
// `at` is epoch milliseconds from the page (same Mac clock as the recorder).

public enum MeetSignal: Sendable, Equatable {
    case callStarted(code: String, title: String?, at: Date)
    case callEnded(code: String, at: Date)
    /// The Meet UI's active speaker changed. `name == nil` means nobody is highlighted.
    case speaker(name: String?, isSelf: Bool, at: Date)

    public init?(kind: String, data: OmiBridge.JSONValue) {
        let at = data["at"]?.doubleValue.map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date()
        switch kind {
        case "meet.call":
            let code = data["code"]?.stringValue ?? ""
            switch data["state"]?.stringValue {
            case "started":
                let title = data["title"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
                self = .callStarted(code: code, title: title, at: at)
            case "ended": self = .callEnded(code: code, at: at)
            default: return nil
            }
        case "meet.speaker":
            let raw = data["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = raw.flatMap { $0.isEmpty ? nil : String($0.prefix(80)) }
            self = .speaker(name: name, isSelf: data["self"]?.boolValue ?? false, at: at)
        default:
            return nil
        }
    }

    /// Parses a bridge event; nil for anything that isn't a Meet event.
    public init?(_ event: BridgeEvent) {
        guard case .event(_, let kind, let data) = event else { return nil }
        self.init(kind: kind, data: data)
    }
}

/// Active-speaker history from the Meet UI, used to name "Others" segments by timestamp (Step 25.3).
///
/// Each event is in force until the next one. A segment gets the non-owner name with the most overlap,
/// if that overlap covers at least `minimumShare` of the segment, else nil ("Others").
public struct SpeakerTimeline: Sendable, Equatable {
    public struct Mark: Sendable, Equatable {
        public var at: Date
        public var name: String?
        public var isSelf: Bool
    }

    public private(set) var marks: [Mark] = []
    /// The Meet highlight lags the audio a little; segments are widened by this much on both sides.
    public var tolerance: TimeInterval = 0.4
    public var minimumShare: Double = 0.25
    /// A highlight with no later event is assumed to last at most this long.
    public var maximumHold: TimeInterval = 120

    public init() {}

    public mutating func record(name: String?, isSelf: Bool, at: Date) {
        let mark = Mark(at: at, name: name, isSelf: isSelf)
        if let last = marks.last, last.at <= at {
            if last.name == name && last.isSelf == isSelf { return }
            marks.append(mark)
        } else {
            let i = marks.firstIndex { $0.at > at } ?? marks.endIndex
            marks.insert(mark, at: i)
        }
    }

    public mutating func record(_ signal: MeetSignal) {
        if case .speaker(let name, let isSelf, let at) = signal { record(name: name, isSelf: isSelf, at: at) }
    }

    /// Distinct non-owner names seen, in first-seen order.
    public var participants: [String] {
        var seen = Set<String>()
        var out: [String] = []
        for m in marks where !m.isSelf {
            if let n = m.name, seen.insert(n).inserted { out.append(n) }
        }
        return out
    }

    /// The best non-owner name for audio heard between `start` and `end`, or nil.
    public func label(start: Date, end: Date) -> String? {
        guard !marks.isEmpty, end >= start else { return nil }
        let lo = start.addingTimeInterval(-tolerance)
        let hi = end.addingTimeInterval(tolerance)
        var overlap: [String: TimeInterval] = [:]
        for (i, m) in marks.enumerated() {
            guard let name = m.name, !m.isSelf else { continue }
            let until = i + 1 < marks.count ? marks[i + 1].at : m.at.addingTimeInterval(maximumHold)
            let o = min(until, hi).timeIntervalSince(max(m.at, lo))
            if o > 0 { overlap[name, default: 0] += o }
        }
        guard let best = overlap.max(by: { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) })
        else { return nil }
        let duration = max(0.001, end.timeIntervalSince(start))
        return best.value / duration >= minimumShare ? best.key : nil
    }
}
