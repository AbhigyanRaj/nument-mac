import AVFoundation
import CoreAudio
import Foundation
import OmiFoundation
import Testing
@testable import OmiAudio

@Suite struct ProcessTapTests {
    @Test func matchesChromeFamilyOnly() {
        let all = [
            AudioProcessInfo(objectID: 10, pid: 100, bundleID: "com.google.Chrome", isRunningOutput: false),
            AudioProcessInfo(objectID: 11, pid: 101, bundleID: "com.google.Chrome.helper", isRunningOutput: true),
            AudioProcessInfo(objectID: 12, pid: 102, bundleID: "com.google.Chrome.canary", isRunningOutput: false),
            AudioProcessInfo(objectID: 13, pid: 103, bundleID: "com.google.Chromecast.app", isRunningOutput: true),
            AudioProcessInfo(objectID: 14, pid: 104, bundleID: "com.spotify.client", isRunningOutput: true),
            AudioProcessInfo(objectID: 15, pid: 105, bundleID: nil, isRunningOutput: true),
            AudioProcessInfo(objectID: 9, pid: 99, bundleID: "com.google.Chrome.helper", isRunningOutput: true),
        ]
        let m = AudioProcesses.matching(all, bundlePrefixes: AudioProcesses.chromeBundlePrefixes, excludingPID: 99)
        #expect(m.map(\.objectID) == [10, 11, 12])
    }

    @Test func liveProcessEnumerationNeedsNoPermission() {
        // Reads Core Audio's process list on this Mac (no tap is created, so no TCC prompt).
        let list = AudioProcesses.list()
        #expect(list.allSatisfy { $0.objectID != kAudioObjectUnknown })
        #expect(Set(list.map(\.objectID)).count == list.count)
    }

    @Test func tapAndAggregateDescriptions() throws {
        let tap = ProcessAudioTap.tapDescription(for: [42, 43], muted: false)
        #expect(tap.processes == [42, 43])
        #expect(tap.isPrivate)
        #expect(tap.muteBehavior == .unmuted)
        #expect(!tap.isMono)

        let agg = ProcessAudioTap.aggregateDescription(tapUUID: "TAP-UUID", outputDeviceUID: "BuiltInSpeakerDevice", name: "Omi")
        #expect(agg[kAudioAggregateDeviceIsPrivateKey] as? Bool == true)
        #expect(agg[kAudioAggregateDeviceTapAutoStartKey] as? Bool == true)
        #expect(agg[kAudioAggregateDeviceMainSubDeviceKey] as? String == "BuiltInSpeakerDevice")
        let taps = try #require(agg[kAudioAggregateDeviceTapListKey] as? [[String: Any]])
        #expect(taps.first?[kAudioSubTapUIDKey] as? String == "TAP-UUID")
        #expect((agg[kAudioAggregateDeviceUIDKey] as? String)?.hasPrefix("com.voicely.omi.meeting-tap.") == true)

        let noOutput = ProcessAudioTap.aggregateDescription(tapUUID: "T", outputDeviceUID: nil, name: "Omi")
        #expect(noOutput[kAudioAggregateDeviceSubDeviceListKey] == nil)
    }

    @Test func bridgeConvertsInterleavedStereo48kTo16kMono() throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true))
        let ring = AudioRingBuffer(capacity: 48_000)
        let bridge = try TapBufferBridge(streamDescription: format.streamDescription.pointee, ring: ring, stats: CaptureStats())
        let frames = 480
        let tone = TestSignals.sine(frequency: 440, sampleRate: 48_000, seconds: 1.0, amplitude: 0.5)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        var offset = 0
        while offset + frames <= tone.count {
            let data = try #require(buffer.floatChannelData?[0])
            for i in 0..<frames {
                data[2 * i] = tone[offset + i]
                data[2 * i + 1] = tone[offset + i]
            }
            buffer.frameLength = AVAudioFrameCount(frames)
            bridge.handle(buffer.audioBufferList)
            offset += frames
        }
        let heard = bridge.heardSignal.load(ordering: .relaxed)
        #expect(heard)
        let delivered = bridge.deliveredFrames.load(ordering: .relaxed)
        #expect(delivered == 48_000)
        // ≈ 16,000 samples out (converter latency keeps a few back).
        #expect(abs(Int(ring.endIndex) - 16_000) < 200)
        let out = ring.copy(from: 4_000, to: 12_000).samples
        let f = TestSignals.zeroCrossingFrequency(out[...], sampleRate: 16_000)
        #expect(abs(f - 440) < 5)
    }

    @Test func silenceIsTrackedForThePermissionHeuristic() throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true))
        let bridge = try TapBufferBridge(streamDescription: format.streamDescription.pointee, ring: AudioRingBuffer(), stats: CaptureStats())
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
        buffer.frameLength = 512
        bridge.handle(buffer.audioBufferList)
        let heard = bridge.heardSignal.load(ordering: .relaxed)
        #expect(!heard)
        let delivered = bridge.deliveredFrames.load(ordering: .relaxed)
        #expect(delivered == 512)
    }

    @Test func notStartedTapReportsStopped() throws {
        let tap = ProcessAudioTap()
        #expect(!tap.isRunning)
        #expect(tap.health() == .stopped)
        try tap.requireAudioFlowing()
        tap.stop()
    }

    @Test func statusMapping() {
        #expect(throws: OmiError.self) { try ProcessAudioTap.check(kAudioDevicePermissionsError, "x") }
        do {
            try ProcessAudioTap.check(kAudioDevicePermissionsError, "x")
        } catch {
            #expect(error.code == .permAudioCapture)
        }
        do {
            try ProcessAudioTap.check(kAudioHardwareBadObjectError, "x")
        } catch {
            #expect(error.code == .audioDeviceLost)
        }
    }
}
