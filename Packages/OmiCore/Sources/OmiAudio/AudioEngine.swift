@preconcurrency import AVFoundation
import AudioToolbox
import Foundation
import OmiFoundation
import Synchronization

/// Serializes all audio-graph control (engine, player nodes). Real-time callbacks never run here.
@globalActor public actor AudioActor {
    public static let shared = AudioActor()
}

/// What the engine should capture from and how.
public struct AudioEngineConfiguration: Sendable, Equatable {
    public enum InputDevice: Sendable, Hashable {
        /// Built-in mic (wake word default — avoids the AirPods call profile). Falls back to the system
        /// default when there is none (clamshell mode).
        case builtIn
        /// Whatever macOS's default input is.
        case systemDefault
        /// A specific device by Core Audio UID; falls back to `.builtIn` when it is gone.
        case uid(String)
    }

    public var inputDevice: InputDevice
    /// Echo cancellation + noise suppression (`setVoiceProcessingEnabled`) — the Active mode. With it on,
    /// capture uses the engine's input node and follows the system default devices (`inputDevice` is
    /// ignored); with it off, capture uses `inputDevice` through a separate AUHAL.
    public var voiceProcessing: Bool
    /// Requested tap size in native frames (the system may deliver other sizes).
    public var tapBufferSize: AVAudioFrameCount
    /// Format of the speech player node (TTS buffers in other formats are converted on schedule).
    public var speechSampleRate: Double

    public init(
        inputDevice: InputDevice = .builtIn, voiceProcessing: Bool = false, tapBufferSize: AVAudioFrameCount = 1_024,
        speechSampleRate: Double = 24_000
    ) {
        self.inputDevice = inputDevice
        self.voiceProcessing = voiceProcessing
        self.tapBufferSize = tapBufferSize
        self.speechSampleRate = speechSampleRate
    }

    /// Maps the `audio.wakeMic` setting ("builtIn", "default", or a device UID).
    public static func inputDevice(forSetting value: String) -> InputDevice {
        switch value {
        case "builtIn", "": return .builtIn
        case "default", "systemDefault": return .systemDefault
        default: return .uid(value)
        }
    }
}

public enum AudioRebuildReason: String, Sendable {
    case configurationChange, deviceChange, reconfigure, manual
}

public enum AudioEngineEvent: Sendable, Equatable {
    case started(inputDeviceUID: String?, sampleRate: Double, channels: Int)
    case rebuilt(reason: AudioRebuildReason, milliseconds: Int)
    case rebuildFailed(OmiError.Code)
    case stopped
}

/// Counters written by the tap thread (atomics only), for diagnostics and the audio-check tool.
public final class CaptureStats: Sendable {
    let callbacks = Atomic<Int64>(0)
    let nativeFrames = Atomic<Int64>(0)
    let largestBuffer = Atomic<Int64>(0)
    let ioCallbacks = Atomic<Int64>(0)
    let renderErrors = Atomic<Int64>(0)
    let lastError = Atomic<Int64>(0)

    public init() {}

    /// AUHAL input callbacks (Idle mode), including failed renders.
    public var inputCallbacks: Int64 { ioCallbacks.load(ordering: .relaxed) }
    /// Failed `AudioUnitRender` calls (Idle mode) and the last status code.
    public var renderFailures: (count: Int64, lastStatus: Int64) {
        (renderErrors.load(ordering: .relaxed), lastError.load(ordering: .relaxed))
    }

    /// Tap callbacks so far.
    public var tapCallbacks: Int64 { callbacks.load(ordering: .relaxed) }
    /// Native-rate frames received so far.
    public var framesReceived: Int64 { nativeFrames.load(ordering: .relaxed) }
    /// Largest tap buffer seen (native frames).
    public var largestTapBuffer: Int64 { largestBuffer.load(ordering: .relaxed) }
}

/// Runs on the tap thread: native buffer → 16 kHz mono → ring buffer. No allocation, no locks.
final class TapProcessor: @unchecked Sendable {
    // @unchecked: used only by the single tap thread after construction.
    let converter: CaptureConverter
    let ring: AudioRingBuffer
    let stats: CaptureStats

    init(converter: CaptureConverter, ring: AudioRingBuffer, stats: CaptureStats) {
        self.converter = converter
        self.ring = ring
        self.stats = stats
    }

