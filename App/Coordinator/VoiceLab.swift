import Foundation
import OmiFoundation

/// Opt-in accuracy lab: the last 100 voice requests (audio + what each recognizer heard), kept only on this Mac
/// for 7 days so recognition can be measured and tuned on the owner's real voice. Files are owner-only (0600).
enum VoiceLab {
    static let maxItems = 100
    static let maxAge: TimeInterval = 7 * 24 * 3600

    static var folder: URL { AppPaths.standard.root.appendingPathComponent("voice-lab", isDirectory: true) }

    struct Entry: Codable {
        var id: String
        var at: Date
        var seconds: Double
        var apple: String
        var qwen: String
        var final: String
        var finalMs: Int
    }

    static func save(samples: [Float], apple: String, qwen: String, final: String, finalMs: Int) {
        let entry = Entry(id: UUID().uuidString, at: Date(), seconds: Double(samples.count) / 16_000,
                          apple: apple, qwen: qwen, final: final, finalMs: finalMs)
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let audio = folder.appendingPathComponent("\(entry.id).f32")
            let meta = folder.appendingPathComponent("\(entry.id).json")
            let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
            try? data.write(to: audio, options: .atomic)
            let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try? enc.encode(entry).write(to: meta, options: .atomic)
            for f in [audio, meta] { try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: f.path) }
            prune()
        }
    }

    /// Drops entries older than 7 days and keeps at most 100.
    static func prune() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let metas = files.filter { $0.pathExtension == "json" }
            .map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
            .sorted { $0.1 > $1.1 }
        for (i, (url, date)) in metas.enumerated() where i >= maxItems || Date().timeIntervalSince(date) > maxAge {
            try? fm.removeItem(at: url)
            try? fm.removeItem(at: url.deletingPathExtension().appendingPathExtension("f32"))
        }
    }

    /// Settings → Privacy → "Delete voice lab".
    static func deleteAll() { try? FileManager.default.removeItem(at: folder) }
}
