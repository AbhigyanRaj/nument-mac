import AVFoundation
import OmiAudio
import OmiFoundation
import OmiTTS

/// Setup's sound: calm ambient music generated in code, and Omi's spoken guide in its own voice.
/// Its own output-only AVAudioEngine (never touches the microphone). Music fades in on open, ducks to 30% while
/// Omi speaks, goes silent while you record your voice, and fades out on close or when the window is hidden.
@MainActor
final class OnboardingSound {
    static let mutedKey = "onboarding.soundMuted"

    /// Mute for the voice guide and music (voice previews you click still play). Remembered.
    var muted: Bool {
        didSet {
            OmiIdentifiers.defaults.set(muted, forKey: Self.mutedKey)
            if muted, preview == nil { stopSpeaking() }
            retarget()
        }
    }
    /// The app's speech engine (shared with Omi's replies so voices load once). Nil = make one.
    var speechEngine: () -> (any SpeechEngine)? = { nil }
    /// (speaking, preview voice id or nil for the guide)
    var onSpeaking: (Bool, String?) -> Void = { _, _ in }

    private let engine = AVAudioEngine()
    private let pad = PadSynth(sampleRate: 48_000)
    private let filter = AVAudioUnitEQ(numberOfBands: 1)
    private let reverb = AVAudioUnitReverb()
    private let musicBus = AVAudioMixerNode()
    private let voice = AVAudioPlayerNode()
    private var built = false
    private var visible = false
    private var closing = false
    private var speaking = false
    private var preview: String?
    private var recording = false
    private var level: Float = 0
    private var target: Float = 0
    private var timer: Timer?
    private var silentTicks = 0
    private var speakTask: Task<Void, Never>?
    private var token = 0
    private var ownEngine: RoutedSpeechEngine?

    init() {
        muted = OmiIdentifiers.defaults.bool(forKey: Self.mutedKey)
    }

    // MARK: lifecycle

    /// The window appeared (or became visible again).
    func start() {
        closing = false
        visible = true
        build()
        if !engine.isRunning { try? engine.start() }
        startTimer()
        retarget()
    }

    /// The window is hidden behind others / minimised: fade the music out; resume when it's back.
    func setVisible(_ v: Bool) {
        guard !closing, v != visible else { return }
        visible = v
        if !v { stopSpeaking() } else if !engine.isRunning { try? engine.start() }
        retarget()
    }

    /// Setup finished or closed: fade everything out, then stop the engine.
    func stop() {
        closing = true
        visible = false
        stopSpeaking()
        retarget()
    }

    /// While the owner records a phrase nothing may play (it would end up in the voice print).
    func setRecording(_ r: Bool) {
        recording = r
        if r { stopSpeaking() }
        retarget()
    }

    // MARK: speech

    /// Says `text` in `voiceID`. `preview` marks a voice preview (plays even when muted).
    func speak(_ text: String, voice voiceID: String, preview: String? = nil) {
        guard visible, !recording, !forcedMute, preview != nil || !muted else { return }
        stopSpeaking()
        token += 1
        let my = token
        guard let tts = speechEngine() ?? fallbackEngine() else { return }
        build()
        if !engine.isRunning { try? engine.start() }
        startTimer()
        voice.play()
        speaking = true
        self.preview = preview
        onSpeaking(true, preview)
        retarget()
        let request = SynthesisRequest(text: text, voice: VoiceID(voiceID), rate: 1.0, sampleRate: 48_000)
        let player = voice
        speakTask = Task { [weak self] in
            var scheduled = false
            do {
                for try await audio in tts.synthesize(request) {
                    if Task.isCancelled { return }
                    player.scheduleBuffer(audio.buffer, completionHandler: nil)
                    scheduled = true
                }
            } catch {}
            guard !Task.isCancelled, let self, self.token == my else { return }
            guard scheduled, let marker = AVAudioPCMBuffer(pcmFormat: AudioFormat.makeMonoFloat(sampleRate: 48_000), frameCapacity: 480)
            else { self.finished(my); return }
            marker.frameLength = 480
            marker.floatChannelData?[0].update(repeating: 0, count: 480)
            player.scheduleBuffer(marker, completionCallbackType: .dataPlayedBack) { @Sendable _ in
                Task { @MainActor [weak self] in self?.finished(my) }
            }
        }
    }

    /// Stops Omi's guide line (the owner acted first); a voice preview they asked for keeps playing.
    func stopGuide() {
        guard speaking, preview == nil else { return }
        stopSpeaking()
    }

    func stopSpeaking() {
        token += 1
        speakTask?.cancel()
        speakTask = nil
        if built { voice.stop() }
        guard speaking else { return }
        speaking = false
        preview = nil
        onSpeaking(false, nil)
        retarget()
    }

    /// Loads the voice model ahead of the first line.
    func prewarm(voice id: String) {
        guard let tts = (speechEngine() ?? fallbackEngine()) as? RoutedSpeechEngine else { return }
        Task { await tts.prewarm(voice: VoiceID(id)) }
    }

    private func finished(_ my: Int) {
        guard my == token, speaking else { return }
        speaking = false
        preview = nil
        onSpeaking(false, nil)
        retarget()
    }

    private func fallbackEngine() -> (any SpeechEngine)? {
        if ownEngine == nil { ownEngine = RoutedSpeechEngine() }
        return ownEngine
    }

    // MARK: graph and level

