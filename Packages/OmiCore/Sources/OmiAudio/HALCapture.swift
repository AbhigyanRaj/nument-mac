@preconcurrency import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import OmiFoundation

/// Input-only AUHAL capture bound to a specific Core Audio device (Step 6.2).
///
/// Why not `AVAudioEngine.inputNode`: on macOS the engine's input and output nodes share **one** AUHAL,
/// so pointing it at an input-only device (the built-in mic while output is the speakers or AirPods)
/// fails with `-10851` and the engine refuses to start (`IsFormatSampleRateAndChannelCountValid
/// (outputHWFormat)`), measured on macOS 26.5. A separate input-only AUHAL can capture from any device
/// while the engine plays to the default output. Used when voice processing is off (Idle mode);
/// with voice processing on, the engine's own input node is used so echo cancellation has the reference.
///
/// The input callback renders into a pre-allocated buffer and runs `TapProcessor` — no allocation, no locks.
final class HALCapture: @unchecked Sendable {
    // @unchecked: `unit` and `buffer` are touched by the IO thread only between start and stop;
    // configuration happens before `AudioOutputUnitStart` and teardown after `AudioOutputUnitStop`.

    let deviceID: AudioDeviceID
    /// Client format delivered to the converter (device rate and channels, Float32 non-interleaved).
    let format: AVAudioFormat

    private var unit: AudioUnit?
    private let buffer: AVAudioPCMBuffer
    /// Our own buffer list over `buffer`'s channel memory. Rendering into `buffer.mutableAudioBufferList`
    /// directly fails with -50 on macOS 26.5 (measured); a plain list pointing at the same memory works.
    private let renderList: UnsafeMutableAudioBufferListPointer
    private let processor: TapProcessor
    private var deviceListeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private let listenerQueue = DispatchQueue(label: "omi.audio.hal-device")

    /// - Parameter onDeviceChange: called (on a private queue) when the device's sample rate changes or
    ///   it disappears; the owner rebuilds.
    init(
        deviceID: AudioDeviceID, ring: AudioRingBuffer, stats: CaptureStats,
        onDeviceChange: @escaping @Sendable () -> Void
    ) throws(OmiError) {
        self.deviceID = deviceID
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw OmiError(.micUnavailable, underlying: "AUHAL component missing")
        }
        var maybeUnit: AudioUnit?
        try Self.check(AudioComponentInstanceNew(component, &maybeUnit), "instance")
        guard let unit = maybeUnit else { throw OmiError(.micUnavailable, underlying: "AUHAL instance nil") }

