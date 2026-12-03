import AppKit
import Foundation
import PDFKit

/// The text inside a file, so Omi can answer from it ("how much was the October invoice?", "read Riya's resume").
/// PDFs through PDFKit, Word/RTF/HTML through AppKit's document readers, everything else as UTF-8 text.
public enum FileText {
    public enum Failure: Error, Equatable {
        case notFound, folder, privateFile, binary, empty
    }

    public struct Text: Sendable, Equatable {
        public var text: String
        public var truncated: Bool
        public var pages: Int?
    }

    /// Never read: keys, credentials, wallets, keychains.
    static let privateMarkers = ["/.ssh/", "/.gnupg/", "/.aws/", "/keychains/", ".env", "id_rsa", "id_ed25519", ".pem", ".p12", ".key",
                                 "credentials", "secrets", ".nument-deploy"]

    public static func isPrivate(_ path: String) -> Bool {
        let p = path.lowercased()
        return privateMarkers.contains { p.contains($0) }
    }

    static let attributedTypes: Set<String> = ["docx", "doc", "rtf", "rtfd", "odt", "html", "htm", "webarchive"]
    static let binaryTypes: Set<String> = ["png", "jpg", "jpeg", "heic", "gif", "mp3", "mp4", "mov", "m4a", "wav", "zip", "dmg", "app",
                                           "pkg", "xlsx", "pptx", "key", "numbers", "pages", "sqlite", "db"]

    public static func read(path: String, maxChars: Int = 6_000) -> Result<Text, Failure> {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return .failure(.notFound) }
        if isDir.boolValue { return .failure(.folder) }
        if isPrivate(url.path) { return .failure(.privateFile) }
        let ext = url.pathExtension.lowercased()
        var pages: Int?
        let raw: String?
        if ext == "pdf" {
            let doc = PDFDocument(url: url)
            pages = doc?.pageCount
            raw = doc?.string
        } else if attributedTypes.contains(ext) {
            raw = (try? NSAttributedString(url: url, options: [:], documentAttributes: nil))?.string
        } else if binaryTypes.contains(ext) {
            return .failure(.binary)
        } else {
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return .failure(.notFound) }
            if data.prefix(4_096).contains(0) { return .failure(.binary) }
            raw = String(data: data.prefix(maxChars * 4), encoding: .utf8) ?? String(decoding: data.prefix(maxChars * 4), as: UTF8.self)
        }
        let text = (raw ?? "").replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: #"[ \t]+\n"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .failure(.empty) }
        let truncated = text.count > maxChars
        return .success(Text(text: truncated ? String(text.prefix(maxChars)) : text, truncated: truncated, pages: pages))
    }
}
