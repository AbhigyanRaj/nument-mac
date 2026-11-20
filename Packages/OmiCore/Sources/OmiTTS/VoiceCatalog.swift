import Foundation

/// Which runtime speaks a voice. The raw value is the voice-id prefix ("kokoro:af_heart").
public enum VoiceEngineKind: String, Sendable, Codable, CaseIterable {
    case phonon, kokoro, pocket, supertonic

    public var prefix: String { rawValue + ":" }

    /// The engine a voice id belongs to; nil for Apple voices.
    public static func of(_ voice: VoiceID) -> VoiceEngineKind? {
        allCases.first { voice.rawValue.hasPrefix($0.prefix) }
    }
}

/// A model-specific setting a voice supports (shown in Settings only for the active voice).
public enum VoiceOptionKind: String, Sendable, Codable, CaseIterable {
    /// Sampling temperature: calmer and steadier ↔ livelier and more varied (Phonon, Pocket TTS).
    case expressiveness
    /// Flow-matching steps: quicker to start ↔ cleaner audio (Supertonic).
    case quality
}

/// Per-voice settings carried on every synthesis request. nil = the model's default.
public struct VoiceOptions: Sendable, Equatable, Codable {
    /// 0 (calm) … 1 (lively); 0.5 is the model default.
    public var expressiveness: Double?
    /// Supertonic denoising steps (2 … 8). Fewer start sooner, more sound cleaner.
    public var qualitySteps: Int?

    public init(expressiveness: Double? = nil, qualitySteps: Int? = nil) {
        self.expressiveness = expressiveness
        self.qualitySteps = qualitySteps
    }

    /// Temperature for a model whose default is `base`: 0 → base × 0.4, 0.5 → base, 1 → base × 1.6.
    public static func temperature(expressiveness: Double?, base: Float) -> Float? {
        guard let e = expressiveness else { return nil }
        let clamped = Float(min(max(e, 0), 1))
        return base * (0.4 + 1.2 * clamped)
    }
}

/// One file of a voice pack: where it goes inside the pack folder, where it comes from, and what it must hash to.
public struct VoicePackFile: Sendable, Hashable {
    /// Relative path inside `models/<pack>/` (never absolute, never "..").
    public let path: String
    public let url: URL
    public let size: Int64
    /// Lower-case hex SHA-256.
    public let sha256: String

    public init(path: String, url: URL, size: Int64, sha256: String) {
        self.path = path
        self.url = url
        self.size = size
        self.sha256 = sha256
    }

    /// A pinned Hugging Face file: `https://huggingface.co/<repo>/resolve/<revision>/<remotePath>`.
    static func hf(_ repo: String, _ revision: String, _ remotePath: String, local: String, size: Int64, sha256: String)
        -> VoicePackFile
    {
        let encoded = remotePath.split(separator: "/").map {
            String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0)
        }.joined(separator: "/")
        return VoicePackFile(
            path: local, url: URL(string: "https://huggingface.co/\(repo)/resolve/\(revision)/\(encoded)")!,
            size: size, sha256: sha256)
    }

    /// Safe relative path: no absolute paths, no "..", no empty components.
    public var isSafePath: Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("~") else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != ".." && $0 != "." }
    }
}

/// One voice inside a pack, as listed in Settings.
public struct LibraryVoice: Sendable, Hashable, Identifiable {
    public let id: VoiceID
    public let name: String
    public let gender: VoiceInfo.Gender
    /// Short tag ("Fastest", "Most natural"), or nil.
    public let badge: String?
    public let pros: String
    public let cons: String
    public let options: [VoiceOptionKind]
    /// Languages besides English the voice reads natively (BCP-47), e.g. `hi-IN` for Supertonic.
    public let alsoSpeaks: [String]

    public init(id: VoiceID, name: String, gender: VoiceInfo.Gender, badge: String?, pros: String, cons: String,
                options: [VoiceOptionKind] = [], alsoSpeaks: [String] = []) {
        self.id = id
        self.name = name
        self.gender = gender
        self.badge = badge
        self.pros = pros
        self.cons = cons
        self.options = options
        self.alsoSpeaks = alsoSpeaks
    }

