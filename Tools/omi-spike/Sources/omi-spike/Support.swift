import AVFoundation
import Darwin
import Foundation

// MARK: - Timing

struct Stopwatch {
    private let start = ContinuousClock.now
    var ms: Double {
        let d = ContinuousClock.now - start
        return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }
}

func timed<T>(_ body: () throws -> T) rethrows -> (T, Double) {
    let sw = Stopwatch()
    let r = try body()
    return (r, sw.ms)
}

func timedAsync<T>(_ body: () async throws -> T) async rethrows -> (T, Double) {
    let sw = Stopwatch()
    let r = try await body()
    return (r, sw.ms)
}

// MARK: - Memory

enum RSS {
    static func vmInfo() -> task_vm_info_data_t {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return info
    }
    /// task_info phys_footprint (what Activity Monitor calls "Memory"), MB.
    static var footprintMB: Double { Double(vmInfo().phys_footprint) / 1_048_576 }
    /// Lifetime peak of phys_footprint for this process, MB.
    static var peakMB: Double { Double(vmInfo().ledger_phys_footprint_peak) / 1_048_576 }

    /// System-wide "used" memory (wired + active + compressed), MB. Coarse proxy that also
    /// catches memory held on our behalf by other processes (e.g. `aned` for ANE models).
    static var systemUsedMB: Double {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        let page = Double(vm_kernel_page_size)
        let pages = Double(stats.wire_count) + Double(stats.active_count) + Double(stats.compressor_page_count)
        return pages * page / 1_048_576
    }
}

// MARK: - Stats

struct Stats {
    let values: [Double]
    init(_ v: [Double]) { values = v.sorted() }
    func pct(_ p: Double) -> Double {
        guard !values.isEmpty else { return .nan }
        let idx = min(values.count - 1, max(0, Int((Double(values.count - 1) * p).rounded())))
        return values[idx]
    }
    var p50: Double { pct(0.5) }
    var p95: Double { pct(0.95) }
    var mean: Double { values.isEmpty ? .nan : values.reduce(0, +) / Double(values.count) }
    var maximum: Double { values.last ?? .nan }
}

func f1(_ x: Double) -> String { String(format: "%.1f", x) }
func f3(_ x: Double) -> String { String(format: "%.3f", x) }

// MARK: - Audio

func loadWav16kMono(_ url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    let src = file.processingFormat
    guard let inBuf = AVAudioPCMBuffer(pcmFormat: src, frameCapacity: AVAudioFrameCount(file.length)) else {
        throw SpikeError("buffer alloc failed")
    }
    try file.read(into: inBuf)
    if src.sampleRate == 16_000, src.channelCount == 1, src.commonFormat == .pcmFormatFloat32 {
        return Array(UnsafeBufferPointer(start: inBuf.floatChannelData![0], count: Int(inBuf.frameLength)))
    }
    let dst = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    let conv = AVAudioConverter(from: src, to: dst)!
    let cap = AVAudioFrameCount(Double(inBuf.frameLength) * 16_000 / src.sampleRate) + 1024
    let out = AVAudioPCMBuffer(pcmFormat: dst, frameCapacity: cap)!
    var fed = false
    var err: NSError?
    conv.convert(to: out, error: &err) { _, status in
        if fed { status.pointee = .endOfStream; return nil }
        fed = true
        status.pointee = .haveData
        return inBuf
    }
    if let err { throw err }
    return Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
}

func writeWav(_ samples: [Float], sampleRate: Double, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
    let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(samples.count))!
    buf.frameLength = AVAudioFrameCount(samples.count)
    samples.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
    let file = try AVAudioFile(forWriting: url, settings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
    ])
    try file.write(from: buf)
}

/// First sample whose 10 ms RMS exceeds -40 dBFS (synthetic clips have clean silence).
func speechOnsetSeconds(_ s: [Float], sampleRate: Double = 16_000) -> Double {
    let win = Int(sampleRate / 100)
    var i = 0
    while i + win <= s.count {
        var acc: Float = 0
        for j in i..<(i + win) { acc += s[j] * s[j] }
        if sqrt(acc / Float(win)) > 0.01 { return Double(i) / sampleRate }
        i += win
    }
    return 0
}

