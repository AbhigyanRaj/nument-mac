import AVFoundation
import CoreML
import Foundation
import KokoroTTS

enum TTSSpike {
    static let sentence12 = "Your meeting with the design team starts in ten minutes, on Google Meet."
    static let hinglishRoman = "Haan, maa ko bol diya ki tum das minute mein pahunch rahe ho."
    static let hinglishDeva = "हाँ, माँ को बोल दिया कि तुम दस मिनट में पहुँच रहे हो।"

    static func fetch() async throws {
        _ = try await KokoroTTSModel.fromPretrained(warmUp: false)
        print("downloaded Kokoro-82M Core ML")
    }

    static func kokoro(_ args: Args) async throws {
        let outDir = Results.url.deletingLastPathComponent().appendingPathComponent("tts")
        let label = args.string("label", "")
        let rss0 = RSS.footprintMB, sys0 = RSS.systemUsedMB
        let (loaded, loadMs) = try await timedAsync { try await KokoroTTSModel.fromPretrained(offlineMode: true, computeUnits: QwenSpike.units(args.options["units"], .all), warmUp: false) }
        var tts: KokoroTTSModel? = loaded
        let rssLoaded = RSS.footprintMB
        let (_, warmMs) = try timed { try tts!.warmUp() }
        let rssWarm = RSS.footprintMB
        let voices = tts!.availableVoices
        print("Kokoro [units \(args.string("units", "all"))] load \(f1(loadMs)) ms (\(label)), warmUp \(f1(warmMs)) ms, footprint \(f1(rss0))→\(f1(rssLoaded))→\(f1(rssWarm)) MB; \(voices.count) voices")

        struct Case { let name: String; let text: String; let voice: String; let lang: String }
        let cases = [
            Case(name: "en-12w-af_heart", text: sentence12, voice: "af_heart", lang: "en"),
            Case(name: "en-12w-bf_emma", text: sentence12, voice: "bf_emma", lang: "en"),
            Case(name: "en-12w-am_michael", text: sentence12, voice: "am_michael", lang: "en"),
            Case(name: "hinglish-roman-af_heart", text: hinglishRoman, voice: "af_heart", lang: "en"),
            Case(name: "hinglish-deva-hf_alpha", text: hinglishDeva, voice: "hf_alpha", lang: "hi"),
            Case(name: "hinglish-deva-hm_omega", text: hinglishDeva, voice: "hm_omega", lang: "hi"),
        ].filter { voices.contains($0.voice) }
        var rows: [[String]] = []
        var json: [[String: Any]] = []
        for c in cases {
            let (first, firstMs) = try autoreleasepool { try timed { try tts!.synthesize(text: c.text, voice: c.voice, language: c.lang) } }
            var times: [Double] = []
            for _ in 0..<5 { times.append(try autoreleasepool { try timed { _ = try tts!.synthesize(text: c.text, voice: c.voice, language: c.lang) }.1 }) }
            let s = Stats(times)
            let dur = Double(first.count) / Double(KokoroTTSModel.outputSampleRate)
            try writeWav(first, sampleRate: Double(KokoroTTSModel.outputSampleRate), to: outDir.appendingPathComponent("kokoro-\(c.name).wav"))
            rows.append([c.name, f1(firstMs), f1(s.p50), f1(s.p95), f1(dur), f3(s.p50 / 1000 / dur)])
            json.append(["case": c.name, "firstMs": firstMs, "p50Ms": s.p50, "p95Ms": s.p95, "audioS": dur])
        }
        table(["case", "1st call ms", "p50 ms", "p95 ms", "audio s", "RTF"], rows)
        let peak = RSS.peakMB, sysLoaded = RSS.systemUsedMB
        tts = nil
        try? await Task.sleep(for: .seconds(2))
        let rssUnloaded = RSS.footprintMB
        print("footprint loaded \(f1(rssWarm)) MB, lifetime peak \(f1(peak)) MB, after unload \(f1(rssUnloaded)) MB; system used Δ loaded \(f1(sysLoaded - sys0)) MB, after unload \(f1(RSS.systemUsedMB - sys0)) MB")
        print("WAVs → \(outDir.path)")
        Results.append("tts-kokoro", ["label": label, "units": args.string("units", "all"), "loadMs": loadMs, "warmUpMs": warmMs, "rssBeforeMB": rss0,
                                      "rssLoadedMB": rssWarm, "rssPeakMB": peak, "rssAfterUnloadMB": rssUnloaded,
                                      "cases": json])
    }

