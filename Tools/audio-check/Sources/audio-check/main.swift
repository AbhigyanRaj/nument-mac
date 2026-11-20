// audio-check: captures a few seconds from the mic through OmiAudio and prints frames, levels, VAD
// events, CPU and rebuild timing. A manual tool — the library has no prints; this one does.
import AVFoundation
import Darwin
import Foundation
import OmiAudio
import OmiFoundation
import OmiVAD

let args = CommandLine.arguments
func flag(_ name: String) -> Bool { args.contains(name) }
func value(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
let seconds = Double(value("--seconds") ?? "3") ?? 3

func cpuSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1e6
    let sys = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1e6
    return user + sys
}

// MARK: Converter benchmark (no mic needed)

if flag("--bench") {
    let rate = 48_000.0
    let tap = 1_024
    guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(tap)),
        let data = buffer.floatChannelData?[0]
    else { exit(1) }
    for i in 0..<tap { data[i] = sin(Float(i) * 0.13) * 0.3 }
    buffer.frameLength = AVAudioFrameCount(tap)
    let converter = try CaptureConverter(inputFormat: format)
    let ring = AudioRingBuffer()
    let calls = Int(60 * rate) / tap  // one minute of audio
    let t0 = ContinuousClock.now
    for _ in 0..<calls { converter.process(buffer) { ring.write($0) } }
    let elapsed = ContinuousClock.now - t0
    let perMinute = Double(elapsed.components.attoseconds) / 1e18 + Double(elapsed.components.seconds)
    print(String(format: "converter+ring: 60 s of 48 kHz audio in %.1f ms → %.3f%% of one core", perMinute * 1_000, perMinute / 60 * 100))
    print("ring endIndex \(ring.endIndex) (expected ≈ \(60 * 16_000))")
    exit(0)
}

// MARK: Permission and devices

print("mic permission: \(MicStatus.permission.rawValue)")
print("mic in use by another app: \(MicStatus.isInUseByAnotherApplication)")
for d in AudioDevices.inputDevices() {
    print("  input: \(d.name) [\(d.transport)] ch=\(d.inputChannels) rate=\(Int(d.nominalSampleRate))\(d.isBuiltIn ? " (built-in)" : "")")
}
print("built-in mic: \(AudioDevices.builtInMicrophone()?.name ?? "none")   default input: \(AudioDevices.defaultInputDevice()?.name ?? "none")   default output: \(AudioDevices.defaultOutputDevice()?.name ?? "none")")

if MicStatus.permission == .notDetermined {
    print("requesting microphone access (a prompt may appear for the terminal app)…")
    let granted = await withTaskGroup(of: Bool?.self) { group in
        group.addTask { await MicStatus.requestPermission() }
        group.addTask {
            try? await Task.sleep(for: .seconds(10))
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first
    }
    print("request result: \(granted.map { String($0) } ?? "timed out (no answer to the prompt)")")
}
guard MicStatus.permission == .authorized else {
    print("RESULT: microphone permission is \(MicStatus.permission.rawValue) for this terminal — capture not tested.")
    print("Grant it in System Settings → Privacy & Security → Microphone, then re-run.")
    exit(2)
}

// MARK: Capture

let config = AudioEngineConfiguration(inputDevice: .builtIn, voiceProcessing: flag("--vp"))
let engine = AudioEngine(configuration: config)
let processor = AudioProcessingActor(ring: engine.ring)

let startSpan = ContinuousClock.now
do {
    try await engine.start()
} catch {
    print("RESULT: engine failed to start: \(error) \(error.userMessage) detail=\(error.underlying ?? "-") ctx=\(error.context)")
    exit(3)
}
let startMs = (ContinuousClock.now - startSpan).milliseconds
let fmt = await engine.inputFormat
let dev = await engine.inputDevice
print("engine started in \(startMs) ms: \(dev?.name ?? "?") native \(Int(fmt?.sampleRate ?? 0)) Hz × \(fmt?.channelCount ?? 0) ch, vp requested=\(config.voiceProcessing) active=\(await engine.isVoiceProcessingActive)")

if flag("--earcon") {
    let player = await EarconPlayer(engine: engine, volume: 0.6)
    let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("App/Resources/Earcons")
    let missing = await player.load(from: dir)
    print("earcons loaded, missing: \(missing.map(\.rawValue))")
    let t = ContinuousClock.now
    await player.play(.wake)
    print("earcon scheduled in \((ContinuousClock.now - t).milliseconds) ms; output latency \(Int(await engine.estimatedOutputLatency * 1_000)) ms")
}

let wake = await processor.frames(size: AudioFormat.wakeFrameSize)
let vadStream = await processor.frames(size: AudioFormat.vadFrameSize)
let levels = await processor.levels()

let wakeTask = Task { var n = 0; for await _ in wake { n += 1 }; return n }
let vadTask = Task { () -> (Int, [VADEvent]) in
    var vad = EnergyVAD()
    var n = 0
    var events: [VADEvent] = []
    for await frame in vadStream {
        n += 1
        events += vad.process(frame)
    }
    return (n, events)
}
let levelTask = Task { () -> [AudioLevel] in
    var all: [AudioLevel] = []
    for await l in levels { all.append(l) }
    return all
}

let cpu0 = cpuSeconds()
let wall0 = ContinuousClock.now
let ring0 = engine.ring.endIndex
try? await Task.sleep(for: .seconds(seconds))
let wall = ContinuousClock.now - wall0
let cpu = cpuSeconds() - cpu0
let captured = engine.ring.endIndex - ring0

// Rebuild (simulated configuration change): time it and confirm the index stays monotonic.
let before = engine.ring.endIndex
var rebuildMs: Int64 = -1
do {
    let t = ContinuousClock.now
    try await engine.rebuild(reason: .manual)
    rebuildMs = (ContinuousClock.now - t).milliseconds
} catch {
    print("rebuild failed: \(error)")
}
try? await Task.sleep(for: .milliseconds(300))
let after = engine.ring.endIndex

await processor.finishAll()
await engine.stop()
let wakeFrames = await wakeTask.value
let (vadFrames, vadEvents) = await vadTask.value
let allLevels = await levelTask.value

let wallS = Double(wall.components.seconds) + Double(wall.components.attoseconds) / 1e18
print(String(format: "captured %d samples in %.2f s → %.0f samples/s (expect 16000)", captured, wallS, Double(captured) / wallS))
print("io callbacks \(engine.stats.inputCallbacks), render failures \(engine.stats.renderFailures), tap callbacks \(engine.stats.tapCallbacks), native frames \(engine.stats.framesReceived), largest tap buffer \(engine.stats.largestTapBuffer)")
print("frames: wake(1280) \(wakeFrames), vad(512) \(vadFrames), levels \(allLevels.count)")
let bars = " ▁▂▃▄▅▆▇█"
let spark = stride(from: 0, to: allLevels.count, by: 5).map { i -> Character in
    let n = Int((allLevels[i].normalized * 8).rounded())
    return bars[bars.index(bars.startIndex, offsetBy: max(0, min(8, n)))]
}
print("level (100 ms steps): \(String(spark))")
if let peak = allLevels.map(\.dbfs).max(), let floor = allLevels.map(\.dbfs).min() {
    print(String(format: "level range: %.1f … %.1f dBFS (smoothed)", floor, peak))
}
print("energy-VAD events: \(vadEvents)")
print(String(format: "process CPU during capture: %.2f%% of one core (incl. this tool's consumers)", cpu / wallS * 100))
print("rebuild: \(rebuildMs) ms; ring index \(before) → \(after) (monotonic: \(after >= before))")
print("RESULT: ok")
