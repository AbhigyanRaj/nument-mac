import Foundation

/// Splits a streamed reply into the spoken line and the on-screen details at the `⁂` marker (Step 13.9).
/// Text before `⁂` goes to TTS as soon as it arrives; text after it goes to the panel only. Without `⁂`,
/// everything is spoken. Whitespace right before the marker is never spoken, and the newline after it is dropped.
public struct ReplySplitter: Sendable {
    public static let marker: Character = "⁂"

    public enum Chunk: Sendable, Equatable {
        case spoken(String)
        case display(String)
    }

    private enum Mode: Sendable { case spoken, afterMarker, display }

    private var mode: Mode = .spoken
    private var pendingWhitespace = ""
    public private(set) var spokenText = ""
    public private(set) var displayText = ""
    /// Voice stays short even when the model forgets `⁂`: once the spoken part has this many words, the next
    /// sentence end acts as the marker and the rest goes to the screen. nil = no limit.
    public let spokenWordBudget: Int?
    private var spokenWords = 0
    private var inWord = false
    private var afterTerminator = false

    public init(spokenWordBudget: Int? = nil) {
        self.spokenWordBudget = spokenWordBudget
    }

    /// True once the marker has been seen.
    public var reachedDisplay: Bool { mode != .spoken }

    public mutating func feed(_ delta: String) -> [Chunk] {
        var spoken = ""
        var display = ""
        for ch in delta {
            switch mode {
            case .spoken:
                if ch == Self.marker {
                    pendingWhitespace = ""
                    mode = .afterMarker
                } else if ch.isWhitespace {
                    inWord = false
                    if afterTerminator, let budget = spokenWordBudget, spokenWords >= budget {
                        pendingWhitespace = ""
                        afterTerminator = false
                        mode = .afterMarker
                        continue
                    }
                    afterTerminator = false
                    // Hold back: it may be the newline before the marker. Leading whitespace is dropped.
                    if !(spokenText.isEmpty && spoken.isEmpty) { pendingWhitespace.append(ch) }
                } else {
                    spoken += pendingWhitespace
                    pendingWhitespace = ""
                    spoken.append(ch)
                    if (ch.isLetter || ch.isNumber) && !inWord { spokenWords += 1 }
                    inWord = ch.isLetter || ch.isNumber || ch == "'" || ch == "\u{2019}"
                    afterTerminator = ".?!।".contains(ch)
                }
            case .afterMarker:
                if ch.isWhitespace { continue }
                mode = .display
                display.append(ch)
            case .display:
                display.append(ch)
            }
        }
        var out: [Chunk] = []
        if !spoken.isEmpty {
            spokenText += spoken
            out.append(.spoken(spoken))
        }
        if !display.isEmpty {
            displayText += display
            out.append(.display(display))
        }
        return out
    }

    /// Ends the stream. Held-back trailing whitespace is dropped (nothing to emit today; kept for symmetry).
    public mutating func finish() -> [Chunk] {
        pendingWhitespace = ""
        return []
    }

    /// One-shot split of a complete reply.
    public static func split(_ text: String) -> (spoken: String, display: String) {
        var splitter = ReplySplitter()
        _ = splitter.feed(text)
        _ = splitter.finish()
        return (splitter.spokenText, splitter.displayText)
    }
}