    func process(_ buffer: AVAudioPCMBuffer) {
        let frames = Int64(buffer.frameLength)
        stats.callbacks.add(1, ordering: .relaxed)
        stats.nativeFrames.add(frames, ordering: .relaxed)
        if frames > stats.largestBuffer.load(ordering: .relaxed) { stats.largestBuffer.store(frames, ordering: .relaxed) }
        let ring = self.ring
        converter.process(buffer) { chunk in
            if TestAudioFeed.enabled, let sub = TestAudioFeed.shared.take(chunk.count) {
                sub.withUnsafeBufferPointer { ring.write($0) }
            } else {
                ring.write(chunk)
            }
        }
    }
}

/// The audio engine for capture and playback (Step 6.1).
///
/// - Capture → `CaptureConverter` (native format → 16 kHz mono Float32) → `ring`, two modes:
///   - **Active** (`voiceProcessing: true`): one `AVAudioEngine` does capture (input-node tap in the
///     native format) and playback, so echo cancellation has the reference. Devices = system defaults.
///   - **Idle** (`voiceProcessing: false`): an input-only AUHAL (`HALCapture`) on the chosen device —
///     the built-in mic for the wake word even when AirPods are the output — while the engine plays.
///     (The engine's shared input/output AUHAL can't be pointed at an input-only device on macOS.)
/// - Playback: two player nodes (earcons, speech) into the main mixer.
/// - Survives device changes: `AVAudioEngineConfigurationChange` and Core Audio default-device /
///   device-list changes rebuild the graph on a fresh engine. `ring` outlives rebuilds, so sample
///   indices stay monotonic.
@AudioActor public final class AudioEngine {
    /// 30 s of 16 kHz mono audio, shared with `AudioProcessingActor`.
    public nonisolated let ring: AudioRingBuffer
    public nonisolated let stats: CaptureStats
    /// Lifecycle events (start, rebuild, failures).
    public nonisolated let events: AsyncStream<AudioEngineEvent>
    private nonisolated let eventSink: AsyncStream<AudioEngineEvent>.Continuation

    public private(set) var configuration: AudioEngineConfiguration
    /// True between `start()` and `stop()` (also while a rebuild is in progress).
    public private(set) var isRunning = false
    /// The tap's native format (after voice processing was applied).
    public private(set) var inputFormat: AVAudioFormat?
    /// The device capture is bound to.
    public private(set) var inputDevice: AudioDevice?
    public private(set) var rebuildCount = 0
    /// Whether echo cancellation is actually running (false when it was requested but fell back).
    public var isVoiceProcessingActive: Bool { usesEngineInput }

    /// Earcon node format (48 kHz mono).
    public nonisolated let earconFormat: AVAudioFormat
    /// Speech node format.
    public private(set) var speechFormat: AVAudioFormat

    let earconNode = AVAudioPlayerNode()
    let speechNode = AVAudioPlayerNode()
    /// Speaking speed without pitch change (Settings → Speaking speed), for every voice engine.
    let speechSpeed = AVAudioUnitTimePitch()
    /// 0.5…2.0; 1 = the voice's natural pace.
    public var speechRate: Float = 1 { didSet { speechSpeed.rate = min(max(speechRate, 0.5), 2) } }

    private var engine: AVAudioEngine?
    /// Idle-mode capture (voice processing off).
    private var hal: HALCapture?
    /// Whether capture uses `engine.inputNode` (voice processing on).
    private var usesEngineInput = false
    private var configObserver: (any NSObjectProtocol)?
    private var deviceListener: AudioDeviceChangeListener?
    private var pendingRebuild: Task<Void, Never>?
    private var teardownHandlers: [@AudioActor () -> Void] = []

    public nonisolated init(configuration: AudioEngineConfiguration = .init(), ring: AudioRingBuffer = AudioRingBuffer()) {
        self.configuration = configuration
        self.ring = ring
        stats = CaptureStats()
        earconFormat = AudioFormat.makeMonoFloat(sampleRate: AudioFormat.earconSampleRate)
        speechFormat = AudioFormat.makeMonoFloat(sampleRate: configuration.speechSampleRate)
        (events, eventSink) = AsyncStream.makeStream(of: AudioEngineEvent.self, bufferingPolicy: .bufferingNewest(32))
    }

    // MARK: Lifecycle

