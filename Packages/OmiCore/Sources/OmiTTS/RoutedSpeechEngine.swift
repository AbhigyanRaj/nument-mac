import Foundation

/// Routes each voice to its engine by id prefix ("phonon:…" → Phonon, else Apple). One active voice at a time;
/// the others stay unloaded.
public final class RoutedSpeechEngine: SpeechEngine, @unchecked Sendable {
    public let phonon: PhononSpeechEngine
    public let apple: AppleSpeechEngine

    public init(phonon: PhononSpeechEngine = PhononSpeechEngine(), apple: AppleSpeechEngine = AppleSpeechEngine()) {
        self.phonon = phonon
        self.apple = apple
    }

    public func synthesize(_ request: SynthesisRequest) -> AsyncThrowingStream<SpeechAudio, any Error> {
        request.voice.rawValue.hasPrefix("phonon:") ? phonon.synthesize(request) : apple.synthesize(request)
    }

    public func availableVoices() -> [VoiceInfo] { phonon.availableVoices() + apple.availableVoices() }

    public func prewarm(voice: VoiceID) async {
        if voice.rawValue.hasPrefix("phonon:") { await phonon.prewarm(voice: voice) } else { await apple.prewarm(voice: voice) }
    }
}
