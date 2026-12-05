import Accelerate
@preconcurrency import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import OmiFoundation

// Core Audio process tap for meeting notes (implementation.md Step 25.2): Chrome's output audio ("Others")
// → CATapDescription (stereo mixdown of Chrome's process objects) → private aggregate device → IOProc →
// `CaptureConverter` → 16 kHz mono Float32 in an `AudioRingBuffer`.
//
// Verified on this machine (macOS 26.5, CLT SDK): the APIs compile; process enumeration and the pure
// helpers are unit-tested. NOT verified here (needs the signed app, the audio-capture TCC grant and a live
// Meet call): creating the tap/aggregate device, the IOProc delivering Chrome audio, the tap format Chrome
// produces, live process-list updates, and how a denied permission shows up (we assume silence, see
// `ProcessAudioTap.health`).

/// A Core Audio process object (a process that has used audio since it started).
public struct AudioProcessInfo: Sendable, Hashable {
    public let objectID: AudioObjectID
    public let pid: pid_t
    public let bundleID: String?
    /// The process is currently playing audio.
    public let isRunningOutput: Bool
    /// The process is currently recording from a microphone (a call is on).
    public let isRunningInput: Bool

    public init(objectID: AudioObjectID, pid: pid_t, bundleID: String?, isRunningOutput: Bool, isRunningInput: Bool = false) {
        self.objectID = objectID
        self.pid = pid
        self.bundleID = bundleID
        self.isRunningOutput = isRunningOutput
        self.isRunningInput = isRunningInput
    }
}

/// Lists Core Audio process objects (no permission needed).
public enum AudioProcesses {
    /// Chrome and its helpers (`com.google.Chrome`, `com.google.Chrome.helper`, …). Chrome renders audio in a
    /// helper ("Audio Service") process, so the whole family is tapped.
    public static let chromeBundlePrefixes = ["com.google.Chrome"]

    /// Every process object Core Audio knows about.
    public static func list() -> [AudioProcessInfo] {
        objectIDs().map { id in
            AudioProcessInfo(
                objectID: id, pid: pid_t(bitPattern: uint32(id, kAudioProcessPropertyPID) ?? 0),
                bundleID: string(id, kAudioProcessPropertyBundleID),
                isRunningOutput: (uint32(id, kAudioProcessPropertyIsRunningOutput) ?? 0) != 0,
                isRunningInput: (uint32(id, kAudioProcessPropertyIsRunningInput) ?? 0) != 0)
        }
    }

    /// Processes whose bundle ID starts with one of `bundlePrefixes` (case-sensitive, like bundle IDs),
    /// excluding `excludingPID` (Omi itself, so its own speech is never tapped).
    public static func matching(
        _ processes: [AudioProcessInfo], bundlePrefixes: [String], excludingPID: pid_t? = nil
    ) -> [AudioProcessInfo] {
        processes.filter { p in
            guard let bundle = p.bundleID, p.pid != excludingPID else { return false }
            return bundlePrefixes.contains { prefix in bundle == prefix || bundle.hasPrefix(prefix + ".") }
        }
        .sorted { $0.objectID < $1.objectID }
    }

    static func objectIDs() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var ids = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    static func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) { ptr in
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, ptr)
        }
        guard status == noErr, let value else { return nil }
        let s = value.takeRetainedValue() as String
        return s.isEmpty ? nil : s
    }
}

/// Copies IOProc buffers into a pre-allocated `AVAudioPCMBuffer` and runs the shared `TapProcessor`
/// (convert → ring). Real-time safe: no allocation, no locks. Also tracks whether any non-zero sample
/// arrived (a denied audio-capture permission is assumed to deliver pure digital silence).
final class TapBufferBridge: @unchecked Sendable {
    // @unchecked: `buffer` is touched only by the single IO thread after init.
    let format: AVAudioFormat
    private let buffer: AVAudioPCMBuffer
    private let processor: TapProcessor
    private let bytesPerFrame: Int
    let deliveredFrames = Atomic<Int64>(0)
    let heardSignal = Atomic<Bool>(false)
    let droppedCallbacks = Atomic<Int64>(0)

