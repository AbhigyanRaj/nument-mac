import AudioCommon
import Foundation
import SpeechVAD

/// Silero VAD v6.2.1 (Core ML) per-32 ms-frame cost + Smart Turn v3.2 (Core ML) per-8 s-window cost.
enum VADSpike {
    static func fetch() async throws {
        _ = try await SileroVADModel.fromPretrained(engine: .coreml)
        _ = try await SmartTurnModel.fromPretrained()
        print("downloaded Silero VAD (Core ML) + Smart Turn v3.2")
    }

    static func run(_ args: Args) async throws {
        let dir = URL(fileURLWithPath: args.string("dir", "fixtures"))
        let fixtures = loadFixtures(dir: dir)
        let rss0 = RSS.footprintMB

        // Silero
        let (silero, sLoad) = try await timedAsync { try await SileroVADModel.fromPretrained(engine: .coreml, offlineMode: true) }
        let rssSilero = RSS.footprintMB
        var frameTimes: [Double] = []
        var vadEnds: [String: Int] = [:]
        var rows: [[String]] = []
        for fx in fixtures {
            let audio = try loadWav16kMono(fx.url)
            silero.resetState()
            var probs: [Float] = []
            var i = 0
            while i + 512 <= audio.count {
                let chunk = Array(audio[i..<(i + 512)])
                let (p, ms) = try autoreleasepool { try timed { try silero.processChunkThrowing(chunk) } }
                frameTimes.append(ms)
                probs.append(p)
                i += 512
            }
            let speechFrames = probs.enumerated().filter { $0.element >= 0.5 }.map(\.offset)
            let start = speechFrames.first.map { Double($0) * 0.032 } ?? -1
            let end = speechFrames.last.map { Double($0 + 1) * 0.032 } ?? -1
            if let last = speechFrames.last { vadEnds[fx.name] = (last + 1) * 512 }
            rows.append([fx.name, f1(Double(audio.count) / 16_000), f3(speechOnsetSeconds(audio)), f3(start), f3(end),
                         "\(speechFrames.count)/\(probs.count)"])
        }
        let fs = Stats(Array(frameTimes.dropFirst(5)))
        print("Silero VAD (Core ML) load \(f1(sLoad)) ms, footprint +\(f1(rssSilero - rss0)) MB")
        print("per 32 ms frame: mean \(f3(fs.mean)) ms, p50 \(f3(fs.p50)) ms, p95 \(f3(fs.p95)) ms, max \(f3(fs.maximum)) ms over \(frameTimes.count) frames → \(f3(fs.mean / 32 * 100))% of one core")
        table(["clip", "dur s", "energy onset s", "VAD start s", "VAD end s", "speech frames"], rows)

        // Smart Turn
        let rssBeforeST = RSS.footprintMB
        let (st, tLoad) = try await timedAsync { try await SmartTurnModel.fromPretrained(offlineMode: true) }
        let (_, prewarmMs) = try timed { try st.prewarm() }
        let rssST = RSS.footprintMB
        var winTimes: [Double] = []
        var stRows: [[String]] = []
        var stJSON: [[String: Any]] = []
        for fx in fixtures {
            let audio = try loadWav16kMono(fx.url)
            var p: Float = 0
            var times: [Double] = []
            for _ in 0..<10 {
                let (pp, ms) = try autoreleasepool { try timed { try st.turnCompleteProbability(audio: audio, sampleRate: 16_000) } }
                p = pp; times.append(ms)
            }
            winTimes += times
            let s = Stats(times)
            // Pipecat feeds Smart Turn the turn audio up to VAD stop + ~200 ms; trim trailing silence to match.
            let end = min(audio.count, (vadEnds[fx.name] ?? audio.count) + 3_200)
            let pTrim = try st.turnCompleteProbability(audio: Array(audio[..<end]), sampleRate: 16_000)
            stRows.append([fx.name, f3(Double(p)), p >= 0.5 ? "done" : "wait", f3(Double(pTrim)), pTrim >= 0.5 ? "done" : "wait", f1(s.p50)])
            stJSON.append(["clip": fx.name, "pComplete": Double(p), "pCompleteTrimmed": Double(pTrim), "p50Ms": s.p50])
        }
        let ws = Stats(winTimes)
        print("\nSmart Turn v3.2 (Core ML) load \(f1(tLoad)) ms, prewarm \(f1(prewarmMs)) ms, footprint +\(f1(rssST - rssBeforeST)) MB")
        print("per 8 s window: mean \(f1(ws.mean)) ms, p50 \(f1(ws.p50)) ms, p95 \(f1(ws.p95)) ms")
        table(["clip", "P(full clip)", "decision", "P(VAD end+200ms)", "decision", "p50 ms"], stRows)
        print("\nfootprint total \(f1(RSS.footprintMB)) MB, peak \(f1(RSS.peakMB)) MB")

        Results.append("vad", ["sileroLoadMs": sLoad, "sileroFrameMeanMs": fs.mean, "sileroFrameP50Ms": fs.p50,
                               "sileroFrameP95Ms": fs.p95, "sileroRssMB": rssSilero - rss0,
                               "smartTurnLoadMs": tLoad, "smartTurnPrewarmMs": prewarmMs, "smartTurnWindowP50Ms": ws.p50,
                               "smartTurnWindowP95Ms": ws.p95, "smartTurnRssMB": rssST - rssBeforeST, "smartTurn": stJSON,
                               "peakMB": RSS.peakMB])
    }
}
