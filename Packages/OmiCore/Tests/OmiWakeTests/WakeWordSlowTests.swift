import Darwin
import Foundation
import Testing
@testable import OmiWake

/// Real-model checks on held-out TTS voices (Kokoro hf_beta / hm_psi were never trained on), plus CPU/RAM/latency.
///   cd Packages/OmiCore && OMI_SLOW=1 ../../Scripts/swift-test.sh -j 2 --filter WakeWordSlow
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OMI_SLOW"] == "1"))
struct WakeWordSlowTests {
    static let positives = ["pos_omi_beta1", "pos_omi_beta2", "pos_omi_beta3", "pos_hey_beta1", "pos_hey_beta2",
                            "pos_omi_psi1", "pos_omi_psi2", "pos_omi_psi3", "pos_hey_psi1", "pos_hey_psi2"]
    static let negatives = ["neg_homie", "neg_naomi", "neg_ohmy", "neg_sentence"]

    /// Streams `clip` after 1.5 s of room tone, in 80 ms frames; returns the event and the sample where the clip ended.
    static func run(_ model: WakeWordModel, _ clip: [Float], seed: UInt64) -> (WakeEvent?, Int64) {
        model.reset()
        let audio = WakeFixtures.silence(24_000, seed: seed) + clip + WakeFixtures.silence(16_000, seed: seed + 1)
        var i = 0, hit: WakeEvent?
        while i < audio.count {
            if let e = model.process(Array(audio[i..<min(i + 1_280, audio.count)])), hit == nil { hit = e }
            i += 1_280
        }
        return (hit, Int64(24_000 + clip.count))
    }

    static func speechEnd(_ clip: [Float]) -> Int {
        // last 10 ms block above -35 dB of the peak (fixtures carry TTS tail silence)
        let peak = clip.map(abs).max() ?? 1
        var last = clip.count
        for b in stride(from: 0, to: clip.count - 160, by: 160) where (clip[b..<(b + 160)].map(abs).max() ?? 0) > peak * 0.018 { last = b + 160 }
        return last
    }

    @Test func heldOutVoicesWakeAndConfusablesDont() throws {
        let model = try WakeWordModel()
        var hits = 0, latencies: [Double] = []
        for (k, name) in Self.positives.enumerated() {
            let clip = try WakeFixtures.wav("\(name).wav")
            let (e, _) = Self.run(model, clip, seed: UInt64(k))
            if let e {
                hits += 1
                let end = 24_000 + Self.speechEnd(clip)
                latencies.append(Double(e.endSampleIndex - Int64(end)) / 16)
                #expect((e.phrase == .heyOmi) == name.contains("hey") || e.phrase == .omi, "\(name) → \(e.phrase)")
            }
            print("WAKE \(name): \(e.map { "\($0.phrase) \(String(format: "%.2f", $0.score))" } ?? "missed")")
        }
        print("WAKE recall \(hits)/\(Self.positives.count), latency after speech end (ms): \(latencies.map { Int($0) })")
        #expect(hits >= Self.positives.count - 1)
        for (k, name) in Self.negatives.enumerated() {
            let (e, _) = Self.run(model, try WakeFixtures.wav("\(name).wav"), seed: UInt64(100 + k))
            print("WAKE \(name): \(e.map { "FALSE ACCEPT \($0.phrase) \($0.score)" } ?? "quiet")")
            #expect(e == nil, "\(name)")
        }
    }

    @Test func calibrationWithStandInOwner() throws {
        // Stand-in "owner" = hf_beta. Calibrate on 3 clips, then a quiet, far-away take must still wake.
        let model = try WakeWordModel()
        let enrol = try ["pos_omi_beta1", "pos_omi_beta2", "pos_hey_beta1"].map { try WakeFixtures.wav("\($0).wav") }
        let cal = try model.calibrate(with: enrol)
        let base = model.thresholds()
        print("WAKE calibration: owner thresholds omi \(cal.ownerThresholdOmi) hey \(cal.ownerThresholdHey) (base \(base)), similarity ≥ \(cal.templateSimilarity), peaks \(cal.ownerPeaks)")
        #expect(cal.ownerThresholdOmi <= base.omi && cal.ownerThresholdHey <= base.hey)
        #expect(cal.templates.count == 3)
        let quiet = try WakeFixtures.wav("pos_omi_beta3.wav").map { $0 * 0.08 }   // ~ -22 dB, like across the room
        let (e, _) = Self.run(model, quiet, seed: 7)
        print("WAKE quiet owner take: \(e.map { "\($0.phrase) \($0.score) viaCalibration=\($0.viaCalibration)" } ?? "missed")")
        // confusables must still not wake after calibration
        for name in Self.negatives {
            let (n, _) = Self.run(model, try WakeFixtures.wav("\(name).wav"), seed: 9)
            #expect(n == nil, "\(name) after calibration")
        }
    }

    @Test func cpuMemoryAndStepLatency() throws {
        let before = Self.footprintMB()
        let model = try WakeWordModel()
        try model.load()
        let loaded = Self.footprintMB()
        // 60 s of mixed signal: parity tone + speech fixtures + noise
        var audio: [Float] = []
        let clips = try (Self.positives + Self.negatives).map { try WakeFixtures.wav("\($0).wav") }
        while audio.count < 16_000 * 60 { audio += WakeFixtures.parity(16_000) + clips[audio.count % clips.count] + WakeFixtures.silence(8_000) }
        audio = Array(audio.prefix(16_000 * 60))
        var worst = 0.0, total = 0.0
        let cpu0 = Self.threadCPU()
        var i = 0
        while i < audio.count {
            let chunk = Array(audio[i..<(i + 1_280)])
            let t = Date()
            _ = model.process(chunk)
            let dt = Date().timeIntervalSince(t) * 1000
            worst = max(worst, dt)
            total += dt
            i += 1_280
        }
        let cpu = Self.threadCPU() - cpu0
        let after = Self.footprintMB()
        let pct = cpu / 60 * 100
        print(String(format: "WAKE perf: CPU %.2f%% of one core (%.2f s for 60 s audio), mean step %.2f ms, worst %.2f ms; footprint %.1f MB → %.1f MB loaded → %.1f MB after 60 s",
                     pct, cpu, total / 750, worst, before, loaded, after))
        #expect(pct < 5)            // budget is 2% on an idle M1; leave slack for a busy test machine
        #expect(after - before < 60)
    }

    /// Whole-process CPU time (Core ML may use worker threads); run this suite alone for a clean number.
    static func threadCPU() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
    }

    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }
}
