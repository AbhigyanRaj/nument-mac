@preconcurrency import AVFoundation

/// Constants for the pipeline's canonical format: 16 kHz, mono, Float32, non-interleaved.
public enum AudioFormat {
    /// Sample rate of every frame that leaves the capture path.
    public static let sampleRate: Double = 16_000
    /// Integer form of `sampleRate`.
    public static let samplesPerSecond = 16_000
    /// Wake-word classifier frame (80 ms).
    public static let wakeFrameSize = 1_280
    /// Silero VAD frame (32 ms).
    public static let vadFrameSize = 512
    /// Level-meter block (20 ms).
    public static let levelBlockSize = 320
    /// Ring-buffer capacity (30 s).
    public static let ringCapacitySeconds = 120
    /// Earcons are synthesized and played at 48 kHz mono.
    public static let earconSampleRate: Double = 48_000

    /// `AVAudioFormat` for 16 kHz mono Float32 (non-interleaved).
    public static var processing: AVAudioFormat { makeMonoFloat(sampleRate: sampleRate) }

    /// Mono Float32 non-interleaved format at `sampleRate` (8 kHz–384 kHz).
    public static func makeMonoFloat(sampleRate: Double) -> AVAudioFormat {
        let rate = min(max(sampleRate, 8_000), 384_000)
        if let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)
        {
            return format
        }
        // Not reachable for one channel in range; `standardFormat` is also Float32 non-interleaved.
        return AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) ?? AVAudioFormat()
    }

    /// Converts a sample count at 16 kHz to milliseconds.
    public static func milliseconds(samples: Int64) -> Int64 { samples * 1_000 / Int64(samplesPerSecond) }

    /// Converts milliseconds to a sample count at 16 kHz.
    public static func samples(milliseconds: Int64) -> Int64 { milliseconds * Int64(samplesPerSecond) / 1_000 }
}
