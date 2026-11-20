import Accelerate
@preconcurrency import AVFoundation
import OmiFoundation

/// Converts tap buffers in the hardware's native format to 16 kHz mono Float32 (Step 6.1).
///
/// All buffers are allocated in `init`; `process` never allocates, so it is safe to call from the
/// input tap. Channel handling: mono is copied, stereo is averaged, and more than two channels
/// (voice processing sometimes reports extra reference channels) uses channel 0 only.
///
/// Not thread-safe: one tap thread calls `process`. The class is `@unchecked Sendable` so the tap
/// block can capture it.
public final class CaptureConverter: @unchecked Sendable {
    public enum ChannelPolicy: Sendable, Equatable {
        /// Mono: copy. Stereo: average. More channels: first channel.
        case automatic
        case firstChannel
        case average
    }

    /// Format the tap delivers.
    public let inputFormat: AVAudioFormat
    /// Largest input chunk converted in one pass; bigger tap buffers are processed in pieces.
    public let maxChunkFrames: AVAudioFrameCount
    public let channelPolicy: ChannelPolicy

    private let converter: AVAudioConverter?
    private let staging: AVAudioPCMBuffer
    private let output: AVAudioPCMBuffer
    private let feed: InputFeed
    private let inputBlock: AVAudioConverterInputBlock

    /// Serves the staged chunk to the converter's pull callback in the packet counts it asks for
    /// (AVAudioConverter drops whatever it doesn't consume of a larger buffer). Created once, reused.
    private final class InputFeed: @unchecked Sendable {
        let staging: AVAudioPCMBuffer
        let window: AVAudioPCMBuffer
        var offset = 0
        var remaining = 0

        init(staging: AVAudioPCMBuffer, window: AVAudioPCMBuffer) {
            self.staging = staging
            self.window = window
        }

        func next(_ requested: AVAudioPacketCount, _ status: UnsafeMutablePointer<AVAudioConverterInputStatus>)
            -> AVAudioBuffer?
        {
            guard remaining > 0, let src = staging.floatChannelData?[0], let dst = window.floatChannelData?[0] else {
                status.pointee = .noDataNow
                return nil
            }
            let n = min(remaining, Int(requested), Int(window.frameCapacity))
            dst.update(from: src + offset, count: n)
            window.frameLength = AVAudioFrameCount(n)
            offset += n
            remaining -= n
            status.pointee = .haveData
            return window
        }
    }

    /// - Throws: `OmiError(.micUnavailable)` when the native format can't be converted
    ///   (zero channels/sample rate, or an unsupported sample type).
    public init(
        inputFormat: AVAudioFormat, maxChunkFrames: AVAudioFrameCount = 8_192, channelPolicy: ChannelPolicy = .automatic
    ) throws(OmiError) {
        guard inputFormat.channelCount > 0, inputFormat.sampleRate > 0 else {
            throw OmiError(.micUnavailable, underlying: "input format has no channels or sample rate")
        }
        switch inputFormat.commonFormat {
        case .pcmFormatFloat32, .pcmFormatInt16: break
        default: throw OmiError(.micUnavailable, underlying: "unsupported input sample format")
        }
        self.inputFormat = inputFormat
        self.maxChunkFrames = max(256, maxChunkFrames)
        self.channelPolicy = channelPolicy

        let monoNative = AudioFormat.makeMonoFloat(sampleRate: inputFormat.sampleRate)
        guard let staging = AVAudioPCMBuffer(pcmFormat: monoNative, frameCapacity: self.maxChunkFrames) else {
            throw OmiError(.micUnavailable, underlying: "could not allocate staging buffer")
        }
        self.staging = staging

        let ratio = AudioFormat.sampleRate / inputFormat.sampleRate
        let outCapacity = AVAudioFrameCount((Double(self.maxChunkFrames) * ratio).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: AudioFormat.processing, frameCapacity: outCapacity) else {
            throw OmiError(.micUnavailable, underlying: "could not allocate output buffer")
        }
        self.output = output

        if inputFormat.sampleRate == AudioFormat.sampleRate {
            converter = nil
        } else {
            guard let c = AVAudioConverter(from: monoNative, to: AudioFormat.processing) else {
                throw OmiError(.micUnavailable, underlying: "AVAudioConverter init failed")
            }
            c.sampleRateConverterQuality = AVAudioQuality.high.rawValue
            converter = c
        }

        guard let window = AVAudioPCMBuffer(pcmFormat: monoNative, frameCapacity: self.maxChunkFrames) else {
            throw OmiError(.micUnavailable, underlying: "could not allocate feed buffer")
        }
        let feed = InputFeed(staging: staging, window: window)
        self.feed = feed
        inputBlock = Self.makeInputBlock(feed)
    }

