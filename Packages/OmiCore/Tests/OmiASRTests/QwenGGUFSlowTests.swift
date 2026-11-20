@preconcurrency import AVFAudio
import Darwin
import Foundation
import Testing
@testable import OmiASR

/// Real Qwen3-ASR GGUF runs + measurements (docs/spike-asr-gguf.md). Needs the dylib from
/// Scripts/build-qwen-asr.sh and the model in ~/Library/Application Support/Omi/models/qwen3-asr-gguf/.
///   cd Packages/OmiCore && OMI_SLOW=1 ../../Scripts/swift-test.sh -j 2 --filter QwenGGUF
/// Env: OMI_QWEN_CPU=1 (CPU backend), OMI_QWEN_RUNS (timed runs per clip, default 3).
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OMI_SLOW"] == "1"))
struct QwenGGUFSlowTests {
    static let repo = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let dylib = repo.appending(path: "build/qwen-asr/lib/libtranscribe.dylib")
    static let fixtures = repo.appending(path: "Tools/omi-spike/fixtures")

    struct Fixture {
        let file: String
        let reference: String
    }

    static func fixtureIndex() throws -> [String: String] {
        let tsv = try String(contentsOf: fixtures.appending(path: "index.tsv"), encoding: .utf8)
        var out: [String: String] = [:]
        for line in tsv.split(separator: "\n").dropFirst() {
            let cols = line.split(separator: "\t", omittingEmptySubsequences: false)
            if cols.count >= 3 { out[String(cols[0])] = String(cols[2]) }
        }
        return out
    }

    static func samples(_ file: String) throws -> [Float] {
        let f = try AVAudioFile(forReading: fixtures.appending(path: file), commonFormat: .pcmFormatFloat32, interleaved: false)
        #expect(f.processingFormat.sampleRate == 16_000 && f.processingFormat.channelCount == 1)
        let buf = try #require(AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)))
        try f.read(into: buf)
        return Array(UnsafeBufferPointer(start: buf.floatChannelData![0], count: Int(buf.frameLength)))
    }

