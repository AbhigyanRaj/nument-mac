@preconcurrency import AVFoundation
import Foundation
import OmiAudio
import OmiFoundation

/// OmiTTS module (Step 10): engines, text normalization, the speech queue and the barge-in watcher.
public enum OmiTTSModule {
    public static let name = "OmiTTS"
}

/// The language of one spoken reply (Step 26.4). Picks the voice and how numbers, times and dates are read.
public enum SpokenLanguage: String, Sendable, Codable, CaseIterable {
    /// English (Indian English conventions: lakh/crore for rupees).
    case english
    /// Hindi-English in Roman script ("saade paanch baje"). Spoken with an en-IN voice by default.
    case hinglish
    /// Devanagari Hindi/Hinglish. Spoken with a hi-IN voice; digits are left to the voice.
    case hindi
}

/// A system voice identifier (`AVSpeechSynthesisVoice.identifier` for Apple voices).
public struct VoiceID: RawRepresentable, Sendable, Hashable, Codable, CustomStringConvertible,
    ExpressibleByStringLiteral
{
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }
    public var description: String { rawValue }
}

/// Voice quality tiers, lowest first (Apple: compact/default, Enhanced, Premium).
public enum VoiceQuality: Int, Sendable, Codable, Comparable, CaseIterable {
    case standard = 1
    case enhanced = 2
    case premium = 3

    public static func < (lhs: VoiceQuality, rhs: VoiceQuality) -> Bool { lhs.rawValue < rhs.rawValue }

    /// Plain label for Settings/onboarding (Appendix K: no jargon).
    public var label: String {
        switch self {
        case .standard: return "Standard"
        case .enhanced: return "Enhanced"
        case .premium: return "Premium"
        }
    }
}

/// One installed voice, as listed for the onboarding "pick 3" step and Settings.
public struct VoiceInfo: Sendable, Hashable, Identifiable, Codable {
    public enum Gender: String, Sendable, Codable { case female, male, unspecified }

    public let id: VoiceID
    public let name: String
    /// BCP-47 tag, e.g. `en-IN`, `hi-IN`.
    public let language: String
    public let quality: VoiceQuality
    public let gender: Gender
    /// Novelty voices (Bells, Zarvox, …) are never picked.
    public let isNovelty: Bool
    /// Personal Voice needs separate authorization; never auto-picked.
    public let isPersonal: Bool
    /// Other BCP-47 tags this voice reads natively (Supertonic: `hi-IN` besides English).
    public let alsoSpeaks: [String]

    public init(
        id: VoiceID, name: String, language: String, quality: VoiceQuality, gender: Gender = .unspecified,
        isNovelty: Bool = false, isPersonal: Bool = false, alsoSpeaks: [String] = []
    ) {
        self.id = id
        self.name = name
        self.language = language
        self.quality = quality
        self.gender = gender
        self.isNovelty = isNovelty
        self.isPersonal = isPersonal
        self.alsoSpeaks = alsoSpeaks
    }

    private enum CodingKeys: String, CodingKey { case id, name, language, quality, gender, isNovelty, isPersonal, alsoSpeaks }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(VoiceID.self, forKey: .id), name: try c.decode(String.self, forKey: .name),
            language: try c.decode(String.self, forKey: .language), quality: try c.decode(VoiceQuality.self, forKey: .quality),
            gender: try c.decodeIfPresent(Gender.self, forKey: .gender) ?? .unspecified,
            isNovelty: try c.decodeIfPresent(Bool.self, forKey: .isNovelty) ?? false,
            isPersonal: try c.decodeIfPresent(Bool.self, forKey: .isPersonal) ?? false,
            alsoSpeaks: try c.decodeIfPresent([String].self, forKey: .alsoSpeaks) ?? [])
    }

    /// Whether the voice reads `locale` (its own language or one it also speaks).
    public func speaks(_ locale: String) -> Bool { language == locale || alsoSpeaks.contains(locale) }

    /// Reads Devanagari Hindi (Apple hi-IN voices, Supertonic).
    public var speaksHindi: Bool { speaks("hi-IN") }

    /// Eloquence (Eddy, Flo, …) and legacy MacinTalk voices (Fred, Kathy, …) sound robotic: ranked last.
    public var isLowFidelity: Bool {
        let lower = id.rawValue.lowercased()
        return lower.contains("eloquence") || lower.contains("com.apple.speech.synthesis.voice.")
    }
}