    /// Builds the graph and starts capture + playback. Throws `PERM-001` without mic access,
    /// `AUD-001` when no usable input exists.
    public func start() throws(OmiError) {
        guard !isRunning else { return }
        try MicStatus.requirePermission()
        try build()
        isRunning = true
        if deviceListener == nil {
            deviceListener = AudioDeviceChangeListener(handler: Self.makeDeviceHandler(self))
        }
        eventSink.yield(
            .started(
                inputDeviceUID: inputDevice?.uid, sampleRate: inputFormat?.sampleRate ?? 0,
                channels: Int(inputFormat?.channelCount ?? 0)))
    }

    /// Stops capture and playback. The ring buffer keeps its contents and indices.
    public func stop() {
        pendingRebuild?.cancel()
        pendingRebuild = nil
        deviceListener = nil
        teardown()
        guard isRunning else { return }
        isRunning = false
        eventSink.yield(.stopped)
    }

    /// Applies a new configuration (e.g. Idle ↔ Active voice processing, AirPods mic while talking).
    /// Rebuilds immediately when running.
    public func reconfigure(_ newValue: AudioEngineConfiguration) throws(OmiError) {
        guard newValue != configuration else { return }
        configuration = newValue
        speechFormat = AudioFormat.makeMonoFloat(sampleRate: newValue.speechSampleRate)
        if isRunning { try rebuild(reason: .reconfigure) }
    }

    /// Convenience for the Idle/Active modes of Step 6.1.
    public func setVoiceProcessing(_ enabled: Bool) throws(OmiError) {
        var c = configuration
        c.voiceProcessing = enabled
        try reconfigure(c)
    }

    /// Tears down and rebuilds the graph now (≤ 300 ms budget), keeping the ring buffer.
    public func rebuild(reason: AudioRebuildReason = .manual) throws(OmiError) {
        let span = Perf.begin(.custom("audio_rebuild"))
        teardown()
        do {
            try build()
        } catch {
            span.end()
            eventSink.yield(.rebuildFailed(error.code))
            throw error
        }
        rebuildCount += 1
        let elapsed = span.end()
        let ms = Int(elapsed.milliseconds)
        Log.event(.audio, "engine_rebuilt", ["ms": .count(ms), "count": .count(rebuildCount)])
        eventSink.yield(.rebuilt(reason: reason, milliseconds: ms))
    }

    /// `presentationLatency` of the output plus one IO buffer — added to earcon trigger timing.
    public var estimatedOutputLatency: TimeInterval {
        guard let engine else { return 0 }
        return engine.outputNode.presentationLatency
    }

    /// Called after every teardown (stop or rebuild): player nodes lose their schedules then.
    func addTeardownHandler(_ handler: @escaping @AudioActor () -> Void) {
        teardownHandlers.append(handler)
    }

    /// The running `AVAudioEngine` (players use it to check attachment).
    var avEngine: AVAudioEngine? { engine }

    // MARK: Device resolution

    /// Resolves an input choice to a device, with the clamshell / missing-device fallbacks of Step 6.2.
    public nonisolated static func resolve(_ choice: AudioEngineConfiguration.InputDevice) -> AudioDevice? {
        switch choice {
        case .builtIn:
            return AudioDevices.builtInMicrophone() ?? AudioDevices.defaultInputDevice()
        case .systemDefault:
            return AudioDevices.defaultInputDevice()
        case .uid(let uid):
            if let device = AudioDevices.device(uid: uid), device.hasInput, AudioDevices.isAlive(device.id) {
                return device
            }
            return resolve(.builtIn)
        }
    }

    /// The headset mic paired with the current Bluetooth output (AirPods), for
    /// "Use AirPods mic while talking to Omi". Nil when output isn't a Bluetooth headset.
    public nonisolated static func headsetMicrophoneForCurrentOutput() -> AudioDevice? {
        guard let output = AudioDevices.defaultOutputDevice(), output.isBluetooth else { return nil }
        if output.hasInput { return output }
        return AudioDevices.inputDevices().first { $0.isBluetooth && $0.name == output.name }
    }

    // MARK: - Graph

    /// Builds with voice processing if configured; if that graph won't start (🔬 seen on macOS 26.5 with
    /// the built-in mic + a USB output: `kAUInitialize` fails on the output node), falls back to Idle-mode
    /// capture so Omi still hears, and reports it via `isVoiceProcessingActive`.
    /// Echo cancellation chosen by where sound comes out: on (voice processing) for speakers, where Omi's own
    /// voice leaks into the mic; off for headphones (Bluetooth would drop to call quality, and there's no echo).
    /// Decided at every (re)build, so it never flips in the middle of a graph.
    public var autoEchoCancellation = false