    /// phys_footprint now and lifetime peak, plus resident size (includes the mmapped GGUF pages that
    /// phys_footprint leaves out), in MB.
    static func footprint() -> (now: Double, peak: Double, rss: Double) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        guard kr == KERN_SUCCESS else { return (0, 0, 0) }
        let mb = { (v: UInt64) in Double(v) / 1_048_576 }
        return (mb(info.phys_footprint), mb(UInt64(info.ledger_phys_footprint_peak)), mb(info.resident_size))
    }

    /// System-wide (wired, active+compressed, file-backed) in MB — noisy (other apps), but shows the weights
    /// that per-process numbers miss.
    static func system() -> (wired: Double, anon: Double, file: Double) {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
        }
        guard kr == KERN_SUCCESS else { return (0, 0, 0) }
        let page = Double(getpagesize()) / 1_048_576
        return (Double(stats.wire_count) * page, Double(stats.internal_page_count + stats.compressor_page_count) * page,
                Double(stats.external_page_count) * page)
    }

    static func words(_ s: String) -> [String] {
        let keep = CharacterSet.alphanumerics.union(.nonBaseCharacters)
        let cleaned = String(String.UnicodeScalarView(s.lowercased().unicodeScalars.map { keep.contains($0) ? $0 : " " }))
        return cleaned.split(separator: " ").map(String.init)
    }

    static func wer(_ ref: String, _ hyp: String) -> Double {
        let r = words(ref), h = words(hyp)
        guard !r.isEmpty else { return h.isEmpty ? 0 : 1 }
        var d = Array(0...h.count)
        for i in 1...r.count {
            var prev = d[0]
            d[0] = i
            for j in stride(from: 1, through: h.count, by: 1) {
                let tmp = d[j]
                d[j] = min(d[j] + 1, d[j - 1] + 1, prev + (r[i - 1] == h[j - 1] ? 0 : 1))
                prev = tmp
            }
        }
        return Double(d[h.count]) / Double(r.count)
    }

    static func ms(_ d: Duration) -> Double { Double(d.components.seconds) * 1_000 + Double(d.components.attoseconds) / 1e15 }

    @Test func realModelLatencyRAMAndText() async throws {
        let env = ProcessInfo.processInfo.environment
        let model = QwenGGUF.defaultModelURL
        try #require(FileManager.default.fileExists(atPath: Self.dylib.path), "run Scripts/build-qwen-asr.sh first")
        try #require(FileManager.default.fileExists(atPath: model.path), "model missing at \(model.path)")
        let cpu = env["OMI_QWEN_CPU"] == "1"
        let runs = Int(env["OMI_QWEN_RUNS"] ?? "") ?? 3
        let asr = QwenGGUF(configuration: .init(modelURL: model, libraryURL: Self.dylib, useGPU: !cpu))
        let refs = try Self.fixtureIndex()

        let clips = [
            "en-short-rishi.wav", "en-medium-rishi.wav", "en-long-tara.wav", "hinglish-short-rishi.wav",
            "hinglish-short-lekha.wav", "hinglish-medium-rishi.wav", "hinglish-medium-lekha.wav", "hindi-long-lekha.wav",
        ]
        let audio = try clips.map { try Self.samples($0) }
        let before = Self.footprint()
        let sysBefore = Self.system()
        let metalEnv = ["GGML_METAL_NO_RESIDENCY", "GGML_METAL_RESIDENCY_KEEP_ALIVE_S"].map { "\($0)=\(env[$0] ?? "-")" }
        print("QWENBENCH env \(metalEnv.joined(separator: " "))")
        print(String(format: "QWENBENCH backend=%@ footprint_before=%.0fMB peak_before=%.0fMB", cpu ? "CPU" : "auto", before.now, before.peak))

        let t0 = ContinuousClock.now
        try await asr.load()
        let loadMs = Self.ms(t0.duration(to: .now))
        let loaded = Self.footprint()
        let backend = await asr.stats.backend ?? "?"
        print(String(format: "QWENBENCH load_ms=%.0f backend=%@ footprint_loaded=%.0fMB rss_loaded=%.0fMB", loadMs, backend, loaded.now, loaded.rss))

        let sysLoaded = Self.system()
        print(String(format: "QWENBENCH loaded system_delta wired=%+.0fMB anon=%+.0fMB file_backed=%+.0fMB",
                     sysLoaded.wired - sysBefore.wired, sysLoaded.anon - sysBefore.anon, sysLoaded.file - sysBefore.file))
        let t1 = ContinuousClock.now
        let first = try await asr.transcribe(audio[0], hints: .none)
        print(String(format: "QWENBENCH first_transcribe_ms=%.0f text=%@", Self.ms(t1.duration(to: .now)), first.text))

        var maxNow = 0.0
        var maxRSS = 0.0
        for (clip, pcm) in zip(clips, audio) {
            var times: [Double] = []
            var last: Transcript?
            for _ in 0..<runs {
                let t = ContinuousClock.now
                last = try await asr.transcribe(pcm, hints: .none)
                times.append(Self.ms(t.duration(to: .now)))
                let fp = Self.footprint()
                maxNow = max(maxNow, fp.now)
                maxRSS = max(maxRSS, fp.rss)
            }
            let tr = try #require(last)
            times.sort()
            let p50 = times[times.count / 2]
            let dur = Double(pcm.count) / 16_000
            let ref = refs[clip] ?? ""
            print(String(
                format: "QWENBENCH clip=%@ dur=%.1fs p50=%.0fms min=%.0fms max=%.0fms rtf=%.3f wer=%.2f lang=%@ text=%@ | roman=%@",
                clip, dur, p50, times.first!, times.last!, p50 / 1_000 / dur, Self.wer(ref, tr.text), tr.language.rawValue,
                tr.text, tr.romanized))
            #expect(!tr.text.isEmpty)
            if clip.hasPrefix("en-") { #expect(Self.wer(ref, tr.text) <= 0.25) }
        }
        let busy = Self.footprint()
        let sysBusy = Self.system()
        print(String(format: "QWENBENCH system_delta wired=%+.0fMB anon=%+.0fMB file_backed=%+.0fMB",
                     sysBusy.wired - sysBefore.wired, sysBusy.anon - sysBefore.anon, sysBusy.file - sysBefore.file))
        let reruns = await asr.stats.languageReruns
        print(String(format: "QWENBENCH footprint_busy_max=%.0fMB lifetime_peak=%.0fMB rss_busy_max=%.0fMB language_reruns=%d", maxNow, busy.peak, maxRSS, reruns))

        // Context biasing: names as vocabulary (Handy passes custom words the same way).
        let biased = try await asr.transcribe(audio[5], hints: VocabularyHints(terms: ["Sukku", "nument", "Veraawell"]))
        print("QWENBENCH hinted clip=hinglish-medium-rishi.wav text=\(biased.text)")

        // OMI_QWEN_IDLE_PROBE=1: how long the weights stay wired while loaded but idle.
        if env["OMI_QWEN_IDLE_PROBE"] == "1" {
            var idle = 0
            for waitS in [5, 15, 30, 45] {
                try await Task.sleep(for: .seconds(waitS - idle))
                idle = waitS
                let sys = Self.system()
                print(String(format: "QWENBENCH loaded_idle+%ds system_delta wired=%+.0fMB anon=%+.0fMB file_backed=%+.0fMB",
                             waitS, sys.wired - sysBefore.wired, sys.anon - sysBefore.anon, sys.file - sysBefore.file))
            }
            let t = ContinuousClock.now
            _ = try await asr.transcribe(audio[1], hints: .none)
            print(String(format: "QWENBENCH transcribe_after_idle_ms=%.0f", Self.ms(t.duration(to: .now))))
            // Same again, but with prewarm() on "activation" (as the app does while the owner speaks).
            try await Task.sleep(for: .seconds(30))
            let p = ContinuousClock.now
            await asr.prewarm()
            let prewarmMs = Self.ms(p.duration(to: .now))
            let t2 = ContinuousClock.now
            _ = try await asr.transcribe(audio[1], hints: .none)
            print(String(format: "QWENBENCH idle30s prewarm_ms=%.0f transcribe_after_prewarm_ms=%.0f", prewarmMs,
                         Self.ms(t2.duration(to: .now))))
        }

        await asr.unload()
        var waited = 0
        for waitMs in [500, 3_000, 10_000] {
            try await Task.sleep(for: .milliseconds(waitMs - waited))
            waited = waitMs
            let after = Self.footprint()
            let sysAfter = Self.system()
            print(String(
                format: "QWENBENCH after_unload+%dms footprint=%.0fMB rss=%.0fMB system_delta wired=%+.0fMB anon=%+.0fMB file_backed=%+.0fMB",
                waitMs, after.now, after.rss, sysAfter.wired - sysBefore.wired, sysAfter.anon - sysBefore.anon,
                sysAfter.file - sysBefore.file))
        }

        // Reload in the same process (what the idle-unload/prewarm cycle costs).
        let t2 = ContinuousClock.now
        try await asr.load()
        print(String(format: "QWENBENCH reload_ms=%.0f", Self.ms(t2.duration(to: .now))))
        let t3 = ContinuousClock.now
        _ = try await asr.transcribe(audio[1], hints: .none)
        print(String(format: "QWENBENCH first_transcribe_after_reload_ms=%.0f", Self.ms(t3.duration(to: .now))))
        await asr.unload()
    }
}
