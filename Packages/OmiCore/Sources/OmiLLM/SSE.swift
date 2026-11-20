import Foundation

/// One server-sent event.
public struct SSEEvent: Sendable, Equatable {
    public var event: String?
    public var data: String
    public var id: String?

    public init(event: String? = nil, data: String, id: String? = nil) {
        self.event = event
        self.data = data
        self.id = id
    }
}

/// Incremental SSE parser (WHATWG event-stream rules). Feed arbitrary byte chunks — boundaries may fall anywhere,
/// including inside a UTF-8 sequence or between `\r` and `\n`.
public struct SSEParser: Sendable {
    private var line: [UInt8] = []
    private var lastWasCR = false
    private var dataLines: [String] = []
    private var eventName: String?
    private var lastID: String?
    private var sawField = false

    public init() {}

    public mutating func feed(_ bytes: some Sequence<UInt8>) -> [SSEEvent] {
        var out: [SSEEvent] = []
        for byte in bytes {
            if byte == 0x0A {  // \n
                if lastWasCR {
                    lastWasCR = false
                    continue
                }
                endLine(&out)
            } else if byte == 0x0D {  // \r
                lastWasCR = true
                endLine(&out)
            } else {
                lastWasCR = false
                line.append(byte)
            }
        }
        return out
    }

    /// Flushes a final event that was not followed by a blank line.
    public mutating func finish() -> [SSEEvent] {
        var out: [SSEEvent] = []
        if !line.isEmpty { endLine(&out) }
        dispatch(&out)
        return out
    }

    private mutating func endLine(_ out: inout [SSEEvent]) {
        defer { line.removeAll(keepingCapacity: true) }
        if line.isEmpty {
            dispatch(&out)
            return
        }
        if line.first == 0x3A { return }  // ":" comment / keep-alive
        let text = String(decoding: line, as: UTF8.self)
        let field: Substring
        var value: Substring
        if let colon = text.firstIndex(of: ":") {
            field = text[..<colon]
            value = text[text.index(after: colon)...]
            if value.first == " " { value = value.dropFirst() }
        } else {
            field = Substring(text)
            value = ""
        }
        switch field {
        case "data":
            dataLines.append(String(value))
            sawField = true
        case "event":
            eventName = String(value)
            sawField = true
        case "id":
            lastID = String(value)
        default:
            break  // "retry" and unknown fields are ignored
        }
    }

    private mutating func dispatch(_ out: inout [SSEEvent]) {
        defer {
            dataLines.removeAll()
            eventName = nil
            sawField = false
        }
        guard sawField, !dataLines.isEmpty else { return }
        out.append(SSEEvent(event: eventName, data: dataLines.joined(separator: "\n"), id: lastID))
    }
}
