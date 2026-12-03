import CryptoKit
import Foundation
import OmiASR
import OmiFoundation
import OmiTTS

/// Fresh installs get their on-device engines here (no developer-machine files):
/// - Phonon voices (the default voice, 131 MB zipped): downloaded on first launch from the public Nument downloads
///   repo, size + SHA-256 checked, so the installer stays small. Until it's ready Omi speaks with Apple's voice.
///   Dev builds that still bundle it (OMI_BUNDLE_PHONON=1) copy it from Resources/Models instead.
/// - Qwen3-ASR (the hearing model, 850 MB): downloaded from its public Hugging Face repo, size + SHA-256 checked.
enum ModelProvisioner {
    static let phononURL = URL(string: "https://github.com/AbhigyanRaj/nument-downloads/releases/download/models-1/phonon-31m-en.zip")!
    static let phononSize: Int64 = 137_305_641
    static let phononSHA256 = "cc3874161e5c136ba7fe98b011fe2f85901884eae35315a1500bce6c72b11aff"

    static var phononReady: Bool { PhononSpeechEngine.isInstalled && phononComplete(PhononSpeechEngine.modelDirectory) }
    @MainActor private static var phononTask: Task<Bool, Never>?

    /// Makes the default voice available: bundled copy if there is one, else a one-time download. Safe to call
    /// repeatedly (one download at a time). Returns true when Phonon is usable.
    @MainActor
    static func provisionPhonon() async -> Bool {
        if ensurePhonon() { return true }
        if let running = phononTask { return await running.value }
        let task = Task.detached(priority: .utility) { await downloadPhonon() }
        phononTask = task
        let ok = await task.value
        phononTask = nil
        return ok
    }

    /// Downloads the Phonon zip, checks size and SHA-256, unzips it next to its final place, then swaps it in.
    static func downloadPhonon() async -> Bool {
        if phononReady { return true }
        let fm = FileManager.default
        let dest = PhononSpeechEngine.modelDirectory
        let staging = dest.deletingLastPathComponent().appendingPathComponent(".phonon-staging-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            let (tmp, response) = try await URLSession.shared.download(from: phononURL)
            defer { try? fm.removeItem(at: tmp) }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { Log.event(.tts, "phonon_download_http"); return false }
            let size = (try? fm.attributesOfItem(atPath: tmp.path)[.size] as? Int64) ?? 0
            guard size == phononSize, try sha256(of: tmp) == phononSHA256 else {
                Log.event(.tts, "phonon_download_mismatch")
                return false
            }
            let unzip = Process()
            unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            unzip.arguments = ["-x", "-k", tmp.path, staging.path]
            try unzip.run()
            unzip.waitUntilExit()
            let unpacked = staging.appendingPathComponent("phonon-31m-en", isDirectory: true)
            guard unzip.terminationStatus == 0, PhononSpeechEngine.isInstalled(at: unpacked) else {
                Log.event(.tts, "phonon_unzip_failed")
                return false
            }
            if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            try fm.moveItem(at: unpacked, to: dest)
            Log.event(.tts, "phonon_downloaded")
            return PhononSpeechEngine.isInstalled
        } catch {
            Log.error(.tts, OmiError.wrap(error), context: "phonon_download_failed")
            return false
        }
    }

    static let qwenURL = URL(string: "https://huggingface.co/handy-computer/Qwen3-ASR-0.6B-gguf/resolve/main/Qwen3-ASR-0.6B-Q8_0.gguf")!
    static let qwenSize: Int64 = 850_423_456
    static let qwenSHA256 = "f081b2d5e23bd669d92cc331d722a8a0681943b8e6f34b48996fd5c319b5acd8"

    static var qwenInstalled: Bool { FileManager.default.fileExists(atPath: QwenGGUF.defaultModelURL.path) }

    /// Copies bundled Phonon voices into place if they're missing (dev builds). Returns true when Phonon is usable.
    @discardableResult
    static func ensurePhonon() -> Bool {
        if phononReady { return true }
        guard let src = Bundle.main.resourceURL?.appendingPathComponent("Models/phonon-31m-en"),
              FileManager.default.fileExists(atPath: src.appendingPathComponent("bundle.json").path) else {
            return false
        }
        do {
            try FileManager.default.createDirectory(at: PhononSpeechEngine.modelDirectory.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: PhononSpeechEngine.modelDirectory.path) {
                try FileManager.default.removeItem(at: PhononSpeechEngine.modelDirectory)
            }
            try FileManager.default.copyItem(at: src, to: PhononSpeechEngine.modelDirectory)
            Log.event(.tts, "phonon_installed")
            return PhononSpeechEngine.isInstalled
        } catch {
            Log.error(.tts, OmiError.wrap(error), context: "phonon_install_failed")
            return false
        }
    }

    /// A copy interrupted mid-way (or an old wipe) can leave a compiled model without its `coremldata.bin`;
    /// Core ML then refuses to load it and Omi silently falls back to the Apple voice. Every `.mlmodelc` must be whole.
    static func phononComplete(_ dir: URL) -> Bool {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: dir.path) else { return false }
        return items.filter { $0.hasSuffix(".mlmodelc") }.allSatisfy {
            fm.fileExists(atPath: dir.appendingPathComponent($0).appendingPathComponent("coremldata.bin").path)
        }
    }

    /// Downloads the hearing model if it's missing. Verifies size and SHA-256 before moving it into place.
    static func downloadQwen() async -> Bool {
        if qwenInstalled { return true }
        let dest = QwenGGUF.defaultModelURL
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            let (tmp, response) = try await URLSession.shared.download(from: qwenURL)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { try? fm.removeItem(at: tmp); return false }
            let size = (try? fm.attributesOfItem(atPath: tmp.path)[.size] as? Int64) ?? 0
            guard size == qwenSize, try sha256(of: tmp) == qwenSHA256 else {
                try? fm.removeItem(at: tmp)
                Log.event(.asr, "qwen_download_mismatch")
                return false
            }
            if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            try fm.moveItem(at: tmp, to: dest)
            Log.event(.asr, "qwen_installed")
            return true
        } catch {
            Log.error(.asr, OmiError.wrap(error), context: "qwen_download_failed")
            return false
        }
    }

    static func sha256(of url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try h.read(upToCount: 4 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