    // MARK: Apple voices

    static func qualityName(_ q: AVSpeechSynthesisVoiceQuality) -> String {
        switch q { case .premium: "premium"; case .enhanced: "enhanced"; default: "default" }
    }

    @MainActor
    static func apple(_ args: Args) async throws {
        let langs = ["en-IN", "en-US", "en-GB", "hi-IN"]
        let all = AVSpeechSynthesisVoice.speechVoices().filter { langs.contains($0.language) }
        var rows: [[String]] = []
        for v in all.sorted(by: { ($0.language, $1.quality.rawValue, $0.name) < ($1.language, $0.quality.rawValue, $1.name) }) {
            let novelty = v.voiceTraits.contains(.isNoveltyVoice)
            if novelty && !args.flags.contains("all") { continue }
            rows.append([v.language, v.name, qualityName(v.quality), v.gender == .female ? "F" : v.gender == .male ? "M" : "?",
                         v.voiceTraits.contains(.isPersonalVoice) ? "personal" : "", v.identifier])
        }
        table(["lang", "name", "quality", "g", "", "identifier"], rows)
        let byQ = Dictionary(grouping: all.filter { !$0.voiceTraits.contains(.isNoveltyVoice) }, by: { "\($0.language) \(qualityName($0.quality))" }).mapValues(\.count)
        print("\ncounts (excluding novelty voices): " + byQ.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", "))

        // Time to first PCM buffer via write(_:toBufferCallback:) for the best voice per language.
        var lat: [[String]] = []
        var json: [[String: Any]] = []
        for (lang, text) in [("en-IN", sentence12), ("en-US", sentence12), ("en-GB", sentence12), ("hi-IN", hinglishDeva)] {
            guard let v = all.filter({ $0.language == lang && !$0.voiceTraits.contains(.isNoveltyVoice) })
                .max(by: { $0.quality.rawValue < $1.quality.rawValue }) else { continue }
            var firsts: [Double] = [], totals: [Double] = []
            var audioS = 0.0
            for _ in 0..<4 {
                let r = await firstBuffer(text: text, voice: v)
                firsts.append(r.firstMs); totals.append(r.totalMs); audioS = r.audioS
            }
            lat.append([lang, v.name, qualityName(v.quality), f1(firsts[0]), f1(Stats(Array(firsts.dropFirst())).p50), f1(Stats(totals).p50), f1(audioS)])
            json.append(["lang": lang, "voice": v.name, "quality": qualityName(v.quality), "firstColdMs": firsts[0],
                         "firstP50Ms": Stats(Array(firsts.dropFirst())).p50, "totalP50Ms": Stats(totals).p50, "audioS": audioS])
        }
        print("\nAVSpeechSynthesizer.write time to first PCM buffer:")
        table(["lang", "voice", "quality", "1st (cold) ms", "p50 ms", "full render ms", "audio s"], lat)
        Results.append("tts-apple", ["voices": rows.map { ["lang": $0[0], "name": $0[1], "quality": $0[2]] }, "latency": json])
    }

    @MainActor
    static func firstBuffer(text: String, voice: AVSpeechSynthesisVoice) async -> (firstMs: Double, totalMs: Double, audioS: Double) {
        let synth = AVSpeechSynthesizer()
        let utt = AVSpeechUtterance(string: text)
        utt.voice = voice
        return await withCheckedContinuation { cont in
            let sw = Stopwatch()
            var first: Double?
            var frames = 0.0
            var rate = 22_050.0
            var done = false
            synth.write(utt) { buf in
                _ = synth  // keep the synthesizer alive until rendering ends
                guard let pcm = buf as? AVAudioPCMBuffer else { return }
                if pcm.frameLength == 0 {
                    if !done { done = true; cont.resume(returning: (first ?? sw.ms, sw.ms, frames / rate)) }
                    return
                }
                if first == nil { first = sw.ms }
                frames += Double(pcm.frameLength); rate = pcm.format.sampleRate
            }
        }
    }
}