    /// As an installed voice for the pickers (English, plus `alsoSpeaks`).
    public var info: VoiceInfo {
        VoiceInfo(id: id, name: name, language: "en-US", quality: .premium, gender: gender, alsoSpeaks: alsoSpeaks)
    }

    /// The model's own voice name ("af_heart" for "kokoro:af_heart").
    public var modelVoice: String {
        let raw = id.rawValue
        guard let colon = raw.firstIndex(of: ":") else { return raw }
        return String(raw[raw.index(after: colon)...])
    }
}

/// A downloadable (or built-in) model with its voices.
public struct VoicePack: Sendable, Identifiable {
    public enum Availability: Sendable, Equatable {
        /// Shipped/installed with Omi (Phonon).
        case builtIn
        /// Optional download from `files`.
        case download
        /// Listed but not installable yet; the reason is shown.
        case comingSoon(String)
    }

    /// Folder name under `models/` ("kokoro-82m").
    public let id: String
    public let name: String
    public let engine: VoiceEngineKind
    public let voices: [LibraryVoice]
    public let files: [VoicePackFile]
    public let licence: String
    public let licenceURL: URL
    /// Credit line required by the licence (CC-BY), shown under the row.
    public let attribution: String?
    public let availability: Availability
    /// RAM while loaded, measured on the M1 (MB), for the row's detail.
    public let ramMB: Int?

    public init(id: String, name: String, engine: VoiceEngineKind, voices: [LibraryVoice], files: [VoicePackFile],
                licence: String, licenceURL: URL, attribution: String? = nil, availability: Availability,
                ramMB: Int? = nil) {
        self.id = id
        self.name = name
        self.engine = engine
        self.voices = voices
        self.files = files
        self.licence = licence
        self.licenceURL = licenceURL
        self.attribution = attribution
        self.availability = availability
        self.ramMB = ramMB
    }

    /// Bytes to download.
    public var size: Int64 { files.reduce(0) { $0 + $1.size } }

    /// Changes whenever any pinned file changes; stored in the install receipt.
    public var fingerprint: String {
        var hasher = SHA256Hasher()
        for f in files.sorted(by: { $0.path < $1.path }) { hasher.update("\(f.path)|\(f.size)|\(f.sha256)\n") }
        return hasher.hexDigest()
    }
}

/// The voice library catalog (owner's ranking, Nov 2026: Kokoro Heart and Pocket TTS Alba best, then Phonon
/// Juniper, Kokoro Bella, Supertonic F1). Pros/cons are one short line each; no em dashes in UI text.
public enum VoiceCatalog {
    public static let phonon = VoicePack(
        id: "phonon-31m-en", name: "Phonon 31M", engine: .phonon,
        voices: [
            LibraryVoice(
                id: PhononSpeechEngine.defaultVoice, name: "Juniper", gender: .female, badge: "Fastest",
                pros: "Speaks almost instantly; light on memory",
                cons: "A little flatter than Heart or Alba", options: [.expressiveness]),
        ],
        files: [], licence: "Apache-2.0", licenceURL: URL(string: "https://huggingface.co/gradium/phonon-31m-en")!,
        availability: .builtIn, ramMB: 95)

    public static let kokoro = VoicePack(
        id: "kokoro-82m", name: "Kokoro 82M", engine: .kokoro,
        voices: [
            LibraryVoice(
                id: "kokoro:af_heart", name: "Heart", gender: .female, badge: "Most natural",
                pros: "Warm and very natural; reads names and times well",
                cons: "About 0.4 s before it starts; about 1 GB of memory"),
            LibraryVoice(
                id: "kokoro:af_bella", name: "Bella", gender: .female, badge: nil,
                pros: "Bright and friendly; same download as Heart",
                cons: "About 0.4 s before it starts; about 1 GB of memory"),
        ],
        files: VoiceCatalogFiles.kokoro, licence: "Apache-2.0",
        licenceURL: URL(string: "https://huggingface.co/FluidInference/kokoro-82m-coreml")!,
        availability: .download, ramMB: VoiceCatalogFiles.kokoroRAM)

