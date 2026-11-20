@preconcurrency import AVFoundation
import OmiFoundation

/// Microphone permission state (TCC).
public enum MicPermission: String, Sendable, Equatable {
    case notDetermined, denied, restricted, authorized

    /// True when capture can start (or will prompt).
    public var canCapture: Bool { self == .authorized || self == .notDetermined }
}

/// Microphone permission and "in use by another app" (Steps 3.8, 6.4).
public enum MicStatus {
    /// Current TCC state for audio capture. Never prompts.
    public static var permission: MicPermission {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .authorized
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        @unknown default: return .denied
        }
    }

    /// Prompts if undetermined; returns whether access is granted. Needs `NSMicrophoneUsageDescription`
    /// in the host's Info.plist (a terminal-run tool inherits the terminal's grant instead).
    public static func requestPermission() async -> Bool {
        if permission == .authorized { return true }
        return await AVCaptureDevice.requestAccess(for: .audio)
    }

    /// Throws the `PERM-001` error when capture is impossible.
    public static func requirePermission() throws(OmiError) {
        if !permission.canCapture { throw OmiError.permission(.microphone) }
    }

    /// Whether another app (Google Meet, Zoom…) is capturing from the system default microphone.
    /// Capture still works for Omi; the meeting-notes feature (Step 25) reads this.
    public static var isInUseByAnotherApplication: Bool {
        AVCaptureDevice.default(for: .audio)?.isInUseByAnotherApplication ?? false
    }

    /// Same as `isInUseByAnotherApplication` for a specific device (Core Audio UID == capture uniqueID).
    public static func isInUseByAnotherApplication(deviceUID: String) -> Bool {
        AVCaptureDevice(uniqueID: deviceUID)?.isInUseByAnotherApplication ?? false
    }
}
