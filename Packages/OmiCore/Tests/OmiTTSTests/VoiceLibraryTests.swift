import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import OmiTTS

// MARK: - Catalog

@Suite struct VoiceCatalogTests {
    @Test func idsAndVoicesAreConsistent() {
        let packs = VoiceCatalog.packs
        #expect(Set(packs.map(\.id)).count == packs.count)
        #expect(Set(packs.map(\.engine)).count == packs.count, "one pack per engine")
        let voiceIDs = packs.flatMap(\.voices).map(\.id)
        #expect(Set(voiceIDs).count == voiceIDs.count)
        for p in packs {
            #expect(!p.voices.isEmpty)
            for v in p.voices { #expect(VoiceEngineKind.of(v.id) == p.engine, "\(v.id) prefix") }
        }
        #expect(VoiceCatalog.rankedVoices.map(\.voice.name) == ["Heart", "Alba", "Juniper", "Bella", "F1", "M1"])
    }

    @Test func filesArePinnedChecksummedAndSafe() {
        for p in VoiceCatalog.packs {
            switch p.availability {
            case .download: #expect(!p.files.isEmpty, "\(p.id) has files")
            case .builtIn, .comingSoon: #expect(p.files.isEmpty)
            }
            #expect(Set(p.files.map(\.path)).count == p.files.count, "\(p.id) duplicate paths")
            for f in p.files {
                #expect(f.isSafePath, "\(f.path)")
                #expect(f.size > 0)
                #expect(f.sha256.count == 64 && f.sha256.allSatisfy(\.isHexDigit) && f.sha256 == f.sha256.lowercased())
                #expect(f.url.scheme == "https" && f.url.host == "huggingface.co", "\(f.url)")
                // Pinned to a 40-hex commit, never a branch.
                let parts = f.url.path.split(separator: "/")
                let rev = parts.firstIndex(of: "resolve").map { parts[$0 + 1] } ?? ""
                #expect(rev.count == 40 && rev.allSatisfy(\.isHexDigit), "\(f.url) not pinned")
            }
        }
        // Sizes in the expected range (guards against a broken regeneration).
        #expect((80_000_000...130_000_000).contains(VoiceCatalog.kokoro.size))
        #expect((300_000_000...420_000_000).contains(VoiceCatalog.pocket.size))
        #expect((120_000_000...200_000_000).contains(VoiceCatalog.supertonic.size))
    }

    @Test func licencesAndAttribution() {
        #expect(VoiceCatalog.kokoro.licence == "Apache-2.0")
        #expect(VoiceCatalog.pocket.licence == "CC-BY-4.0")
        #expect(VoiceCatalog.pocket.attribution?.contains("Kyutai") == true)
        #expect(VoiceCatalog.supertonic.licence == "OpenRAIL-M")
    }

    @Test func uiTextHasNoEmDashes() {
        for p in VoiceCatalog.packs {
            var texts = [p.name, p.attribution ?? ""]
            for v in p.voices { texts += [v.name, v.badge ?? "", v.pros, v.cons] }
            if case .comingSoon(let why) = p.availability { texts.append(why) }
            for t in texts { #expect(!t.contains("\u{2014}") && !t.contains("\u{2013}"), "\(t)") }
        }
    }

    @Test func pathSafety() {
        func f(_ p: String) -> VoicePackFile { VoicePackFile(path: p, url: URL(string: "https://x.y/z")!, size: 1, sha256: "") }
        #expect(f("a/b.bin").isSafePath)
        #expect(!f("../a").isSafePath)
        #expect(!f("a/../../b").isSafePath)
        #expect(!f("/etc/passwd").isSafePath)
        #expect(!f("a//b").isSafePath)
        #expect(!f("").isSafePath)
    }

    @Test func temperatureMapping() {
        #expect(VoiceOptions.temperature(expressiveness: nil, base: 0.3) == nil)
        #expect(abs(VoiceOptions.temperature(expressiveness: 0.5, base: 0.3)! - 0.3) < 1e-6)
        #expect(VoiceOptions.temperature(expressiveness: 0, base: 0.3)! < 0.3)
        #expect(VoiceOptions.temperature(expressiveness: 1, base: 0.3)! > 0.3)
        #expect(VoiceOptions.temperature(expressiveness: 7, base: 0.3) == VoiceOptions.temperature(expressiveness: 1, base: 0.3))
    }

    @Test func sentenceSplitting() {
        #expect(SentenceSplitter.split("Okay. Your meeting with Dr. Rao starts at four. Want me to open it?")
            == ["Okay. Your meeting with Dr. Rao starts at four.", "Want me to open it?"])
        #expect(SentenceSplitter.split("Hmm, let me check") == ["Hmm, let me check"])
        #expect(SentenceSplitter.split("") == [])
    }
}

// MARK: - Downloader (file:// fixtures)

/// A temp models folder plus a "server" folder of fixture files.
struct LibraryFixture {
    let dir: URL
    var models: URL { dir.appendingPathComponent("models") }
    var server: URL { dir.appendingPathComponent("server") }

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("omi-voicelib-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("server"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("models"), withIntermediateDirectories: true)
    }

