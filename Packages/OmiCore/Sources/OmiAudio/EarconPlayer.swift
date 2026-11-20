@preconcurrency import AVFoundation
import Foundation
import OmiFoundation

/// The seven earcons of Step 10.6. Files are `<rawValue>.caf` in `App/Resources/Earcons/`.
public enum Earcon: String, CaseIterable, Sendable {
    case wake
    case listenEnd = "listen-end"
    case done
    case confirm
    case error
    case dictateStart = "dictate-start"
    case dictateInsert = "dictate-insert"

    public var fileName: String { "\(rawValue).caf" }
}

/// Plays preloaded earcons on their own player node (Step 6.5). Each earcon is ≤ 300 ms and is
/// scheduled with `.interrupts`, so a new earcon cuts the previous one. 📏 trigger → sound ≤ 30 ms.
@AudioActor public final class EarconPlayer {
    private let engine: AudioEngine
    private var buffers: [Earcon: AVAudioPCMBuffer] = [:]

    /// 0…1 (Settings → earcon volume).
    public var volume: Float = 0.6 {
        didSet { engine.earconNode.volume = isMuted ? 0 : volume }
    }

    /// "Mute sounds".
    public var isMuted = false {
        didSet { engine.earconNode.volume = isMuted ? 0 : volume }
    }

    public init(engine: AudioEngine, volume: Float = 0.6) {
        self.engine = engine
        self.volume = volume
        engine.earconNode.volume = volume
    }

    /// Earcons currently loaded.
    public var loaded: Set<Earcon> { Set(buffers.keys) }

    /// Loads every `<name>.caf` found in `directory`; returns the earcons that were missing or unreadable.
    @discardableResult
    public func load(from directory: URL) -> [Earcon] {
        var missing: [Earcon] = []
        for earcon in Earcon.allCases {
            let url = directory.appendingPathComponent(earcon.fileName)
            do {
                let buffer = try Self.readBuffer(url: url, format: engine.earconFormat)
                buffers[earcon] = buffer
            } catch {
                missing.append(earcon)
                Log.error(.audio, error, context: "earcon_load_failed")
            }
        }
        return missing
    }

    /// Installs a buffer directly (tests, synthesized sounds). Converted to the node format if needed.
    public func load(_ earcon: Earcon, buffer: AVAudioPCMBuffer) throws(OmiError) {
        buffers[earcon] = try PCMConversion.convert(buffer, to: engine.earconFormat)
    }

    /// Plays `earcon` now, interrupting any earcon in flight. No-op when muted, not loaded, or the
    /// engine isn't running.
    public func play(_ earcon: Earcon) {
        let start = ContinuousClock.now
        guard !isMuted, let buffer = buffers[earcon] else { return }
        let node = engine.earconNode
        guard engine.isRunning, let avEngine = engine.avEngine, avEngine.isRunning, node.engine === avEngine else {
            Log.event(.audio, "earcon_skipped_engine_stopped", level: .debug)
            return
        }
        node.scheduleBuffer(buffer, at: nil, options: .interrupts, completionHandler: nil)
        if !node.isPlaying { node.play() }
        // Trigger → sound ≈ scheduling time + output presentation latency.
        let latency = (ContinuousClock.now - start) + .seconds(engine.estimatedOutputLatency)
        Perf.record(.earcon, duration: latency)
    }

    /// Stops any earcon in flight.
    public func stop() {
        if engine.earconNode.engine != nil { engine.earconNode.stop() }
    }

    nonisolated static func readBuffer(url: URL, format: AVAudioFormat) throws(OmiError) -> AVAudioPCMBuffer {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch {
            throw OmiError(.internalError, underlying: error, context: ["file": url.lastPathComponent])
        }
        let frames = AVAudioFrameCount(file.length)
        guard frames > 0, let raw = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else {
            throw OmiError(.internalError, underlying: "empty earcon file")
        }
        do {
            try file.read(into: raw)
        } catch {
            throw OmiError(.internalError, underlying: error)
        }
        return try PCMConversion.convert(raw, to: format)
    }
}

/// Offline (non-real-time) PCM format conversion.
public enum PCMConversion {
    /// Converts a whole buffer to `format` (rate, channel count). Returns the input when it already matches.
    public static func convert(_ buffer: AVAudioPCMBuffer, to format: AVAudioFormat) throws(OmiError) -> AVAudioPCMBuffer {
        if buffer.format == format { return buffer }
        guard let converter = AVAudioConverter(from: buffer.format, to: format) else {
            throw OmiError(.internalError, underlying: "no converter for format")
        }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 1_024
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            throw OmiError(.internalError, underlying: "buffer allocation failed")
        }
        let feed = OneShotFeed(buffer)
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, outStatus in
            feed.next(outStatus)
        }
        if status == .error {
            throw OmiError(.internalError, underlying: error.map { String(describing: $0) } ?? "conversion failed")
        }
        return out
    }

    private final class OneShotFeed: @unchecked Sendable {
        // @unchecked: used synchronously within one `convert` call.
        private let buffer: AVAudioPCMBuffer
        private var given = false
        init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }

        func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
            if given {
                status.pointee = .endOfStream
                return nil
            }
            given = true
            status.pointee = .haveData
            return buffer
        }
    }
}
