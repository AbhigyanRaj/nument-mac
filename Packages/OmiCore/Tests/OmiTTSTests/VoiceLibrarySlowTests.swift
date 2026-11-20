@preconcurrency import AVFoundation
import Darwin
import Foundation
import Testing
import FluidAudio
@testable import OmiTTS

/// Installs the shipped packs into the real models folder from their pinned URLs (end-to-end check of every URL
/// and checksum). `OMI_VOICE_INSTALL=kokoro-82m,pocket-tts,supertonic-3`.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OMI_VOICE_INSTALL"] != nil))
struct VoicePackInstallTests {
    @Test func installRequestedPacks() async throws {
        let ids = (ProcessInfo.processInfo.environment["OMI_VOICE_INSTALL"] ?? "").split(separator: ",").map(String.init)
        let lib = VoiceLibrary.shared
        for id in ids {
            let t0 = ContinuousClock.now
            try await lib.install(id)
            print("VOICEPACK installed \(id) \(lib.pack(id)!.size / 1_000_000) MB in \(ContinuousClock.now - t0)")
            #expect(lib.status(id) == .ready)
        }
    }
}

/// Real models (OMI_SLOW=1, packs installed): load time, first audio, real-time factor and memory per voice.
/// One engine at a time, unloaded before the next (as in the app).
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OMI_SLOW"] == "1"))
struct VoiceLibrarySlowTests {
    static let line = "Hmm, let me check. Your meeting with the design team starts in ten minutes on Google Meet. Want me to open it?"