    init(streamDescription asbd: AudioStreamBasicDescription, ring: AudioRingBuffer, stats: CaptureStats,
         maxFrames: AVAudioFrameCount = 16_384) throws(OmiError) {
        var description = asbd
        guard description.mSampleRate > 0, description.mChannelsPerFrame > 0, description.mBytesPerFrame > 0,
            let format = AVAudioFormat(streamDescription: &description)
        else { throw OmiError(.audioDeviceLost, underlying: "process tap has no usable format") }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: maxFrames) else {
            throw OmiError(.audioDeviceLost, underlying: "process tap buffer allocation failed")
        }
        self.format = format
        self.buffer = buffer
        bytesPerFrame = Int(description.mBytesPerFrame)
        processor = TapProcessor(
            converter: try CaptureConverter(inputFormat: format, maxChunkFrames: maxFrames), ring: ring, stats: stats)
    }

    /// IO thread: one IOProc input buffer list in the tap's format.
    func handle(_ input: UnsafePointer<AudioBufferList>) {
        let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let destination = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        guard source.count > 0, source.count <= destination.count else {
            droppedCallbacks.add(1, ordering: .relaxed)
            return
        }
        let frames = Int(source[0].mDataByteSize) / bytesPerFrame
        guard frames > 0 else { return }
        guard frames <= Int(buffer.frameCapacity) else {
            droppedCallbacks.add(1, ordering: .relaxed)
            return
        }
        let bytes = frames * bytesPerFrame
        for i in 0..<source.count {
            guard let src = source[i].mData, let dst = destination[i].mData else { continue }
            dst.copyMemory(from: src, byteCount: min(bytes, Int(source[i].mDataByteSize)))
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        if !heardSignal.load(ordering: .relaxed), let data = buffer.floatChannelData {
            var peak: Float = 0
            vDSP_maxmgv(data[0], vDSP_Stride(buffer.stride), &peak, vDSP_Length(frames))
            if peak > 0 { heardSignal.store(true, ordering: .relaxed) }
        }
        deliveredFrames.add(Int64(frames), ordering: .relaxed)
        processor.process(buffer)
    }
}

/// Captures what Chrome plays (the other meeting participants) through a Core Audio process tap
/// (macOS 14.4+; needs `NSAudioCaptureUsageDescription` in the app's Info.plist and the owner's consent).
///
/// Usage: `let tap = ProcessAudioTap(); try tap.start()`, then read `tap.ring` with an
/// `AudioProcessingActor(ring: tap.ring)`; after ~15 s call `tap.health()` and surface
/// `OmiError.permission(.audioCapture)` when it reports `.silentWhileAppPlays`; `stop()` tears everything down.
/// Omi's own process is never tapped, so its earcons/TTS stay out of the transcript.
public final class ProcessAudioTap: @unchecked Sendable {
    // @unchecked: mutable Core Audio handles live in `state` (a Mutex); the IO thread only touches `bridge`.

    public struct Configuration: Sendable, Equatable {
        public var bundleIDPrefixes: [String]
        /// Silence the tapped processes for the user while tapping. Always false for meetings.
        public var muteTappedProcesses: Bool
        /// Largest IOProc buffer accepted (frames).
        public var maxFramesPerCallback: AVAudioFrameCount

        public init(bundleIDPrefixes: [String] = AudioProcesses.chromeBundlePrefixes, muteTappedProcesses: Bool = false,
                    maxFramesPerCallback: AVAudioFrameCount = 16_384) {
            self.bundleIDPrefixes = bundleIDPrefixes
            self.muteTappedProcesses = muteTappedProcesses
            self.maxFramesPerCallback = maxFramesPerCallback
        }
    }

    /// How capture is going (checked by the meeting recorder).
    public enum Health: Sendable, Equatable {
        case stopped
        /// Started, fewer than `minimumSeconds` of audio delivered so far.
        case warmingUp
        /// Non-silent audio arrived.
        case receiving
        /// Only digital silence for a while although a tapped process reports playing audio: most likely
        /// the audio-capture permission was denied (🔬 assumption — not verifiable without the signed app).
        case silentWhileAppPlays
        /// Only silence, and the tapped processes aren't playing anything (nobody is talking).
        case silent
        /// The IOProc never ran.
        case noCallbacks
    }

    private struct State {
        var tapID = AudioObjectID(kAudioObjectUnknown)
        var aggregateID = AudioObjectID(kAudioObjectUnknown)
        var procID: AudioDeviceIOProcID?
        var bridge: TapBufferBridge?
        var processes: [AudioProcessInfo] = []
        var listener: ListenerBox?
        var startedAt: Date?
    }

    public let configuration: Configuration
    /// 16 kHz mono samples of the tapped audio.
    public let ring: AudioRingBuffer
    public let stats = CaptureStats()
    private let state = Mutex(State())
    private let listenerQueue = DispatchQueue(label: "omi.audio.process-tap")

    public init(configuration: Configuration = Configuration(), ring: AudioRingBuffer = AudioRingBuffer()) {
        self.configuration = configuration
        self.ring = ring
    }

    deinit { stop() }

    public var isRunning: Bool { state.withLock { $0.procID != nil } }

    /// Processes currently in the tap.
    public var tappedProcesses: [AudioProcessInfo] { state.withLock { $0.processes } }

