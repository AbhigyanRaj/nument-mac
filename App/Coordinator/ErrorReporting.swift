import AppKit
import Foundation
import OmiAgent
import OmiFoundation
import OmiMemory
import OmiPrivacy
import OmiStore

/// Opt-in error reports (Settings → Privacy, onboarding): every 10 minutes, while the owner has opted in, failed,
/// hung or interrupted tasks become masked JSON reports in Application Support/Omi/error-reports. Nothing is ever
/// uploaded by this build; "Export error reports…" zips the queue to the Desktop so the owner can send it by hand.
@MainActor
final class ErrorReporting {
    private let database: OmiDatabase
    private let memory: MemoryStore
    private let settings: () -> SettingsSnapshot
    private var timer: Timer?
    let queue = ErrorReportQueue()

    init(database: OmiDatabase, memory: MemoryStore, settings: @escaping () -> SettingsSnapshot) {
        self.database = database
        self.memory = memory
        self.settings = settings
    }

    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "dev") (\(info?["CFBundleVersion"] as? String ?? "0"))"
    }

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) { [weak self] in self?.tick() }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func tick() {
        let s = settings()
        let queue = self.queue
        guard s.privacyErrorReports else {
            queue.resetWatermark()
            Task.detached(priority: .utility) { queue.prune() }
            return
        }
        let memory = self.memory
        let owner = s.ownerName.split(separator: " ").first.map(String.init)
        let collector = ErrorReportCollector(
            database: database, queue: queue, appVersion: Self.appVersion,
            masker: {
                let people = (try? await memory.knownPeople()) ?? []
                return Masker(entities: people, options: MaskerOptions(ownerFirstName: owner, doNotMask: ["Omi"], useNameTagger: true))
            })
        let endpoint = s.privacyErrorReportsEndpoint
        Task.detached(priority: .utility) {
            await collector.collect()
            // Uploading is decided at release; this build never sends anything, even with an address set.
            if !queue.uploadCandidates(endpoint: endpoint).isEmpty { Log.event(.app, "error_reports_upload_not_in_this_build") }
        }
    }

    /// Zips the queued reports to the Desktop and shows the zip in Finder. nil when there are none.
    func export() async -> URL? {
        let files = queue.files()
        guard !files.isEmpty else { return nil }
        let stamp = { () -> String in let f = DateFormatter(); f.dateFormat = "d MMM HH.mm"; return f.string(from: Date()) }()
        let desktop = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)
        let dest = desktop.appendingPathComponent("Omi error reports \(stamp).zip")
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("omi-error-reports-\(UUID().uuidString)", isDirectory: true)
        let folder = staging.appendingPathComponent("Omi error reports", isDirectory: true)
        let ok: Bool = await Task.detached(priority: .userInitiated) {
            defer { try? FileManager.default.removeItem(at: staging) }
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                for f in files { try FileManager.default.copyItem(at: f, to: folder.appendingPathComponent(f.lastPathComponent)) }
                try? FileManager.default.removeItem(at: dest)
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                p.arguments = ["-c", "-k", "--keepParent", folder.path, dest.path]
                try p.run()
                p.waitUntilExit()
                return p.terminationStatus == 0
            } catch {
                return false
            }
        }.value
        guard ok else { return nil }
        NSWorkspace.shared.activateFileViewerSelecting([dest])
        return dest
    }
}