    /// Physical footprint of this process (what Activity Monitor shows), MB.
    static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : -1
    }

    func measure(_ name: String, engine: any UnloadableSpeechEngine, voice: VoiceID, options: VoiceOptions = VoiceOptions(),
                 wav: String? = nil, text: String = Self.line, minAudio: Double = 3) async throws {
        let before = Self.footprintMB()
        let t0 = ContinuousClock.now
        for try await _ in engine.synthesize(SynthesisRequest(text: "Okay.", voice: voice, sampleRate: 48_000, options: options)) {}
        let load = ContinuousClock.now - t0
        var results: [(first: Duration, total: Duration, audio: Double)] = []
        var samples: [Float] = []
        for _ in 0..<3 {
            var first: Duration?
            var frames = 0
            samples = []
            let start = ContinuousClock.now
            for try await a in engine.synthesize(SynthesisRequest(text: text, voice: voice, sampleRate: 48_000, options: options)) {
                if first == nil { first = ContinuousClock.now - start }
                frames += a.frames
                samples += Array(UnsafeBufferPointer(start: a.buffer.floatChannelData![0], count: a.frames))
            }
            results.append((first ?? .zero, ContinuousClock.now - start, Double(frames) / 48_000))
        }
        let peak = Self.footprintMB()
        let best = results.min { $0.first < $1.first }!
        let ms = { (d: Duration) in Int(Double(d.components.seconds) * 1_000 + Double(d.components.attoseconds) / 1e15) }
        let rtf = Double(ms(best.total)) / 1_000 / best.audio
        print(String(format: "VOICEBENCH %@ load+warm %d ms, first audio %d ms (runs: %@), RTF %.2f, audio %.1f s, footprint %d -> %d MB",
                     name, ms(load), ms(best.first), results.map { "\(ms($0.first))" }.joined(separator: "/"), rtf, best.audio, before, peak))
        #expect(best.audio > minAudio)
        let rms = (samples.reduce(0) { $0 + $1 * $1 } / Float(max(samples.count, 1))).squareRoot()
        print(String(format: "VOICEBENCH %@ rms %.3f", name, rms))
        #expect(rms > 0.01, "not silence")
        if let dir = ProcessInfo.processInfo.environment["OMI_VOICE_WAV_DIR"] ?? wav {
            let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
            let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(samples.count))!
            buf.frameLength = AVAudioFrameCount(samples.count)
            samples.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
            let file = try AVAudioFile(forWriting: URL(fileURLWithPath: dir).appendingPathComponent("\(name).wav"), settings: fmt.settings)
            try file.write(from: buf)
        }
        await engine.unload()
        try await Task.sleep(for: .seconds(1))
        print("VOICEBENCH \(name) after unload footprint \(Self.footprintMB()) MB")
    }

    @Test func juniper() async throws {
        guard PhononSpeechEngine.isInstalled else { return }
        try await measure("phonon-juniper", engine: PhononSpeechEngine(), voice: PhononSpeechEngine.defaultVoice)
    }

    @Test func kokoro() async throws {
        guard VoiceLibrary.shared.isReady("kokoro-82m") else { return }
        let env = ProcessInfo.processInfo.environment["OMI_KOKORO_UNITS"]
        let e = KokoroSpeechEngine(computeUnits: env == "gpu" ? .cpuAndGpu : env == "cpu" ? .cpuOnly : .default)
        try await measure("kokoro-heart", engine: e, voice: "kokoro:af_heart")
        try await measure("kokoro-bella", engine: e, voice: "kokoro:af_bella")
    }

    @Test func pocket() async throws {
        guard VoiceLibrary.shared.isReady("pocket-tts") else { return }
        let env = ProcessInfo.processInfo.environment["OMI_POCKET_UNITS"]
        let e = PocketSpeechEngine(computeUnits: env == "ane" ? .default : env == "gpu" ? .uniform(.cpuAndGPU) : PocketSpeechEngine.defaultComputeUnits)
        try await measure("pocket-alba", engine: e, voice: "pocket:alba")
    }

    @Test func supertonic() async throws {
        guard VoiceLibrary.shared.isReady("supertonic-3") else { return }
        let e = SupertonicSpeechEngine()
        for steps in [3, 5, 8] {
            try await measure("supertonic-f1-\(steps)steps", engine: e, voice: "supertonic:F1", options: VoiceOptions(qualitySteps: steps))
        }
    }

    /// Hindi with Supertonic 3 (the owner's F1 and M1). Brings an older install up to date first (fetches M1 only).
    @Test func supertonicHindi() async throws {
        let lib = VoiceLibrary.shared
        if lib.isOutdated("supertonic-3") {
            let t0 = ContinuousClock.now
            try await lib.install("supertonic-3")
            print("VOICEBENCH supertonic-3 updated in place in \(ContinuousClock.now - t0)")
        }
        guard lib.isReady("supertonic-3") else { return }
        let e = SupertonicSpeechEngine()
        let hindi = "नमस्ते, मैं ओमी हूँ। बताइए, क्या करना है? आपकी अगली मीटिंग दस मिनट में गूगल मीट पर है।"
        for voice in ["F1", "M1"] {
            try await measure("supertonic-hindi-\(voice)", engine: e, voice: VoiceID("supertonic:\(voice)"), text: hindi, minAudio: 2.5)
        }
    }

    /// Load → speak → unload three times per engine: memory after unload should stay flat (no leak).
    @Test func unloadCycles() async throws {
        guard ProcessInfo.processInfo.environment["OMI_VOICE_CYCLES"] == "1" else { return }
        let engines: [(String, any UnloadableSpeechEngine, VoiceID)] = [
            ("pocket", PocketSpeechEngine(), "pocket:alba"), ("kokoro", KokoroSpeechEngine(), "kokoro:af_heart"),
            ("supertonic", SupertonicSpeechEngine(), "supertonic:F1"),
        ]
        for (name, e, v) in engines {
            var line: [Int] = []
            for _ in 0..<3 {
                for try await _ in e.synthesize(SynthesisRequest(text: Self.line, voice: v)) {}
                line.append(Self.footprintMB())
                await e.unload()
                try await Task.sleep(for: .seconds(3))
                line.append(Self.footprintMB())
            }
            print("VOICEBENCH cycles \(name) loaded/unloaded MB: \(line.map(String.init).joined(separator: " "))")
        }
    }

    /// Repeated Kokoro calls: the macOS 26.4/26.5 BNNS crash (FluidAudio #844) shows up as a process crash here.
    @Test func kokoroSoak() async throws {
        guard ProcessInfo.processInfo.environment["OMI_KOKORO_SOAK"] == "1", VoiceLibrary.shared.isReady("kokoro-82m") else { return }
        let e = KokoroSpeechEngine()
        for i in 0..<60 {
            for try await _ in e.synthesize(SynthesisRequest(text: "Call number \(i). " + Self.line, voice: "kokoro:af_heart")) {}
        }
        print("VOICEBENCH kokoro soak: 60 calls (~180 sentences) without a crash")
    }
}
