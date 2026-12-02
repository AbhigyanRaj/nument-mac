import Accelerate
import Foundation
import OmiAudio
import OmiFoundation
import OmiVAD

// VAD chunking and the 16-bit PCM temp files of meeting notes (implementation.md Step 25.2–25.3).
// Audio is streamed to disk as it arrives (a chunk never sits in RAM), transcribed, then deleted.

/// Temp audio of meetings: `<Application Support>/Omi/tmp/meetings/<meetingID>/`.
public struct MeetingTempFiles: Sendable {
    public let root: URL

    public init(root: URL = AppPaths.standard.root.appendingPathComponent("tmp/meetings", isDirectory: true)) {
        self.root = root
    }

    public func directory(for meetingID: String) throws -> URL {
        let dir = root.appendingPathComponent(meetingID, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Deletes one meeting's temp audio.
    public func remove(meetingID: String) {
        try? FileManager.default.removeItem(at: root.appendingPathComponent(meetingID, isDirectory: true))
    }

    /// Deletes leftovers (e.g. after a crash mid-meeting). Call at launch. Returns the number of folders removed.
    @discardableResult
    public func removeAll(except keep: Set<String> = []) -> Int {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: root.path) else { return 0 }
        var removed = 0
        for item in items where !keep.contains(item) {
            if (try? fm.removeItem(at: root.appendingPathComponent(item))) != nil { removed += 1 }
        }
        return removed
    }
}

/// Appends 16 kHz mono samples to a 16-bit PCM WAV file; the header is completed by `finish()`.
public final class PCMChunkWriter {
    public static let headerSize = 44
    public let url: URL
    public private(set) var sampleCount = 0
    private let handle: FileHandle
    private var scratch: [Int16] = []
    private var closed = false

    public init(url: URL) throws {
        self.url = url
        guard FileManager.default.createFile(atPath: url.path, contents: Self.header(samples: 0)) else {
            throw OmiError(.internalError, underlying: "could not create meeting chunk file")
        }
        handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
    }

    deinit { try? handle.close() }

    public func append(_ samples: [Float]) throws {
        try samples.withUnsafeBufferPointer { try append($0) }
    }

    public func append(_ samples: UnsafeBufferPointer<Float>) throws {
        guard !closed, let base = samples.baseAddress, !samples.isEmpty else { return }
        let n = samples.count
        if scratch.count < n { scratch = [Int16](repeating: 0, count: n) }
        var floats = [Float](repeating: 0, count: n)
        var lo: Float = -1, hi: Float = 1, scale: Float = 32_767
        vDSP_vclip(base, 1, &lo, &hi, &floats, 1, vDSP_Length(n))
        vDSP_vsmul(floats, 1, &scale, &floats, 1, vDSP_Length(n))
        scratch.withUnsafeMutableBufferPointer { out in
            if let o = out.baseAddress { vDSP_vfixr16(floats, 1, o, 1, vDSP_Length(n)) }
        }
        let data = scratch.withUnsafeBufferPointer { p -> Data in
            guard let b = p.baseAddress else { return Data() }
            // WAV is little-endian, like arm64.
            return Data(bytes: b, count: n * MemoryLayout<Int16>.size)
        }
        try handle.write(contentsOf: data)
        sampleCount += n
    }

    /// Writes the final header and closes the file.
    public func finish() throws {
        guard !closed else { return }
        closed = true
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Self.header(samples: sampleCount))
        try handle.close()
    }

    /// Closes and deletes the file.
    public func discard() {
        if !closed {
            closed = true
            try? handle.close()
        }
        try? FileManager.default.removeItem(at: url)
    }

    static func header(samples: Int) -> Data {
        let rate = UInt32(AudioFormat.samplesPerSecond)
        let dataBytes = UInt32(samples * 2)
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        return d
    }
}

public enum PCMChunkFile {
    /// Reads a chunk written by `PCMChunkWriter` back as Float samples in −1…1.
    public static func readSamples(_ url: URL) throws -> [Float] {
        let data = try Data(contentsOf: url)
        guard data.count >= PCMChunkWriter.headerSize, data.prefix(4) == Data("RIFF".utf8) else {
            throw OmiError(.transcriptionFailed, underlying: "not a meeting chunk file")
        }
        let body = data.dropFirst(PCMChunkWriter.headerSize)
        let n = body.count / 2
        guard n > 0 else { return [] }
        var ints = [Int16](repeating: 0, count: n)
        _ = ints.withUnsafeMutableBytes { body.copyBytes(to: $0, count: n * 2) }
        var out = [Float](repeating: 0, count: n)
        vDSP_vflt16(ints, 1, &out, 1, vDSP_Length(n))
        var scale = Float(1) / 32_768
        vDSP_vsmul(out, 1, &scale, &out, 1, vDSP_Length(n))
        return out
    }
}

