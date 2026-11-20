@preconcurrency import AVFAudio
import Foundation
import Testing
@testable import OmiASR

/// Synthesizes speech with `say`, feeds it to the live transcriber (no microphone needed).
/// Slow (~5 s); runs only with OMI_SLOW=1.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["OMI_SLOW"] == "1"))
struct AppleLiveTests {
    func samples(_ text: String) throws -> [Float] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("omi-say-\(UUID().uuidString).aiff")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = ["-o", url.path, text]
        try p.run(); p.waitUntilExit()
        let file = try AVAudioFile(forReading: url)
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let conv = AVAudioConverter(from: file.processingFormat, to: fmt),
              let inBuf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              let outBuf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(Double(file.length) * 16_000 / file.processingFormat.sampleRate) + 64)
        else { return [] }
        try file.read(into: inBuf)
        var done = false
        conv.convert(to: outBuf, error: nil) { _, s in
            if done { s.pointee = .endOfStream; return nil }
            done = true; s.pointee = .haveData; return inBuf
        }
        return Array(UnsafeBufferPointer(start: outBuf.floatChannelData?[0], count: Int(outBuf.frameLength)))
    }

    @Test func transcribesAndSpotsWakePhrase() async throws {
        guard await AppleLiveTranscriber.ensureModel() else { Issue.record("en-IN model not installed"); return }
        let t = AppleLiveTranscriber()
        let stream = try await t.start(hints: ["Omi", "Hey Omi", "Slack"])
        let audio = try samples("Hey Omi, open Slack.") + [Float](repeating: 0, count: 16_000)
        let start = Date()
        var firstPartialAt: TimeInterval?
        let collector = Task { () -> [AppleLiveTranscriber.Partial] in
            var all: [AppleLiveTranscriber.Partial] = []
            for await p in stream { if firstPartialAt == nil { firstPartialAt = Date().timeIntervalSince(start) }; all.append(p) }
            return all
        }
        for chunk in stride(from: 0, to: audio.count, by: 1_600) { await t.feed(Array(audio[chunk..<min(chunk + 1_600, audio.count)])) }
        await t.finish()
        let all = await collector.value
        let final = all.filter(\.isFinal).map(\.text).joined(separator: " ")
        print("final: \(final)")
        #expect(final.lowercased().contains("slack"))
    }
}