    /// True when the default output is speakers (built-in, HDMI, AirPlay…), not a headset.
    public nonisolated static func outputIsSpeakers() -> Bool {
        guard let d = AudioDevices.defaultOutputDevice() else { return true }
        switch d.transport {
        case .bluetooth, .bluetoothLE, .usb: return false
        default: return true
        }
    }

    private func build() throws(OmiError) {
        if autoEchoCancellation { configuration.voiceProcessing = Self.outputIsSpeakers() }
        guard configuration.voiceProcessing else {
            try build(voiceProcessing: false)
            return
        }
        do {
            try build(voiceProcessing: true)
        } catch {
            Log.error(.audio, error, context: "voice_processing_fallback")
            if ProcessInfo.processInfo.environment["OMI_TTS_LOG"] == "1" { print("VP fallback: \(error) \(String(describing: error.underlying)) \(error.context)") }
            try build(voiceProcessing: false)
        }
    }

    private func build(voiceProcessing: Bool) throws(OmiError) {
        let engine = AVAudioEngine()
        let device: AudioDevice?
        let format: AVAudioFormat
        var hal: HALCapture?

        if voiceProcessing {
            // Active mode: the engine's own input node, so echo cancellation sees our playback.
            let input = engine.inputNode
            do {
                try input.setVoiceProcessingEnabled(true)
            } catch {
                throw OmiError(.micUnavailable, underlying: error, context: ["stage": "voiceProcessing"])
            }
            // Keep other apps' audio (Spotify, YouTube) at full level; Omi ducks politely itself (6.6).
            input.voiceProcessingOtherAudioDuckingConfiguration = AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                enableAdvancedDucking: false, duckingLevel: .min)
            device = AudioDevices.defaultInputDevice()
            // Read the format only now: voice processing changes it (Step 6 pitfall).
            format = input.outputFormat(forBus: 0)
            guard format.channelCount > 0, format.sampleRate > 0 else {
                if !MicStatus.permission.canCapture { throw OmiError.permission(.microphone) }
                throw OmiError(.micUnavailable, underlying: "input has no channels")
            }
            let processor = TapProcessor(converter: try CaptureConverter(inputFormat: format), ring: ring, stats: stats)
            input.installTap(
                onBus: 0, bufferSize: configuration.tapBufferSize, format: format, block: Self.makeTapBlock(processor))
        } else {
            // Idle mode: input-only AUHAL on the chosen device (built-in mic by default, even with AirPods as
            // output); the engine only plays. See `HALCapture` for why the engine's input node can't do this.
            guard let chosen = Self.resolve(configuration.inputDevice) else {
                throw OmiError(.micUnavailable, underlying: "no input device")
            }
            let capture = try HALCapture(
                deviceID: chosen.id, ring: ring, stats: stats, onDeviceChange: Self.makeCaptureDeviceHandler(self))
            device = chosen
            format = capture.format
            hal = capture
        }

        if voiceProcessing {
            // With voice processing the implicit mixer→output link fails to initialize (-10875) once player nodes
            // are connected: connect it explicitly in the hardware's format first.
            // Never hand AVAudioEngine an invalid format (it raises an Objective-C exception that kills the app).
            let candidates = [engine.outputNode.inputFormat(forBus: 0), engine.outputNode.outputFormat(forBus: 0)]
            let hw = candidates.first { $0.sampleRate > 0 && $0.channelCount > 0 }
                ?? AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
            engine.connect(engine.mainMixerNode, to: engine.outputNode, format: hw)
        }
        engine.attach(earconNode)
        engine.attach(speechNode)
        engine.attach(speechSpeed)
        speechSpeed.rate = min(max(speechRate, 0.5), 2)
        speechSpeed.overlap = 12   // smoother voice at small speed-ups
        engine.connect(earconNode, to: engine.mainMixerNode, format: earconFormat)
        engine.connect(speechNode, to: speechSpeed, format: speechFormat)
        engine.connect(speechSpeed, to: engine.mainMixerNode, format: speechFormat)
        engine.prepare()
        do {
            try engine.start()
        } catch {
            if voiceProcessing {
                engine.inputNode.removeTap(onBus: 0)
                try? engine.inputNode.setVoiceProcessingEnabled(false)
            }
            engine.detach(earconNode)
            engine.detach(speechNode)
            engine.detach(speechSpeed)
            throw OmiError(.micUnavailable, underlying: error, context: ["stage": "start"])
        }
        do {
            try hal?.start()
        } catch {
            engine.stop()
            engine.detach(earconNode)
            engine.detach(speechNode)
            engine.detach(speechSpeed)
            throw error
        }