struct Fixture {
    let url: URL
    let name: String
    let reference: String
    let voice: String
}

func loadFixtures(dir: URL) -> [Fixture] {
    var refs: [String: (String, String)] = [:]
    if let tsv = try? String(contentsOf: dir.appendingPathComponent("index.tsv"), encoding: .utf8) {
        for line in tsv.split(separator: "\n").dropFirst() {
            let cols = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            if cols.count >= 3 { refs[cols[0]] = (cols[1], cols[2]) }
        }
    }
    let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
    return files.filter { $0.pathExtension == "wav" }.sorted { $0.lastPathComponent < $1.lastPathComponent }.map {
        let r = refs[$0.lastPathComponent]
        return Fixture(url: $0, name: $0.deletingPathExtension().lastPathComponent, reference: r?.1 ?? "", voice: r?.0 ?? "")
    }
}

// MARK: - WER (simple, case/punctuation-insensitive)

func normalizeWords(_ s: String) -> [String] {
    let lowered = s.lowercased()
    let cleaned = lowered.unicodeScalars.map { CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0)
        || CharacterSet.nonBaseCharacters.contains($0) || $0 == "'" ? Character($0) : " " }
    return String(cleaned).split(separator: " ").map(String.init)
}

func wer(ref: String, hyp: String) -> Double {
    let r = normalizeWords(ref), h = normalizeWords(hyp)
    guard !r.isEmpty else { return h.isEmpty ? 0 : 1 }
    var d = Array(0...h.count)
    for i in 1...r.count {
        var prev = d[0]
        d[0] = i
        if h.isEmpty { continue }
        for j in 1...h.count {
            let tmp = d[j]
            d[j] = min(d[j] + 1, d[j - 1] + 1, prev + (r[i - 1] == h[j - 1] ? 0 : 1))
            prev = tmp
        }
    }
    return Double(d[h.count]) / Double(r.count)
}

// MARK: - Results

struct SpikeError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

enum Results {
    static var url: URL = {
        if let p = ProcessInfo.processInfo.environment["OMI_SPIKE_RESULTS"] { return URL(fileURLWithPath: p) }
        // Walk up from cwd to the repo root (has implementation.md).
        var dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        for _ in 0..<6 {
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent("implementation.md").path) { break }
            dir.deleteLastPathComponent()
        }
        return dir.appendingPathComponent("build/spike/results.jsonl")
    }()

    static func append(_ kind: String, _ fields: [String: Any]) {
        var obj = fields
        obj["kind"] = kind
        obj["at"] = ISO8601DateFormatter().string(from: Date())
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(data)
            h.write("\n".data(using: .utf8)!)
            try? h.close()
        }
    }
}

func table(_ header: [String], _ rows: [[String]]) {
    var w = header.map(\.count)
    for r in rows { for (i, c) in r.enumerated() where i < w.count { w[i] = max(w[i], c.count) } }
    func line(_ cols: [String]) -> String {
        cols.enumerated().map { i, c in c.padding(toLength: w[i], withPad: " ", startingAt: 0) }.joined(separator: "  ")
    }
    print(line(header))
    print(w.map { String(repeating: "-", count: $0) }.joined(separator: "  "))
    for r in rows { print(line(r)) }
}

// MARK: - Args

struct Args {
    let positional: [String]
    let options: [String: String]
    let flags: Set<String>
    init(_ argv: [String]) {
        var pos: [String] = [], opts: [String: String] = [:], fl: Set<String> = []
        var i = 0
        while i < argv.count {
            let a = argv[i]
            if a.hasPrefix("--") {
                let key = String(a.dropFirst(2))
                if i + 1 < argv.count, !argv[i + 1].hasPrefix("--") { opts[key] = argv[i + 1]; i += 1 } else { fl.insert(key) }
            } else { pos.append(a) }
            i += 1
        }
        positional = pos; options = opts; flags = fl
    }
    func string(_ k: String, _ d: String) -> String { options[k] ?? d }
    func int(_ k: String, _ d: Int) -> Int { options[k].flatMap(Int.init) ?? d }
}