    private func build() {
        guard !built else { return }
        built = true
        let stereo = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let source = Self.makeSource(pad, format: stereo)
        [source, filter, reverb, musicBus, voice].forEach(engine.attach)
        let band = filter.bands[0]
        band.filterType = .lowPass
        band.frequency = 1_400
        band.bandwidth = 0.8
        band.bypass = false
        reverb.loadFactoryPreset(.largeHall2)
        reverb.wetDryMix = 48
        engine.connect(source, to: filter, format: stereo)
        engine.connect(filter, to: reverb, format: stereo)
        engine.connect(reverb, to: musicBus, format: stereo)
        engine.connect(musicBus, to: engine.mainMixerNode, format: stereo)
        engine.connect(voice, to: engine.mainMixerNode, format: AudioFormat.makeMonoFloat(sampleRate: 48_000))
        musicBus.outputVolume = 0
        voice.volume = 0.9
        engine.prepare()
    }

    /// The render block runs on the audio thread: built outside the main actor so it isn't main-isolated.
    nonisolated private static func makeSource(_ pad: PadSynth, format: AVAudioFormat) -> AVAudioSourceNode {
        AVAudioSourceNode(format: format) { _, _, frames, list -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            guard let l = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            let r = buffers.count > 1 ? buffers[1].mData?.assumingMemoryBound(to: Float.self) : nil
            pad.render(Int(frames), l, r)
            return noErr
        }
    }

    /// OMI_TTS_MUTE=1 (mock screenshots, tests): silent without changing the saved preference.
    private let forcedMute = ProcessInfo.processInfo.environment["OMI_TTS_MUTE"] == "1"

    private func retarget() {
        target = (muted || forcedMute || !visible || recording) ? 0 : (speaking ? 0.3 : 1)
        startTimer()
    }

    private func startTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func tick() {
        // Fade in slowly (≈3 s), duck quickly (≈0.4 s), fade out on close (≈1.5 s).
        let tau: Float = target > level ? (speaking ? 0.5 : 1.0) : (closing || !visible ? 0.45 : 0.14)
        level += (target - level) * (1 - exp(-(1.0 / 30) / tau))
        if abs(target - level) < 0.001 { level = target }
        if built { musicBus.outputVolume = level }
        if level == 0, target == 0, !speaking {
            silentTicks += 1
            if silentTicks > 15 {
                timer?.invalidate(); timer = nil; silentTicks = 0
                if closing || !visible { engine.pause() }
                if closing { engine.stop() }
            }
        } else {
            silentTicks = 0
        }
    }
}

/// A warm pad: a slow Cmaj9 → Am9 → Fmaj9 → Gsus2 progression, 8 s per chord with long overlapping swells.
/// Each note is a pair of slightly detuned sine/triangle voices with a gentle tremolo. About -26 dBFS.
final class PadSynth: @unchecked Sendable {
    private let sampleRate: Double
    private var sampleTime: Double = 0
    private let chordSeconds = 8.0
    private let gain = 0.2
    private let chords: [[Double]] = [
        [130.81, 196.00, 246.94, 293.66, 329.63],   // Cmaj9: C3 G3 B3 D4 E4
        [110.00, 164.81, 196.00, 246.94, 261.63],   // Am9:   A2 E3 G3 B3 C4
        [87.31, 130.81, 164.81, 196.00, 220.00],    // Fmaj9: F2 C3 E3 G3 A3
        [98.00, 146.83, 196.00, 220.00, 293.66],    // Gsus2: G2 D3 G3 A3 D4
    ]

    init(sampleRate: Double) { self.sampleRate = sampleRate }

    /// Swell in over 3 s, hold, release over 4 s into the next chord.
    private func envelope(_ x: Double) -> Double {
        func smooth(_ v: Double) -> Double { let c = min(1, max(0, v)); return c * c * (3 - 2 * c) }
        if x < 0 { return 0 }
        if x < 3 { return smooth(x / 3) }
        if x < chordSeconds { return 1 }
        return 1 - smooth((x - chordSeconds) / 4)
    }

    func render(_ frames: Int, _ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>?) {
        let twoPi = 2 * Double.pi
        for n in 0..<frames {
            let t = sampleTime / sampleRate
            let k = Int(t / chordSeconds)
            var l = 0.0, r = 0.0
            for layer in 0..<2 {
                let idx = k - layer
                guard idx >= 0 else { continue }
                let env = envelope(t - Double(idx) * chordSeconds)
                guard env > 0 else { continue }
                let notes = chords[idx % chords.count]
                for (j, f) in notes.enumerated() {
                    let up = f * 1.0017, down = f * 0.9983               // ±3 cents
                    let sUp = sin(twoPi * up * t), sDown = sin(twoPi * down * t)
                    let frac = (down * t).truncatingRemainder(dividingBy: 1)
                    let tri = 4 * abs(frac - 0.5) - 1
                    let trem = 0.82 + 0.18 * sin(twoPi * (0.06 + 0.017 * Double(j)) * t + Double(j))
                    let weight = (j == 0 ? 1.0 : 0.75) * env * trem
                    l += weight * (0.62 * sUp + 0.38 * 0.6 * tri)
                    r += weight * (0.62 * sDown + 0.38 * 0.6 * tri)
                }
            }
            left[n] = Float(l / 5 * gain)
            right?[n] = Float(r / 5 * gain)
            sampleTime += 1
        }
    }
}
