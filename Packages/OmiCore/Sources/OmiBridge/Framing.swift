import Foundation

/// Chrome native-messaging framing: 4-byte length (native byte order = little-endian on Apple Silicon)
/// followed by UTF-8 JSON. Omi uses the same framing on its Unix socket, so the native host is a pure byte relay.
public enum NativeFraming {
    /// Chrome rejects host → extension messages over 1 MB.
    public static let maxToChrome = 1_024 * 1_024
    /// Safety cap for extension → Omi frames (Chrome allows 64 MiB).
    public static let maxFrame = 64 * 1_024 * 1_024

    public static func encode(_ payload: Data) -> Data {
        var length = UInt32(payload.count).littleEndian
        var out = Data(bytes: &length, count: 4)
        out.append(payload)
        return out
    }

    /// Incremental decoder: push bytes, get complete frames.
    public struct Decoder: Sendable {
        private var buffer = Data()
        public init() {}

        public enum DecodeError: Error, Equatable { case frameTooLarge(Int) }

        public mutating func push(_ bytes: Data) throws -> [Data] {
            buffer.append(bytes)
            var frames: [Data] = []
            while buffer.count >= 4 {
                let start = buffer.startIndex
                let length = buffer[start..<start + 4].withUnsafeBytes { raw in
                    Int(UInt32(littleEndian: raw.loadUnaligned(as: UInt32.self)))
                }
                guard length <= NativeFraming.maxFrame else { throw DecodeError.frameTooLarge(length) }
                guard buffer.count >= 4 + length else { break }
                frames.append(Data(buffer[start + 4..<start + 4 + length]))
                buffer.removeSubrange(start..<start + 4 + length)
            }
            return frames
        }
    }
}
