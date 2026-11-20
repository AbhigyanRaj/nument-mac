@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import OmiTTS

/// Real Phonon model (OMI_SLOW=1): first-audio latency and a WAV to listen to.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["OMI_SLOW"] == "1" && PhononSpeechEngine.isInstalled))
struct PhononSlowTests {
    @Test func streamsJuniperQuickly() async throws {
        let engine = PhononSpeechEngine()
        let t0 = ContinuousClock.now
        await engine.prewarm()
        let load = ContinuousClock.now - t0
        let text = "Your meeting with the design team starts in ten minutes on Google Meet. Want me to open it?"
        var firstAt: Duration?
        var samples: [Float] = []
        let start = ContinuousClock.now
        for try await audio in engine.synthesize(SynthesisRequest(text: text, voice: PhononSpeechEngine.defaultVoice, sampleRate: 48_000)) {
            if firstAt == nil { firstAt = ContinuousClock.now - start }
            let b = audio.buffer
            samples += Array(UnsafeBufferPointer(start: b.floatChannelData![0], count: Int(b.frameLength)))
        }
        let total = ContinuousClock.now - start
        print("PHONON load+warm \(load), first audio \(firstAt ?? .zero), total \(total), audio \(Double(samples.count) / 48_000) s")
        #expect(firstAt != nil && firstAt! < .milliseconds(600))
        #expect(samples.count > 48_000 * 2)
        if let out = ProcessInfo.processInfo.environment["OMI_PHONON_WAV"] {
            let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
            let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(samples.count))!
            buf.frameLength = AVAudioFrameCount(samples.count)
            samples.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
            let file = try AVAudioFile(forWriting: URL(fileURLWithPath: out), settings: fmt.settings)
            try file.write(from: buf)
        }
    }
}
