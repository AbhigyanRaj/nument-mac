import AudioToolbox
import CoreAudio
import Foundation
import OmiFoundation
import Synchronization

/// A Core Audio device, as listed in Settings → Voice → Microphone (Step 6.2).
public struct AudioDevice: Sendable, Hashable, Identifiable {
    public enum Transport: Sendable, Hashable {
        case builtIn, usb, bluetooth, bluetoothLE, aggregate, virtual, hdmi, displayPort, airPlay, thunderbolt
        case other(UInt32)

        init(_ raw: UInt32) {
            switch raw {
            case kAudioDeviceTransportTypeBuiltIn: self = .builtIn
            case kAudioDeviceTransportTypeUSB: self = .usb
            case kAudioDeviceTransportTypeBluetooth: self = .bluetooth
            case kAudioDeviceTransportTypeBluetoothLE: self = .bluetoothLE
            case kAudioDeviceTransportTypeAggregate: self = .aggregate
            case kAudioDeviceTransportTypeVirtual: self = .virtual
            case kAudioDeviceTransportTypeHDMI: self = .hdmi
            case kAudioDeviceTransportTypeDisplayPort: self = .displayPort
            case kAudioDeviceTransportTypeAirPlay: self = .airPlay
            case kAudioDeviceTransportTypeThunderbolt: self = .thunderbolt
            default: self = .other(raw)
            }
        }
    }

    public let id: AudioDeviceID
    /// Persistent identifier (survives reboots); store this in settings, not `id`.
    public let uid: String
    public let name: String
    public let transport: Transport
    public let inputChannels: Int
    public let outputChannels: Int
    public let nominalSampleRate: Double

    public var hasInput: Bool { inputChannels > 0 }
    public var hasOutput: Bool { outputChannels > 0 }
    public var isBuiltIn: Bool { transport == .builtIn }
    /// Bluetooth headsets (AirPods): capturing from them forces the low-quality HFP profile.
    public var isBluetooth: Bool { transport == .bluetooth || transport == .bluetoothLE }
}

/// Core Audio device queries and AUHAL device selection.
public enum AudioDevices {
    /// Every audio device known to the system.
    public static func all() -> [AudioDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap(device(id:))
    }

    /// Devices with at least one input channel.
    public static func inputDevices() -> [AudioDevice] { all().filter(\.hasInput) }

    /// Devices with at least one output channel.
    public static func outputDevices() -> [AudioDevice] { all().filter(\.hasOutput) }

    /// The built-in microphone, or nil in clamshell mode (lid closed) or on Macs without one.
    public static func builtInMicrophone() -> AudioDevice? {
        inputDevices().first { $0.isBuiltIn && isAlive($0.id) }
    }

    public static func defaultInputDevice() -> AudioDevice? {
        defaultDeviceID(kAudioHardwarePropertyDefaultInputDevice).flatMap(device(id:))
    }

    public static func defaultOutputDevice() -> AudioDevice? {
        defaultDeviceID(kAudioHardwarePropertyDefaultOutputDevice).flatMap(device(id:))
    }

    public static func device(uid: String) -> AudioDevice? {
        all().first { $0.uid == uid }
    }

    /// Reads one device's properties; nil if it vanished.
    public static func device(id: AudioDeviceID) -> AudioDevice? {
        guard let uid = stringProperty(id, kAudioDevicePropertyDeviceUID) else { return nil }
        let name = stringProperty(id, kAudioObjectPropertyName) ?? uid
        let transport = uint32Property(id, kAudioDevicePropertyTransportType) ?? 0
        var rate: Float64 = 0
        var rateSize = UInt32(MemoryLayout<Float64>.size)
        var rateAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        _ = AudioObjectGetPropertyData(id, &rateAddress, 0, nil, &rateSize, &rate)
        return AudioDevice(
            id: id, uid: uid, name: name, transport: AudioDevice.Transport(transport),
            inputChannels: channelCount(id, scope: kAudioObjectPropertyScopeInput),
            outputChannels: channelCount(id, scope: kAudioObjectPropertyScopeOutput), nominalSampleRate: rate)
    }

    /// Whether the device is present and usable.
    public static func isAlive(_ id: AudioDeviceID) -> Bool {
        (uint32Property(id, kAudioDevicePropertyDeviceIsAlive) ?? 0) != 0
    }

    /// Whether any process (including Omi) is doing I/O on the device.
    public static func isRunningSomewhere(_ id: AudioDeviceID) -> Bool {
        (uint32Property(id, kAudioDevicePropertyDeviceIsRunningSomewhere) ?? 0) != 0
    }

    /// Points an AUHAL (e.g. `engine.inputNode.audioUnit`) at `deviceID`. Call before the engine starts.
    public static func setCurrentDevice(_ deviceID: AudioDeviceID, on unit: AudioUnit) throws(OmiError) {
        var id = deviceID
        let status = AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id,
            UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr else {
            throw OmiError(.micUnavailable, underlying: "set CurrentDevice failed: \(status)")
        }
    }

    /// The device an AUHAL is currently bound to.
    public static func currentDevice(of unit: AudioUnit) -> AudioDeviceID? {
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id, &size)
        return status == noErr && id != 0 ? id : nil
    }

    // MARK: - Private helpers

    private static func defaultDeviceID(_ selector: AudioObjectPropertySelector) -> AudioDeviceID? {
        let id = uint32Property(AudioObjectID(kAudioObjectSystemObject), selector) ?? 0
        return id == 0 ? nil : id
    }

    private static func uint32Property(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func stringProperty(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) { ptr in
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, ptr)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func channelCount(_ id: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, list) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(list).reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}

/// Watches system-level device changes (default input/output, device list) — Step 6.4. The handler
/// runs on a private serial queue; hop to your own isolation from there.
public final class AudioDeviceChangeListener: @unchecked Sendable {
    // @unchecked: `registrations` is immutable after init; the blocks are only handed back to Core Audio.
    public enum Change: Sendable, Equatable {
        case defaultInput, defaultOutput, deviceList
    }

    private let queue = DispatchQueue(label: "omi.audio.device-listener")
    private let registrations: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)]

    public init(handler: @escaping @Sendable (Change) -> Void) {
        let changes: [(AudioObjectPropertySelector, Change)] = [
            (kAudioHardwarePropertyDefaultInputDevice, .defaultInput),
            (kAudioHardwarePropertyDefaultOutputDevice, .defaultOutput),
            (kAudioHardwarePropertyDevices, .deviceList),
        ]
        var registered: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
        for (selector, change) in changes {
            var address = AudioObjectPropertyAddress(
                mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            let block = Self.makeBlock(change, handler)
            if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block) == noErr {
                registered.append((address, block))
            }
        }
        registrations = registered
    }

    deinit {
        for (address, block) in registrations {
            var a = address
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, queue, block)
        }
    }

    private static func makeBlock(
        _ change: Change, _ handler: @escaping @Sendable (Change) -> Void
    ) -> AudioObjectPropertyListenerBlock {
        return { _, _ in handler(change) }
    }
}