    public static let pocket = VoicePack(
        id: "pocket-tts", name: "Pocket TTS", engine: .pocket,
        voices: [
            LibraryVoice(
                id: "pocket:alba", name: "Alba", gender: .female, badge: "Most expressive",
                pros: "Lively and natural; starts in about 0.2 s",
                cons: "Largest download; about 0.8 GB of memory", options: [.expressiveness]),
        ],
        files: VoiceCatalogFiles.pocket, licence: "CC-BY-4.0",
        licenceURL: URL(string: "https://huggingface.co/FluidInference/pocket-tts-coreml")!,
        attribution: "Pocket TTS by Kyutai (CC BY 4.0), Core ML port by FluidInference",
        availability: VoiceCatalogFiles.pocket.isEmpty ? .comingSoon("No stable native port yet") : .download,
        ramMB: VoiceCatalogFiles.pocketRAM)

    public static let supertonic = VoicePack(
        id: "supertonic-3", name: "Supertonic 3", engine: .supertonic,
        voices: [
            LibraryVoice(
                id: "supertonic:F1", name: "F1", gender: .female, badge: "Hindi",
                pros: "Speaks Hindi and English; fast, clear and light",
                cons: "Less natural in English than the others", options: [.quality], alsoSpeaks: ["hi-IN"]),
            LibraryVoice(
                id: "supertonic:M1", name: "M1", gender: .male, badge: nil,
                pros: "Male voice for Hindi and English; same download as F1",
                cons: "Less natural in English than the others", options: [.quality], alsoSpeaks: ["hi-IN"]),
        ],
        files: VoiceCatalogFiles.supertonic, licence: "OpenRAIL-M",
        licenceURL: URL(string: "https://huggingface.co/FluidInference/supertonic-3-coreml")!,
        attribution: "Supertonic 3 by Supertone (OpenRAIL-M, use restrictions apply)",
        availability: .download, ramMB: VoiceCatalogFiles.supertonicRAM)

    /// Settings order: the owner's ranking.
    public static let packs: [VoicePack] = [kokoro, pocket, phonon, supertonic]

    /// Every catalog voice in the owner's ranking (Heart, Alba, Juniper, Bella, F1, M1).
    public static var rankedVoices: [(pack: VoicePack, voice: LibraryVoice)] {
        let order: [VoiceID] = ["kokoro:af_heart", "pocket:alba", PhononSpeechEngine.defaultVoice, "kokoro:af_bella",
                                "supertonic:F1", "supertonic:M1"]
        let all = packs.flatMap { p in p.voices.map { (pack: p, voice: $0) } }
        return order.compactMap { id in all.first { $0.voice.id == id } }
    }

    public static func pack(for voice: VoiceID) -> VoicePack? {
        guard let kind = VoiceEngineKind.of(voice) else { return nil }
        return packs.first { $0.engine == kind }
    }

    public static func voice(_ id: VoiceID) -> LibraryVoice? {
        packs.lazy.flatMap(\.voices).first { $0.id == id }
    }

    /// The default Hindi voice (Supertonic F1); M1 is the male choice.
    public static let defaultHindiVoice: VoiceID = "supertonic:F1"
    /// Settings → Hindi voice ▶ (spoken with `.hindi`, so Devanagari routes to the Hindi voice).
    public static let hindiPreviewLine = "नमस्ते, मैं ओमी हूँ। बताइए, क्या करना है?"
    /// The pack Omi installs by default (Hindi replies).
    public static var defaultPacks: [VoicePack] { [supertonic] }

    /// Catalog voices that read Hindi (Devanagari), F1 first.
    public static var hindiVoices: [(pack: VoicePack, voice: LibraryVoice)] {
        packs.flatMap { p in p.voices.filter { $0.alsoSpeaks.contains("hi-IN") }.map { (pack: p, voice: $0) } }
    }
}
