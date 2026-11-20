import Accelerate
import Foundation

/// Errors from enrollment and verification. `userMessage` is plain-language copy for the enrollment screen.
public enum VoiceIDError: Error, Sendable, Equatable {
    /// Less than ~1 s of speech (verify) or ~1.5 s per phrase (enroll).
    case audioTooShort
    /// The clip is (nearly) silent or clipped badly.
    case audioUnusable
    /// The enrollment phrases don't sound like one person (someone else spoke, or heavy noise).
    case inconsistentEnrollment
    case notEnrolled
    /// The print was made with a different model; re-enroll.
    case printOutdated
    case modelFailed(String)
    case storeFailed(String)

    public var userMessage: String {
        switch self {
        case .audioTooShort: return "That was a bit short. Say the whole phrase, then pause."
        case .audioUnusable: return "I couldn't hear that clearly. Check the mic and try again."
        case .inconsistentEnrollment: return "Those didn't sound alike. Let's record them again, somewhere quiet."
        case .notEnrolled: return "Teach Omi your voice first."
        case .printOutdated: return "Voice ID was updated. Please teach Omi your voice again."
        case .modelFailed: return "Voice ID isn't working right now. Omi will still answer you."
        case .storeFailed: return "I couldn't save your voice print. Unlock your Mac and try again."
        }
    }
}

/// Microphone kind the audio came from. Enrollment on one kind still verifies on the others; adaptation keeps a
/// separate centroid per kind so AirPods and the built-in mic both get closer to the owner over time.
public enum MicKind: String, Sendable, Codable, CaseIterable {
    case builtIn, bluetooth, wired, unknown
}

/// The owner's voice print: unit-length speaker embeddings, never audio. Stored only in the Keychain.
public struct VoicePrint: Sendable, Codable, Equatable {
    public static let currentVersion = 1

    public var version: Int
    public var modelID: String
    public var dimension: Int
    /// Mean of the enrollment embeddings (unit length).
    public var centroid: [Float]
    /// The enrollment embeddings (unit length), kept so adaptation and re-scoring never drift far from them.
    public var enrollment: [[Float]]
    /// Adapted centroids per mic kind (only with adaptation on); scored together with `centroid`.
    public var adapted: [MicKind: [Float]]
    /// Self-similarity of the enrollment clips: mean cosine of each clip to the centroid.
    public var enrollmentSelfScore: Float
    public var enrolledMic: MicKind
    public var createdAt: Date
    public var updatedAt: Date
    /// Utterances folded into `adapted` so far.
    public var adaptCount: Int

    public init(modelID: String, enrollment: [[Float]], mic: MicKind, now: Date = Date()) {
        version = Self.currentVersion
        self.modelID = modelID
        dimension = enrollment.first?.count ?? 0
        self.enrollment = enrollment
        let c = VectorMath.centroid(enrollment)
        centroid = c
        adapted = [:]
        enrollmentSelfScore = enrollment.isEmpty ? 0
            : enrollment.map { VectorMath.cosine($0, c) }.reduce(0, +) / Float(enrollment.count)
        enrolledMic = mic
        createdAt = now
        updatedAt = now
        adaptCount = 0
    }

    /// Best cosine against the enrolled centroid and the adapted centroid for `mic` (if any).
    public func score(_ embedding: [Float], mic: MicKind) -> Float {
        var best = VectorMath.cosine(embedding, centroid)
        if let a = adapted[mic] { best = max(best, VectorMath.cosine(embedding, a)) }
        return best
    }

    // Compact Keychain form: floats as base64 little-endian Float32.
    enum CodingKeys: String, CodingKey {
        case version, modelID, dimension, centroid, enrollment, adapted, enrollmentSelfScore, enrolledMic,
            createdAt, updatedAt, adaptCount
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        modelID = try c.decode(String.self, forKey: .modelID)
        dimension = try c.decode(Int.self, forKey: .dimension)
        centroid = try Self.unpack(c.decode(String.self, forKey: .centroid))
        enrollment = try c.decode([String].self, forKey: .enrollment).map(Self.unpack)
        let a = try c.decodeIfPresent([String: String].self, forKey: .adapted) ?? [:]
        adapted = try Dictionary(uniqueKeysWithValues: a.compactMap { k, v in
            try MicKind(rawValue: k).map { ($0, try Self.unpack(v)) }
        })
        enrollmentSelfScore = try c.decode(Float.self, forKey: .enrollmentSelfScore)
        enrolledMic = try c.decodeIfPresent(MicKind.self, forKey: .enrolledMic) ?? .unknown
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        adaptCount = try c.decodeIfPresent(Int.self, forKey: .adaptCount) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(modelID, forKey: .modelID)
        try c.encode(dimension, forKey: .dimension)
        try c.encode(Self.pack(centroid), forKey: .centroid)
        try c.encode(enrollment.map(Self.pack), forKey: .enrollment)
        try c.encode(Dictionary(uniqueKeysWithValues: adapted.map { ($0.key.rawValue, Self.pack($0.value)) }),
                     forKey: .adapted)
        try c.encode(enrollmentSelfScore, forKey: .enrollmentSelfScore)
        try c.encode(enrolledMic, forKey: .enrolledMic)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encode(adaptCount, forKey: .adaptCount)
    }

    static func pack(_ v: [Float]) -> String {
        v.withUnsafeBufferPointer { Data(buffer: $0) }.base64EncodedString()
    }

    static func unpack(_ s: String) throws -> [Float] {
        guard let data = Data(base64Encoded: s), data.count % 4 == 0 else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "bad vector"))
        }
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }
}

/// Small vector helpers (Accelerate).
public enum VectorMath {
    public static func dot(_ a: [Float], _ b: [Float]) -> Float {
        precondition(a.count == b.count, "dimension mismatch")
        var r: Float = 0
        vDSP_dotpr(a, 1, b, 1, &r, vDSP_Length(a.count))
        return r
    }

    public static func normalized(_ v: [Float]) -> [Float] {
        let n = dot(v, v).squareRoot()
        guard n > 0 else { return v }
        return v.map { $0 / n }
    }

    public static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return -1 }
        let d = dot(a, b), na = dot(a, a).squareRoot(), nb = dot(b, b).squareRoot()
        return na > 0 && nb > 0 ? d / (na * nb) : -1
    }

    /// Normalised mean of unit vectors.
    public static func centroid(_ vs: [[Float]]) -> [Float] {
        guard let first = vs.first else { return [] }
        var sum = [Float](repeating: 0, count: first.count)
        for v in vs { vDSP_vadd(sum, 1, v, 1, &sum, 1, vDSP_Length(sum.count)) }
        return normalized(sum)
    }
}