/// Splits one 16 kHz stream into speech chunks with a VAD (pure: emits events, no I/O).
///
/// A chunk opens at speech start minus `preRollSamples`, closes on a VAD pause (silence ≥ the threshold's
/// `pauseMs`) or at `maxChunkSamples` (then reopens immediately if still speaking), and on `flush()`.
public struct MeetingChunker {
    public struct Configuration: Sendable, Equatable {
        public var preRollSamples: Int
        public var maxChunkSamples: Int
        /// Audio repeated at the start of the next chunk when a long stretch of speech is cut at `maxChunkSamples`,
        /// so a word on the cut isn't lost (the transcriber drops the repeated words).
        public var overlapSamples: Int
        /// 14 s chunks (was 25 s): fewer language switches per chunk, steadier language detection.
        public init(preRollMs: Int = 300, maxChunkMs: Int = 14_000, overlapMs: Int = 600) {
            preRollSamples = preRollMs * AudioFormat.samplesPerSecond / 1_000
            maxChunkSamples = maxChunkMs * AudioFormat.samplesPerSecond / 1_000
            overlapSamples = overlapMs * AudioFormat.samplesPerSecond / 1_000
        }
    }

    public enum Event: Equatable {
        /// A chunk starts at `start` (pre-roll included); speech itself began at `speechStart`. `samples` are
        /// the pre-roll/history from `start` up to the current block.
        case open(start: Int64, speechStart: Int64, samples: [Float])
        case append([Float])
        /// The chunk ends at `end` (exclusive); `speechEnd` is where the trailing silence began.
        case close(end: Int64, speechEnd: Int64)
    }

    public let configuration: Configuration
    public private(set) var vad: any VoiceActivityDetector
    public private(set) var openStart: Int64?
    private var pending: [Float] = []
    private var pendingStart: Int64 = 0
    private var history: [Float] = []
    private var historyStart: Int64 = 0
    private var processedEnd: Int64 = 0

    public init(vad: any VoiceActivityDetector, configuration: Configuration = Configuration()) {
        self.vad = vad
        self.configuration = configuration
    }

    public var isOpen: Bool { openStart != nil }

    public mutating func feed(_ frame: AudioFrame) -> [Event] {
        var events: [Event] = []
        if frame.discontinuity || (!pending.isEmpty && frame.startIndex != pendingStart + Int64(pending.count)) {
            events += flush()
            vad.reset()
            pending = []
            history = []
        }
        if pending.isEmpty {
            pendingStart = frame.startIndex
            if history.isEmpty { historyStart = frame.startIndex }
        }
        pending += frame.samples
        let size = vad.frameSize
        var offset = 0
        while pending.count - offset >= size {
            let block = Array(pending[offset..<(offset + size)])
            let blockStart = pendingStart + Int64(offset)
            events += process(block, start: blockStart)
            offset += size
        }
        if offset > 0 {
            pending.removeFirst(offset)
            pendingStart += Int64(offset)
        }
        return events
    }

    /// Closes an open chunk at the last processed sample.
    public mutating func flush() -> [Event] {
        guard openStart != nil else { return [] }
        openStart = nil
        return [.close(end: processedEnd, speechEnd: processedEnd)]
    }

    private mutating func process(_ block: [Float], start: Int64) -> [Event] {
        var events: [Event] = []
        let end = start + Int64(block.count)
        let vadEvents = block.withUnsafeBufferPointer { vad.process($0, startSample: start) }
        var appended = false
        if openStart != nil {
            events.append(.append(block))
            appended = true
        }
        for e in vadEvents {
            switch e {
            case .speechStart(let s), .speechResume(let s):
                guard openStart == nil else { continue }
                let from = max(historyStart, s - Int64(configuration.preRollSamples))
                let lower = Int(from - historyStart)
                openStart = from
                events.append(.open(start: from, speechStart: s, samples: lower < history.count ? Array(history[lower...]) : []))
                events.append(.append(block))
                appended = true
            case .pause(let s, _):
                guard openStart != nil else { continue }
                if !appended { events.append(.append(block)) }
                openStart = nil
                events.append(.close(end: end, speechEnd: s))
            }
        }
        if let open = openStart, end - open >= Int64(configuration.maxChunkSamples) {
            events.append(.close(end: end, speechEnd: end))
            if vad.isSpeaking {
                let tail = Array((history + block).suffix(configuration.overlapSamples))
                let start = end - Int64(tail.count)
                openStart = start
                events.append(.open(start: start, speechStart: end, samples: tail))
            } else {
                openStart = nil
            }
        }
        processedEnd = end
        history += block
        let keep = max(configuration.preRollSamples, configuration.overlapSamples) + 4 * block.count
        if history.count > keep {
            let drop = history.count - keep
            history.removeFirst(drop)
            historyStart += Int64(drop)
        }
        return events
    }
}