    /// The tap's native format (nil until started).
    public var tapFormat: AVAudioFormat? { state.withLock { $0.bridge?.format } }

    /// Creates the tap + private aggregate device and starts the IOProc.
    /// - Throws: `.appNotAvailable` (no Chrome audio process), `.permAudioCapture` (refused by the system),
    ///   `.audioDeviceLost` (any other Core Audio failure; retryable).
    public func start() throws(OmiError) {
        if isRunning { return }
        let processes = AudioProcesses.matching(
            AudioProcesses.list(), bundlePrefixes: configuration.bundleIDPrefixes, excludingPID: getpid())
        guard !processes.isEmpty else {
            throw OmiError(.appNotAvailable, underlying: "no audio process matches \(configuration.bundleIDPrefixes)",
                           context: ["app": "Chrome"])
        }
        let description = Self.tapDescription(for: processes.map(\.objectID), muted: configuration.muteTappedProcesses)

        var tapID = AudioObjectID(kAudioObjectUnknown)
        try Self.check(AudioHardwareCreateProcessTap(description, &tapID), "create process tap")
        var aggregateID = AudioObjectID(kAudioObjectUnknown)
        do throws(OmiError) {
            let outputUID = AudioDevices.defaultSystemOutputUID()
            let aggregate = Self.aggregateDescription(
                tapUUID: description.uuid.uuidString, outputDeviceUID: outputUID, name: "Omi meeting notes")
            try Self.check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID), "create aggregate")
            let format = try Self.tapStreamDescription(tapID)
            let bridge = try TapBufferBridge(
                streamDescription: format, ring: ring, stats: stats, maxFrames: configuration.maxFramesPerCallback)
            var procID: AudioDeviceIOProcID?
            try Self.check(
                AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, nil, Self.makeIOBlock(bridge)), "create IOProc")
            guard let procID else { throw OmiError(.audioDeviceLost, underlying: "IOProc id nil") }
            do throws(OmiError) {
                try Self.check(AudioDeviceStart(aggregateID, procID), "start")
            } catch {
                AudioDeviceDestroyIOProcID(aggregateID, procID)
                throw error
            }
            state.withLock { s in
                s.tapID = tapID
                s.aggregateID = aggregateID
                s.procID = procID
                s.bridge = bridge
                s.processes = processes
                s.startedAt = Date()
            }
        } catch {
            if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID) }
            AudioHardwareDestroyProcessTap(tapID)
            throw error
        }
        watchProcessList()
        Log.event(.audio, "process_tap_started", ["processes": .count(processes.count)])
    }

    /// Stops the IOProc and destroys the aggregate device and tap. Safe to call more than once.
    public func stop() {
        let s = state.withLock { s -> State in
            let copy = s
            s = State()
            return copy
        }
        if let listener = s.listener {
            var address = Self.processListAddress
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, listenerQueue, listener.block)
        }
        if let procID = s.procID {
            AudioDeviceStop(s.aggregateID, procID)
            AudioDeviceDestroyIOProcID(s.aggregateID, procID)
        }
        if s.aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(s.aggregateID) }
        if s.tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(s.tapID)
            Log.event(.audio, "process_tap_stopped")
        }
    }

    /// Capture health after at least `minimumSeconds` of delivered audio.
    public func health(minimumSeconds: Double = 15) -> Health {
        let (bridge, processes, startedAt) = state.withLock { ($0.bridge, $0.processes, $0.startedAt) }
        guard let bridge, let startedAt else { return .stopped }
        let frames = bridge.deliveredFrames.load(ordering: .relaxed)
        if frames == 0 {
            return Date().timeIntervalSince(startedAt) > minimumSeconds ? .noCallbacks : .warmingUp
        }
        if bridge.heardSignal.load(ordering: .relaxed) { return .receiving }
        if Double(frames) / bridge.format.sampleRate < minimumSeconds { return .warmingUp }
        let playing = processes.contains { (AudioProcesses.uint32($0.objectID, kAudioProcessPropertyIsRunningOutput) ?? 0) != 0 }
        return playing ? .silentWhileAppPlays : .silent
    }

    /// Throws the audio-capture permission error when `health()` says the tap only hears silence while
    /// Chrome plays, and `.audioDeviceLost` when the IOProc never ran.
    public func requireAudioFlowing(minimumSeconds: Double = 15) throws(OmiError) {
        switch health(minimumSeconds: minimumSeconds) {
        case .silentWhileAppPlays: throw OmiError.permission(.audioCapture)
        case .noCallbacks: throw OmiError(.audioDeviceLost, underlying: "process tap IOProc never ran")
        default: return
        }
    }

    /// Re-reads the process list and updates the tap when Chrome's audio processes changed (a helper
    /// restarted, a new renderer started playing). Returns true when the tap was updated.
    /// 🔬 Updating a live tap's description is unverified on this machine.
    @discardableResult
    public func refreshProcesses() -> Bool {
        let current = AudioProcesses.matching(
            AudioProcesses.list(), bundlePrefixes: configuration.bundleIDPrefixes, excludingPID: getpid())
        let (tapID, old) = state.withLock { ($0.tapID, $0.processes) }
        guard tapID != kAudioObjectUnknown, !current.isEmpty,
            Set(current.map(\.objectID)) != Set(old.map(\.objectID))
        else { return false }
        let description = Self.tapDescription(for: current.map(\.objectID), muted: configuration.muteTappedProcesses)
        // macOS 14: no live retarget; the tap keeps its first processes until the next meeting.
        guard #available(macOS 15.0, *) else { return false }
        do {
            try AudioHardwareTap(id: tapID).setDescription(description)
        } catch {
            Log.event(.audio, "process_tap_update_failed", level: .error)
            return false
        }
        state.withLock { $0.processes = current }
        Log.event(.audio, "process_tap_updated", ["processes": .count(current.count)])
        return true
    }

    // MARK: - Helpers (internal for tests)

    static func tapDescription(for objectIDs: [AudioObjectID], muted: Bool) -> CATapDescription {
        let description = CATapDescription(stereoMixdownOfProcesses: objectIDs)
        description.uuid = UUID()
        description.name = "Omi meeting notes"
        description.isPrivate = true
        description.muteBehavior = muted ? .muted : .unmuted
        // Re-adds a tapped helper by bundle ID if Chrome restarts it (macOS 26).
        if #available(macOS 26.0, *) { description.isProcessRestoreEnabled = true }
        return description
    }

    /// Private, non-stacked aggregate device holding only the tap (plus the system output device as the
    /// clock source when known), auto-starting the tap.
    static func aggregateDescription(tapUUID: String, outputDeviceUID: String?, name: String) -> [String: Any] {
        var d: [String: Any] = [
            kAudioAggregateDeviceNameKey: name,
            kAudioAggregateDeviceUIDKey: "com.nument.app.meeting-tap.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: tapUUID] as [String: Any]
            ],
        ]
        if let outputDeviceUID {
            d[kAudioAggregateDeviceMainSubDeviceKey] = outputDeviceUID
            d[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: outputDeviceUID]]
        }
        return d
    }

    private static func tapStreamDescription(_ tapID: AudioObjectID) throws(OmiError) -> AudioStreamBasicDescription {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd), "tap format")
        return asbd
    }

    private static let processListAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)

    private func watchProcessList() {
        var address = Self.processListAddress
        let block = Self.makeListener(self)
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, listenerQueue, block) == noErr {
            let box = ListenerBox(block)
            state.withLock { $0.listener = box }
        }
    }

    private static func makeListener(_ tap: ProcessAudioTap) -> AudioObjectPropertyListenerBlock {
        return { [weak tap] _, _ in _ = tap?.refreshProcesses() }
    }

    /// Built outside any actor so Core Audio can call it on its IO thread.
    private static func makeIOBlock(_ bridge: TapBufferBridge) -> AudioDeviceIOBlock {
        return { _, input, _, _, _ in bridge.handle(input) }
    }

    /// Maps Core Audio failures: a permission status → PERM-008, everything else → AUD-002 (retryable).
    static func check(_ status: OSStatus, _ stage: String) throws(OmiError) {
        guard status != noErr else { return }
        // 🔬 Which status a TCC refusal produces is unverified; a denial may instead yield silence (see `health`).
        if status == kAudioDevicePermissionsError {
            throw OmiError(.permAudioCapture, underlying: "process tap \(stage) refused: \(status)", context: ["stage": stage])
        }
        throw OmiError(.audioDeviceLost, underlying: "process tap \(stage) failed: \(status)", context: ["stage": stage])
    }
}

/// Holds the process-list listener block (Core Audio's block type isn't `Sendable`).
final class ListenerBox: @unchecked Sendable {
    // @unchecked: immutable after init; only passed back to Core Audio for removal.
    let block: AudioObjectPropertyListenerBlock
    init(_ block: @escaping AudioObjectPropertyListenerBlock) { self.block = block }
}

extension AudioDevices {
    /// UID of the system output device (where Chrome plays), used as the aggregate's clock source.
    static func defaultSystemOutputUID() -> String? {
        guard let id = AudioProcesses.uint32(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultSystemOutputDevice),
            id != kAudioObjectUnknown
        else { return defaultOutputDevice()?.uid }
        return AudioProcesses.string(id, kAudioDevicePropertyDeviceUID) ?? defaultOutputDevice()?.uid
    }
}