        do throws(OmiError) {
            var one: UInt32 = 1
            var zero: UInt32 = 0
            let u32 = UInt32(MemoryLayout<UInt32>.size)
            try Self.check(
                AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &one, u32), "enable input")
            try Self.check(
                AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &zero, u32), "disable output")
            var device = deviceID
            try Self.check(
                AudioUnitSetProperty(
                    unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device,
                    UInt32(MemoryLayout<AudioDeviceID>.size)), "current device")

            // Device-side format (input scope of the input element).
            var hw = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try Self.check(
                AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hw, &size), "hw format")
            guard hw.mSampleRate > 0, hw.mChannelsPerFrame > 0 else {
                throw OmiError(.micUnavailable, underlying: "device has no input channels")
            }
            // Client side: same rate (AUHAL can't resample input) and channels, Float32 non-interleaved.
            guard let client = AVAudioFormat(standardFormatWithSampleRate: hw.mSampleRate, channels: hw.mChannelsPerFrame)
            else { throw OmiError(.micUnavailable, underlying: "client format") }
            var asbd = client.streamDescription.pointee
            try Self.check(
                AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &asbd, size),
                "client format")

            var maxFrames: UInt32 = 4_096
            var mfSize = UInt32(MemoryLayout<UInt32>.size)
            _ = AudioUnitGetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, &mfSize)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: client, frameCapacity: max(maxFrames, 4_096)) else {
                throw OmiError(.micUnavailable, underlying: "capture buffer")
            }
            format = client
            self.buffer = buffer
            let channels = Int(client.channelCount)
            renderList = AudioBufferList.allocate(maximumBuffers: channels)
            for ch in 0..<channels {
                renderList[ch] = AudioBuffer(
                    mNumberChannels: 1, mDataByteSize: 0, mData: buffer.floatChannelData.map { UnsafeMutableRawPointer($0[ch]) })
            }
            processor = TapProcessor(
                converter: try CaptureConverter(inputFormat: client, maxChunkFrames: max(maxFrames, 4_096)), ring: ring,
                stats: stats)
        } catch {
            AudioComponentInstanceDispose(unit)
            throw error
        }
        self.unit = unit

        var callback = AURenderCallbackStruct(
            inputProc: halInputCallback, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        do throws(OmiError) {
            try Self.check(
                AudioUnitSetProperty(
                    unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &callback,
                    UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "input callback")
            try Self.check(AudioUnitInitialize(unit), "initialize")
        } catch {
            dispose()
            throw error
        }
        watchDevice(onDeviceChange)
    }

    deinit {
        dispose()
        freeList()
    }

    func start() throws(OmiError) {
        guard let unit else { throw OmiError(.micUnavailable, underlying: "AUHAL disposed") }
        try Self.check(AudioOutputUnitStart(unit), "start")
    }

    func stop() {
        if let unit { AudioOutputUnitStop(unit) }
    }

    /// IO thread: pull the device's samples into the pre-allocated buffer and hand them on.
    fileprivate func render(
        flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, timeStamp: UnsafePointer<AudioTimeStamp>,
        bus: UInt32, frames: UInt32
    ) -> OSStatus {
        processor.stats.ioCallbacks.add(1, ordering: .relaxed)
        guard let unit, frames <= buffer.frameCapacity else {
            processor.stats.renderErrors.add(1, ordering: .relaxed)
            return kAudio_ParamError
        }
        guard let channelData = buffer.floatChannelData else { return kAudio_ParamError }
        let bytes = frames * UInt32(MemoryLayout<Float>.size)
        for ch in 0..<renderList.count {
            renderList[ch].mDataByteSize = bytes
            renderList[ch].mData = UnsafeMutableRawPointer(channelData[ch])
        }
        let status = AudioUnitRender(unit, flags, timeStamp, bus, frames, renderList.unsafeMutablePointer)
        guard status == noErr else {
            processor.stats.renderErrors.add(1, ordering: .relaxed)
            processor.stats.lastError.store(Int64(status), ordering: .relaxed)
            return status
        }
        buffer.frameLength = frames
        processor.process(buffer)
        return noErr
    }

    private func dispose() {
        for (address, block) in deviceListeners {
            var a = address
            AudioObjectRemovePropertyListenerBlock(deviceID, &a, listenerQueue, block)
        }
        deviceListeners.removeAll()
        guard let unit else { return }
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        self.unit = nil
    }

    private func freeList() {
        free(renderList.unsafeMutablePointer)
    }

    private func watchDevice(_ handler: @escaping @Sendable () -> Void) {
        for selector in [kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyDeviceIsAlive] {
            var address = AudioObjectPropertyAddress(
                mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            let block = Self.makeListener(handler)
            if AudioObjectAddPropertyListenerBlock(deviceID, &address, listenerQueue, block) == noErr {
                deviceListeners.append((address, block))
            }
        }
    }

    private static func makeListener(_ handler: @escaping @Sendable () -> Void) -> AudioObjectPropertyListenerBlock {
        return { _, _ in handler() }
    }

    private static func check(_ status: OSStatus, _ stage: String) throws(OmiError) {
        guard status == noErr else {
            throw OmiError(.micUnavailable, underlying: "AUHAL \(stage) failed: \(status)", context: ["stage": stage])
        }
    }
}

/// C callback for the AUHAL input; `refCon` is an unretained `HALCapture` (kept alive by its owner
/// until the unit is stopped and disposed).
private let halInputCallback: AURenderCallback = { refCon, flags, timeStamp, bus, frames, _ in
    Unmanaged<HALCapture>.fromOpaque(refCon).takeUnretainedValue()
        .render(flags: flags, timeStamp: timeStamp, bus: bus, frames: frames)
}