        self.engine = engine
        self.hal = hal
        usesEngineInput = voiceProcessing
        inputFormat = format
        inputDevice = device
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil,
            using: Self.makeConfigurationHandler(self))
        Log.event(
            .audio, "engine_started",
            [
                "rate": .double(format.sampleRate), "channels": .count(Int(format.channelCount)),
                "vp": .bool(voiceProcessing), "builtIn": .bool(device?.isBuiltIn ?? false),
            ])
    }

    private func teardown() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        hal?.stop()
        hal = nil
        guard let engine else { return }
        if usesEngineInput { engine.inputNode.removeTap(onBus: 0) }
        engine.stop()
        if usesEngineInput, engine.inputNode.isVoiceProcessingEnabled {
            try? engine.inputNode.setVoiceProcessingEnabled(false)
        }
        if earconNode.engine === engine { engine.detach(earconNode) }
        if speechNode.engine === engine { engine.detach(speechNode) }
        if speechSpeed.engine === engine { engine.detach(speechSpeed) }
        self.engine = nil
        usesEngineInput = false
        inputFormat = nil
        for handler in teardownHandlers { handler() }
    }

    // MARK: Change handling

    private func scheduleRebuild(_ reason: AudioRebuildReason) {
        guard isRunning else { return }
        pendingRebuild?.cancel()
        pendingRebuild = Task {
            // Coalesce bursts (AirPods connecting fires several notifications).
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled else { return }
            await self.rebuildWithRetry(reason)
        }
    }

    private func rebuildWithRetry(_ reason: AudioRebuildReason) async {
        for attempt in 0..<4 {
            guard isRunning, !Task.isCancelled else { return }
            do {
                try rebuild(reason: reason)
                return
            } catch {
                Log.error(.audio, error, context: "rebuild_failed")
                try? await Task.sleep(for: .milliseconds(250 * (attempt + 1)))
            }
        }
    }

    private func handleDeviceChange(_ change: AudioDeviceChangeListener.Change) {
        guard isRunning else { return }
        // Headphones plugged in or out: switch echo cancellation to match the new output.
        if autoEchoCancellation, change == .defaultOutput, Self.outputIsSpeakers() != usesEngineInput {
            scheduleRebuild(.deviceChange)
            return
        }
        if usesEngineInput {
            // Voice processing follows the default devices.
            if change != .deviceList || inputDevice.map({ !AudioDevices.isAlive($0.id) }) ?? true {
                scheduleRebuild(.deviceChange)
            }
            return
        }
        let wanted = Self.resolve(configuration.inputDevice)
        let current = inputDevice
        let currentGone = current.map { !AudioDevices.isAlive($0.id) } ?? true
        if wanted?.id != current?.id || currentGone {
            scheduleRebuild(.deviceChange)
        }
    }

    // Closures handed to AVFoundation / Core Audio are built in nonisolated contexts so they don't inherit
    // `@AudioActor` isolation (which would trap when called on audio threads).

    private nonisolated static func makeTapBlock(_ processor: TapProcessor) -> AVAudioNodeTapBlock {
        return { buffer, _ in processor.process(buffer) }
    }

    private nonisolated static func makeConfigurationHandler(_ owner: AudioEngine) -> @Sendable (Notification) -> Void {
        return { [weak owner] _ in
            guard let owner else { return }
            Task { @AudioActor in owner.scheduleRebuild(.configurationChange) }
        }
    }

    private nonisolated static func makeCaptureDeviceHandler(_ owner: AudioEngine) -> @Sendable () -> Void {
        return { [weak owner] in
            guard let owner else { return }
            Task { @AudioActor in owner.scheduleRebuild(.deviceChange) }
        }
    }

    private nonisolated static func makeDeviceHandler(
        _ owner: AudioEngine
    ) -> @Sendable (AudioDeviceChangeListener.Change) -> Void {
        return { [weak owner] change in
            guard let owner else { return }
            Task { @AudioActor in owner.handleDeviceChange(change) }
        }
    }
}