    /// Converts one tap buffer and hands the 16 kHz samples to `sink` (possibly in several pieces).
    /// Real-time safe: no allocation. `sink` must not retain the pointer.
    public func process(_ buffer: AVAudioPCMBuffer, sink: (UnsafeBufferPointer<Float>) -> Void) {
        let total = Int(buffer.frameLength)
        var offset = 0
        while offset < total {
            let chunk = min(total - offset, Int(maxChunkFrames))
            guard stage(buffer, offset: offset, frames: chunk) else { return }
            convertStaged(sink: sink)
            offset += chunk
        }
    }

    /// Clears the sample-rate converter's filter history (after a gap in the input).
    public func reset() {
        converter?.reset()
        feed.remaining = 0
    }

    // MARK: - Private

    /// Mixes `frames` frames of `buffer` starting at `offset` down to mono into `staging`.
    private func stage(_ buffer: AVAudioPCMBuffer, offset: Int, frames: Int) -> Bool {
        guard let dst = staging.floatChannelData?[0] else { return false }
        let channels = Int(buffer.format.channelCount)
        let stride = buffer.stride
        let interleaved = buffer.format.isInterleaved
        let useAverage: Bool
        switch channelPolicy {
        case .automatic: useAverage = channels == 2
        case .firstChannel: useAverage = false
        case .average: useAverage = channels > 1
        }
        let mixCount = useAverage ? channels : 1
        let n = vDSP_Length(frames)

        if let data = buffer.floatChannelData {
            for ch in 0..<mixCount {
                // Interleaved: all channels live in data[0] with `stride` == channel count.
                let src: UnsafePointer<Float> =
                    interleaved ? UnsafePointer(data[0] + offset * stride + ch) : UnsafePointer(data[ch] + offset * stride)
                if ch == 0 {
                    // Strided gather: n rows of 1 column, source row stride = `stride`.
                    vDSP_mmov(src, dst, 1, n, vDSP_Length(stride), 1)
                } else {
                    vDSP_vadd(dst, 1, src, vDSP_Stride(stride), dst, 1, n)
                }
            }
        } else if let data = buffer.int16ChannelData {
            var scale = Float(1) / 32_768
            for ch in 0..<mixCount {
                let src: UnsafePointer<Int16> =
                    interleaved ? UnsafePointer(data[0] + offset * stride + ch) : UnsafePointer(data[ch] + offset * stride)
                if ch == 0 {
                    vDSP_vflt16(src, vDSP_Stride(stride), dst, 1, n)
                    vDSP_vsmul(dst, 1, &scale, dst, 1, n)
                } else {
                    // Accumulate scaled channel `ch` into `dst` without temporary storage.
                    for i in 0..<frames { dst[i] += Float(src[i * stride]) * scale }
                }
            }
        } else {
            return false
        }
        if mixCount > 1 {
            var inv = Float(1) / Float(mixCount)
            vDSP_vsmul(dst, 1, &inv, dst, 1, n)
        }
        staging.frameLength = AVAudioFrameCount(frames)
        return true
    }

    private func convertStaged(sink: (UnsafeBufferPointer<Float>) -> Void) {
        guard let converter else {
            // Already 16 kHz: pass the staged mono samples straight through.
            if let p = staging.floatChannelData?[0] {
                sink(UnsafeBufferPointer(start: p, count: Int(staging.frameLength)))
            }
            return
        }
        feed.offset = 0
        feed.remaining = Int(staging.frameLength)
        while true {
            output.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: output, error: &error, withInputFrom: inputBlock)
            if output.frameLength > 0, let p = output.floatChannelData?[0] {
                sink(UnsafeBufferPointer(start: p, count: Int(output.frameLength)))
            }
            // `.haveData` means the output filled up and more is ready; anything else ends this chunk.
            if status != .haveData { break }
        }
        feed.remaining = 0
    }

    /// Built outside any actor so the converter can call it from the audio thread.
    private static func makeInputBlock(_ feed: InputFeed) -> AVAudioConverterInputBlock {
        return { requested, status in feed.next(requested, status) }
    }
}
