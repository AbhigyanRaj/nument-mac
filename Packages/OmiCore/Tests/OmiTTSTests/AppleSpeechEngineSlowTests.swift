@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import OmiTTS

/// Real synthesis with the system voices. Slow and machine-dependent: run with `OMI_SLOW=1`.
/// Renders to buffers only — nothing is played out loud.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["OMI_SLOW"] == "1"))
struct AppleSpeechEngineSlowTests {
    static let sentence = "Your meeting with the design team starts in ten minutes, on Google Meet."

    @Test func timeToFirstBuffer() async throws {
        let engine = AppleSpeechEngine()
        let voices = engine.availableVoices()
        #expect(!voices.isEmpty)
        let picker = VoicePicker(voices: voices)
        let voice = try #require(picker.voice(for: .english))

        var firsts: [Double] = []
        var totals: [Double] = []
        var frames = 0
        var format: AVAudioFormat?
        for _ in 0..<5 {
            let start = ContinuousClock.now
            var first: Duration?
            frames = 0
            for try await audio in engine.synthesize(
                SynthesisRequest(text: Self.sentence, voice: voice.id, rate: 1.05, sampleRate: 48_000))
            {
                if first == nil { first = ContinuousClock.now - start }
                frames += audio.frames
                format = audio.buffer.format
            }
            firsts.append(Double((first ?? .zero).milliseconds))
            totals.append(Double((ContinuousClock.now - start).milliseconds))
        }
        let warm = firsts.dropFirst().sorted()
        let p50 = warm[warm.count / 2]
        let audioSeconds = Double(frames) / 48_000
        print(
            "OMI_SLOW tts voice=\(voice.name) (\(voice.language), \(voice.quality.label)) first-buffer cold=\(firsts[0]) ms warm=\(Array(warm)) p50=\(p50) ms full render p50=\(totals.sorted()[2]) ms audio=\(String(format: "%.2f", audioSeconds)) s"
        )
        #expect(format?.sampleRate == 48_000)
        #expect(format?.channelCount == 1)
        #expect(format?.commonFormat == .pcmFormatFloat32)
        #expect(audioSeconds > 2 && audioSeconds < 10)
        #expect(p50 < 400)  // p95 hard limit for first sentence → first audio (Appendix I)
    }

    @Test func everyLanguageHasAVoiceAndRenders() async throws {
        let engine = AppleSpeechEngine()
        let picker = VoicePicker(voices: engine.availableVoices())
        let lines: [(SpokenLanguage, String)] = [
            (.english, "Sent the message to Rahul."),
            (.hinglish, SpeechText().normalize("Rahul ko 5:30 PM ka reminder bhej diya.", language: .hinglish)),
            (.hindi, "राहुल को मैसेज भेज दिया।"),
        ]
        for (language, text) in lines {
            let voice = try #require(picker.voice(for: language, text: text))
            let start = ContinuousClock.now
            let buffer = try await engine.synthesize(text, voice: voice.id, sampleRate: 48_000)
            print("OMI_SLOW tts \(language.rawValue) voice=\(voice.name) render=\((ContinuousClock.now - start).milliseconds) ms frames=\(buffer.frameLength)")
            #expect(buffer.frameLength > 24_000)
        }
    }

    @Test func missingVoiceFailsFast() async {
        let engine = AppleSpeechEngine()
        await #expect(throws: (any Error).self) {
            _ = try await engine.synthesize("Hello there.", voice: "com.example.no-such-voice")
        }
    }

    @Test func cancellingStopsSynthesis() async throws {
        let engine = AppleSpeechEngine()
        let voice = try #require(VoicePicker(voices: engine.availableVoices()).voice(for: .english))
        let long = String(repeating: Self.sentence + " ", count: 10)
        var count = 0
        for try await _ in engine.synthesize(SynthesisRequest(text: long, voice: voice.id)) {
            count += 1
            if count == 2 { break }
        }
        #expect(count == 2)
    }
}