/// PCM audio produced by an engine, already in the requested output format.
///
/// `@unchecked Sendable`: the engine hands over a freshly allocated buffer and never touches it again;
/// the receiver owns it from then on.
public struct SpeechAudio: @unchecked Sendable {
    public let buffer: AVAudioPCMBuffer
    public init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
    public var frames: Int { Int(buffer.frameLength) }
    public var duration: Duration {
        .milliseconds(Int64((Double(buffer.frameLength) / buffer.format.sampleRate * 1_000).rounded()))
    }
}

/// One synthesis job.
public struct SynthesisRequest: Sendable, Equatable {
    /// Already normalized text (see `SpeechText`).
    public var text: String
    public var voice: VoiceID
    /// Speed multiplier: 1.0 = the voice's normal rate; Settings default 1.05.
    public var rate: Double
    /// Output sample rate (the speech node's format). Buffers come back mono Float32 at this rate.
    public var sampleRate: Double
    /// Model-specific settings for this voice (expressiveness, quality steps); engines ignore what they lack.
    public var options: VoiceOptions

    public init(text: String, voice: VoiceID, rate: Double = 1.05, sampleRate: Double = 48_000,
                options: VoiceOptions = VoiceOptions()) {
        self.text = text
        self.voice = voice
        self.rate = rate
        self.sampleRate = sampleRate
        self.options = options
    }
}

/// A text-to-speech engine (Step 10.1): Phonon by default, Apple voices, and the voice library's downloads.
public protocol SpeechEngine: Sendable {
    /// Streams PCM buffers for `request.text` as they are rendered (mono Float32 at `request.sampleRate`).
    /// Cancelling the consuming task stops synthesis. Errors are `OmiError(.voiceFailed)`.
    func synthesize(_ request: SynthesisRequest) -> AsyncThrowingStream<SpeechAudio, any Error>

    /// Installed voices usable by this engine.
    func availableVoices() -> [VoiceInfo]
}

extension SpeechEngine {
    /// Renders the whole text into one buffer (the Step 10.1 signature; tests and previews).
    public func synthesize(_ text: String, voice: VoiceID, rate: Double = 1.05, sampleRate: Double = 48_000)
        async throws -> AVAudioPCMBuffer
    {
        var parts: [AVAudioPCMBuffer] = []
        for try await audio in synthesize(SynthesisRequest(text: text, voice: voice, rate: rate, sampleRate: sampleRate)) {
            parts.append(audio.buffer)
        }
        let format = AudioFormatFactory.monoFloat(sampleRate: sampleRate)
        let total = parts.reduce(0) { $0 + Int($1.frameLength) }
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(total, 1))),
            let dst = out.floatChannelData?[0]
        else { throw OmiError(.voiceFailed, underlying: "buffer allocation failed") }
        var offset = 0
        for part in parts {
            guard let src = part.floatChannelData?[0] else { continue }
            let n = Int(part.frameLength)
            (dst + offset).update(from: src, count: n)
            offset += n
        }
        out.frameLength = AVAudioFrameCount(offset)
        return out
    }
}

/// Where Omi's speech is coming out — decides barge-in strictness (Step 10.8) and echo expectations.
public protocol SpeechOutput: Sendable {
    /// Schedules `audio` after everything already queued; returns an id reported back in `events`.
    func enqueue(_ audio: SpeechAudio) async throws -> Int
    /// Fades out and drops everything queued.
    func stop(fadeMs: Int) async
    /// The output sample rate buffers should have.
    func sampleRate() async -> Double
    /// Playback events (single consumer: the `SpeechQueue`).
    var events: AsyncStream<SpeechPlaybackEvent> { get }
}

enum AudioFormatFactory {
    static func monoFloat(sampleRate: Double) -> AVAudioFormat {
        AudioFormat.makeMonoFloat(sampleRate: sampleRate)
    }

    /// `ms` of silence in the mono Float32 format at `sampleRate`.
    static func silence(ms: Int, sampleRate: Double) -> AVAudioPCMBuffer? {
        let format = monoFloat(sampleRate: sampleRate)
        let frames = AVAudioFrameCount(max(1, Int(sampleRate * Double(ms) / 1_000)))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
            let data = buffer.floatChannelData?[0]
        else { return nil }
        data.update(repeating: 0, count: Int(frames))
        buffer.frameLength = frames
        return buffer
    }
}
