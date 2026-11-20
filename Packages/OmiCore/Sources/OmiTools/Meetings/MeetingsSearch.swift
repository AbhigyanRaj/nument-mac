import Foundation
import OmiBridge
import OmiFoundation

/// `meetings.search` (implementation.md Step 25.4): "what did Priya say about the launch in yesterday's meeting?"
///
/// Arguments (JSON): `query` (string, required), `speaker` (string, optional), `from` / `to` (ISO-8601 date or
/// date-time, optional), `limit` (1…30, default 10). Results are transcript lines written by others (untrusted).
public struct MeetingsSearch: Sendable {
    public static let name = "meetings.search"
    public static let description =
        "Search local Google Meet transcripts (you + others) by words, speaker and date range."

    private let store: MeetingStore

    public init(store: MeetingStore) { self.store = store }

    public func run(_ args: OmiBridge.JSONValue) async -> ToolResult {
        let query = args["query"]?.stringValue ?? ""
        let speaker = args["speaker"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        let limit = min(30, max(1, args["limit"]?.intValue ?? 10))
        return await run(query: query, speaker: speaker, from: args["from"]?.stringValue.flatMap(Self.date),
                         to: args["to"]?.stringValue.flatMap(Self.date), limit: limit)
    }

    public func run(query: String, speaker: String? = nil, from: Date? = nil, to: Date? = nil, limit: Int = 10) async -> ToolResult {
        do {
            // Speaker names in the query ("what did Priya say…") also match the FTS speaker column.
            let hits = try await store.search(query, from: from, to: to, speaker: speaker, limit: limit)
            guard !hits.isEmpty else { return .ok("No meeting lines matched.", data: .array([])) }
            let iso = ISO8601DateFormatter()
            let rows: [OmiBridge.JSONValue] = hits.map { h in
                .object([
                    "meeting": .string(h.meetingTitle ?? "Meeting"),
                    "meeting_id": .string(h.segment.meetingID),
                    "at": .string(iso.string(from: h.spokenAt)),
                    "speaker": .string(h.segment.speaker),
                    "text": .string(h.segment.text ?? ""),
                ])
            }
            return .ok("\(hits.count) meeting line\(hits.count == 1 ? "" : "s") found.", data: .array(rows))
        } catch {
            Log.event(.tools, "meetings_search_failed", level: .error)
            return .fail("Meeting search failed.")
        }
    }

    static func date(_ s: String) -> Date? {
        let full = ISO8601DateFormatter()
        if let d = full.date(from: s) { return d }
        let day = ISO8601DateFormatter()
        day.formatOptions = [.withFullDate]
        return day.date(from: s)
    }
}