    /// Writes a fixture file and returns its catalog entry.
    func file(_ path: String, bytes: Int, seed: UInt8 = 7, sha: String? = nil) throws -> VoicePackFile {
        var data = Data(count: bytes)
        for i in 0..<bytes { data[i] = UInt8(truncatingIfNeeded: i &* 31 &+ Int(seed)) }
        let url = server.appendingPathComponent(path.replacingOccurrences(of: "/", with: "_"))
        try data.write(to: url)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return VoicePackFile(path: path, url: url, size: Int64(bytes), sha256: sha ?? digest)
    }

    func pack(_ files: [VoicePackFile], id: String = "test-pack") -> VoicePack {
        VoicePack(id: id, name: "Test", engine: .kokoro,
                  voices: [LibraryVoice(id: "kokoro:af_heart", name: "Heart", gender: .female, badge: nil, pros: "", cons: "")],
                  files: files, licence: "MIT", licenceURL: URL(string: "https://example.com")!, availability: .download)
    }

    func cleanup() { try? FileManager.default.removeItem(at: dir) }
}

/// Reads like `DefaultVoiceTransport` (file://) but can fail after N calls and counts bytes served.
final class FlakyTransport: VoiceDownloadTransport, Sendable {
    let failAfter = Mutex<Int?>(nil)
    let calls = Mutex(0)
    let bytes = Mutex<Int64>(0)
    let ignoreRanges: Bool
    init(failAfter: Int? = nil, ignoreRanges: Bool = false) {
        self.failAfter.withLock { $0 = failAfter }
        self.ignoreRanges = ignoreRanges
    }

    func fetch(_ url: URL, range: Range<Int64>) async throws -> (data: Data, startOffset: Int64) {
        let n = calls.withLock { $0 += 1; return $0 }
        if let limit = failAfter.withLock({ $0 }), n > limit { throw URLError(.networkConnectionLost) }
        if ignoreRanges {
            let all = try Data(contentsOf: url)
            bytes.withLock { $0 += Int64(all.count) }
            return (all, 0)
        }
        let r = try await DefaultVoiceTransport().fetch(url, range: range)
        bytes.withLock { $0 += Int64(r.data.count) }
        return r
    }
}

@Suite struct VoiceLibraryDownloadTests {
    @Test func installsVerifiesAndDeletes() async throws {
        let fx = try LibraryFixture()
        defer { fx.cleanup() }
        let files = [try fx.file("a/model.bin", bytes: 300_000), try fx.file("vocab.json", bytes: 1_000, seed: 3)]
        let pack = fx.pack(files)
        let lib = VoiceLibrary(root: fx.models, packs: [pack], chunkSize: 64 * 1024)
        #expect(lib.status(pack.id) == .notDownloaded)

        try await lib.install(pack.id)
        #expect(lib.status(pack.id) == .ready)
        let dir = lib.directory(for: pack.id)
        #expect(try Data(contentsOf: dir.appendingPathComponent("a/model.bin")).count == 300_000)
        #expect(!FileManager.default.fileExists(atPath: lib.stagingDirectory(for: pack.id).path))
        // A fresh library (next launch) sees it as ready from the receipt.
        #expect(VoiceLibrary(root: fx.models, packs: [pack]).status(pack.id) == .ready)

        try await lib.delete(pack.id)
        #expect(lib.status(pack.id) == .notDownloaded)
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    @Test func resumesAfterAnInterruptedDownload() async throws {
        let fx = try LibraryFixture()
        defer { fx.cleanup() }
        let file = try fx.file("big.bin", bytes: 1_000_000)
        let pack = fx.pack([file])
        let chunk: Int64 = 100_000
        let flaky = FlakyTransport(failAfter: 4)
        let lib = VoiceLibrary(root: fx.models, packs: [pack], transport: flaky, chunkSize: chunk)
        await #expect(throws: (any Error).self) { try await lib.install(pack.id) }
        let part = lib.stagingDirectory(for: pack.id).appendingPathComponent("big.bin.part")
        #expect(VoiceLibrary.fileSize(part) == 4 * chunk, "4 chunks kept")

        flaky.failAfter.withLock { $0 = nil }
        try await lib.install(pack.id)
        #expect(lib.status(pack.id) == .ready)
        // Only the missing 600 kB were fetched again.
        #expect(flaky.bytes.withLock { $0 } == 1_000_000)
    }

    @Test func serverThatIgnoresRangesStillInstalls() async throws {
        let fx = try LibraryFixture()
        defer { fx.cleanup() }
        let pack = fx.pack([try fx.file("x.bin", bytes: 250_000)])
        let lib = VoiceLibrary(root: fx.models, packs: [pack], transport: FlakyTransport(ignoreRanges: true), chunkSize: 64_000)
        try await lib.install(pack.id)
        #expect(lib.status(pack.id) == .ready)
    }

    @Test func checksumMismatchIsRejectedAndNothingInstalls() async throws {
        let fx = try LibraryFixture()
        defer { fx.cleanup() }
        let bad = try fx.file("w.bin", bytes: 50_000, sha: String(repeating: "0", count: 64))
        let pack = fx.pack([bad])
        let lib = VoiceLibrary(root: fx.models, packs: [pack], chunkSize: 16_000)
        await #expect(throws: VoiceLibraryError.checksumMismatch("w.bin")) { try await lib.install(pack.id) }
        #expect(!FileManager.default.fileExists(atPath: lib.directory(for: pack.id).path))
        #expect(!FileManager.default.fileExists(atPath: lib.stagingDirectory(for: pack.id).appendingPathComponent("w.bin.part").path),
                "damaged partial is deleted")

        // Background download path reports a plain failure message.
        let events = lib.events()
        lib.download(pack.id)
        for await e in events where e.pack == pack.id {
            if case .failed(let message) = e.status {
                #expect(message == "Download was damaged. Try again.")
                break
            }
        }
    }

    @Test func oversizedResponseIsRejected() async throws {
        let fx = try LibraryFixture()
        defer { fx.cleanup() }
        // Catalog says 1,000 bytes but the server file is bigger and the server ignores ranges.
        var f = try fx.file("y.bin", bytes: 5_000)
        f = VoicePackFile(path: f.path, url: f.url, size: 1_000, sha256: f.sha256)
        let lib = VoiceLibrary(root: fx.models, packs: [fx.pack([f])], transport: FlakyTransport(ignoreRanges: true))
        await #expect(throws: VoiceLibraryError.sizeMismatch("y.bin")) { try await lib.install("test-pack") }
    }

    @Test func unsafePathsNeverWrite() async throws {
        let fx = try LibraryFixture()
        defer { fx.cleanup() }
        let ok = try fx.file("ok.bin", bytes: 10)
        let evil = VoicePackFile(path: "../escape.bin", url: ok.url, size: ok.size, sha256: ok.sha256)
        let lib = VoiceLibrary(root: fx.models, packs: [fx.pack([ok, evil])])
        await #expect(throws: VoiceLibraryError.unsafePath("../escape.bin")) { try await lib.install("test-pack") }
        #expect(!FileManager.default.fileExists(atPath: fx.models.appendingPathComponent(".staging/escape.bin").path))
    }

    @Test func catalogChangeMeansNotDownloaded() async throws {
        let fx = try LibraryFixture()
        defer { fx.cleanup() }
        let v1 = fx.pack([try fx.file("m.bin", bytes: 1_000)])
        try await VoiceLibrary(root: fx.models, packs: [v1]).install(v1.id)
        let v2 = fx.pack([try fx.file("m.bin", bytes: 1_200, seed: 9)])
        #expect(VoiceLibrary(root: fx.models, packs: [v2]).status(v2.id) == .notDownloaded)
        // Reinstalling replaces the old folder atomically.
        let lib = VoiceLibrary(root: fx.models, packs: [v2])
        try await lib.install(v2.id)
        #expect(VoiceLibrary.fileSize(lib.directory(for: v2.id).appendingPathComponent("m.bin")) == 1_200)
    }

    @Test func crashMarkerPausesThePackUntilRetry() async throws {
        let fx = try LibraryFixture()
        defer { fx.cleanup() }
        let pack = fx.pack([try fx.file("m.bin", bytes: 100)])
        let lib = VoiceLibrary(root: fx.models, packs: [pack])
        try await lib.install(pack.id)
        lib.beginSynthesis(pack.id)
        // Simulated crash: the marker is still there at the next launch.
        let relaunch = VoiceLibrary(root: fx.models, packs: [pack])
        guard case .failed = relaunch.status(pack.id) else { Issue.record("expected paused pack"); return }
        #expect(!relaunch.isReady(pack.id))
        relaunch.retry(pack.id)
        #expect(relaunch.status(pack.id) == .ready)
        lib.endSynthesis(pack.id)
    }

    @Test func removalHandlersRunBeforeDelete() async throws {
        let fx = try LibraryFixture()
        defer { fx.cleanup() }
        let pack = fx.pack([try fx.file("m.bin", bytes: 100)])
        let lib = VoiceLibrary(root: fx.models, packs: [pack])
        try await lib.install(pack.id)
        let seen = Mutex<[String]>([])
        lib.onRemoval { id in seen.withLock { $0.append(id) } }
        try await lib.delete(pack.id)
        #expect(seen.withLock { $0 } == [pack.id])
    }
}
