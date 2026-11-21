import AppKit
import CryptoKit
import Foundation
import OmiFoundation
import OmiLLM
import OmiMCP
import OmiMemory
import OmiSecrets
import OmiStore
import OmiTools
import OmiUI

/// Long-lived services created at launch (implementation.md Step 3.6). The agent runtime plugs in here (Step 13).
@MainActor
final class AppEnvironment {
    let paths = AppPaths.standard
    let secrets: any SecretStore = AppEnvironment.sharedSecrets
    /// One vault for the whole app (one Keychain item, one prompt per update at most).
    /// `OMI_DEV_SECRETS=1` (debug runs): in-memory secrets seeded from `.env.local`, no Keychain prompts, no backups.
    nonisolated static let devSecrets = ProcessInfo.processInfo.environment["OMI_DEV_SECRETS"] == "1"
    static let sharedSecrets: any SecretStore = devSecrets ? InMemorySecretStore() : ProviderKeyFallbackStore(primary: VaultSecretStore())
    let database: OmiDatabase
    let memory: MemoryStore
    /// Fact and episode vectors (on-device embedder); nil when this Mac has no embedding model.
    let memoryIndexer: MemoryIndexer?
    let launchedAt = Date()
    let timeline: TimelineStore
    let recorder: ActivityRecorder
    lazy var google = GoogleAccounts(secrets: secrets)
    /// MCP connectors (Settings → Connectors); the agent loads their tools per turn.
    lazy var connectors = Connectors.makeManager(secrets: secrets, root: paths.root)
    private(set) var startupNotice: String?
    /// The launch health check (integrity, stuck rows, backlog, counts); counts refreshed when the menu opens.
    private(set) var health: DatabaseHealthReport?
    private var timers: [Timer] = []

    init() throws {
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        let key = Self.backupKey(secrets)
        let backupFolder = BackupManager.defaultFolder()
        let opened = try OmiDatabase.openRecovering(at: paths.database, restoreBackup: { dest in
            let manager = (try? FileManager.default.contentsOfDirectory(at: backupFolder, includingPropertiesForKeys: nil)) ?? []
            guard let newest = manager.filter({ $0.pathExtension == "omibak" }).sorted(by: { $0.lastPathComponent > $1.lastPathComponent }).first,
                  let key else { return false }
            try BackupManager.restore(newest, key: key, to: dest)
            return true
        })
        database = opened.database
        startupNotice = opened.outcome.notice?.userMessage
        memory = MemoryStore(database)
        let store = memory
        memoryIndexer = AppleEmbedder.make().map { MemoryIndexer(store: store, embedder: $0) }
        timeline = TimelineStore(database)
        recorder = ActivityRecorder(store: timeline)
    }

    func start(settings: SettingsSnapshot) {
        recorder.timelineEnabled = settings.timelineEnabled
        recorder.clipboardEnabled = settings.clipboardEnabled
        recorder.start()
        // Health check + crash recovery: integrity, tasks/steps a previous launch left running become "interrupted",
        // open sessions are ended, extraction backlog counted. One log line (Step 3.11).
        let launchedAt = self.launchedAt
        Task.detached(priority: .userInitiated) { [database, weak self] in
            let report = await DatabaseHealth(database).run(launchedAt: launchedAt)
            await MainActor.run { self?.health = report }
        }
        // Embed existing memories that have no vector yet, after launch has settled.
        if let indexer = memoryIndexer {
            Task.detached(priority: .utility) {
                try? await Task.sleep(for: .seconds(45))
                await indexer.start()
            }
        }
        // Daily maintenance: retention + encrypted backup (first run 2 min after launch, then every 6 h; backup once a day).
        let tick = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.maintenance() } }
        timers.append(tick)
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self] in self?.maintenance() }
    }

    /// Re-counts facts and the extraction backlog for the Status menu (shows on the next open).
    func refreshHealth() {
        guard let current = health else { return }
        Task.detached(priority: .utility) { [database, weak self] in
            let report = await DatabaseHealth(database).refreshCounts(current)
            await MainActor.run { self?.health = report }
        }
    }

    func stop() {
        timers.forEach { $0.invalidate() }
        recorder.stop()
    }

    func maintenance() {
        let db = database, mem = memory
        let key = Self.backupKey(secrets)
        Task.detached(priority: .utility) {
            _ = try? await RetentionJob(db).run()
            _ = try? await mem.expireLoops()
            guard let key, !AppEnvironment.devSecrets else { return }
            let manager = BackupManager(database: db, folder: BackupManager.defaultFolder())
            let today = "omi-\(DayKey.string(for: Date())).omibak"
            if !manager.backups().contains(where: { $0.lastPathComponent == today }) {
                do { _ = try manager.backup(key: key) } catch { Log.store.error("backup failed") }
            }
        }
    }

    /// Backup key lives in the Keychain; created on first use. The 24-word phrase lets a new Mac restore.
    static func backupKey(_ secrets: any SecretStore) -> SymmetricKey? {
        if let b64 = try? secrets.get("backup.key"), let data = Data(base64Encoded: b64) { return SymmetricKey(data: data) }
        let key = SymmetricKey(size: .bits256)
        let b64 = key.withUnsafeBytes { Data($0).base64EncodedString() }
        return (try? secrets.set("backup.key", b64)) != nil ? key : nil
    }

    func recoveryPhrase() -> [String] { Self.backupKey(secrets).map(RecoveryPhrase.encode) ?? [] }

    // MARK: Settings data

    /// Settings → Providers saved a provider: the app rebuilds its AI clients.
    var onProvidersChanged: @MainActor () -> Void = {}

    func refreshSettingsExtras(_ x: SettingsExtras) async {
        x.googleClientReady = google.config != nil
        x.googleAccounts = google.accounts.enumerated().map { i, email in
            ConnectionRow(id: email, title: email, detail: i == 0 ? "Used for Gmail and Calendar" : "", status: "Connected", ok: true)
        }
        x.onSaveGoogleClient = { [weak self, weak x] id, secret in
            self?.google.saveClient(id: id, secret: secret)
            x?.googleClientID = ""; x?.googleClientSecret = ""
            if let x { Task { await self?.refreshSettingsExtras(x) } }
        }
        x.onConnectGoogle = { [weak self, weak x] in
            guard let self, let x else { return }
            x.googleStatus = "Finish signing in in your browser…"
            Task {
                do {
                    let email = try await self.google.connect()
                    x.googleStatus = "Connected \(email)."
                } catch {
                    x.googleStatus = "Sign-in didn't finish. Try again."
                }
                await self.refreshSettingsExtras(x)
            }
        }
        x.onDisconnectGoogle = { [weak self, weak x] email in
            self?.google.disconnect(email)
            if let x { Task { await self?.refreshSettingsExtras(x) } }
        }
        await Connectors.refresh(x, manager: connectors)
        let facts = (try? await memory.allActiveFacts(limit: 1_000)) ?? []
        let df = DateFormatter(); df.dateFormat = "d MMM"
        x.facts = facts.map { f in
            MemoryFactRow(id: f.id, category: Self.category(f), text: f.text,
                          source: (f.isOwnerSaved ? "You asked me to remember, " : "Learned ") + df.string(from: f.createdAt),
                          pinned: f.pinned, tentative: f.tentative)
        }
        let loops = (try? await memory.openLoops()) ?? []
        x.openLoops = loops.map { l in l.dueAt.map { "\(l.text), due \(df.string(from: $0))" } ?? l.text }
        x.loops = loops.map { l in
            MemoryLoopRow(id: l.id, text: l.text, detail: l.dueAt.map { "Due \(df.string(from: $0))" } ?? (l.ownerSide == "me" ? "You promised" : "Waiting on them"))
        }
        x.nicknames = ((try? await memory.aliases(limit: 100)) ?? []).filter { $0.phrase != $0.display.lowercased() }.map { ($0.phrase, $0.display) }
        let tasks = (try? await TaskRepository(database).recent(limit: 50)) ?? []
        let tf = DateFormatter(); tf.dateFormat = "d MMM, h:mm a"
        x.history = tasks.map { t in
            HistoryRow(id: t.id, title: t.title, when: tf.string(from: t.startedAt),
                       duration: t.totalMs.map { $0 >= 1000 ? String(format: "%.1f s", Double($0) / 1000) : "\($0) ms" } ?? "-",
                       status: t.status.rawValue.capitalized, ok: t.status == .done, cost: t.costINR > 0 ? String(format: "₹%.2f", t.costINR) : nil)
        }
        x.onForget = { [weak self, weak x] id in
            Task { try? await self?.memory.forget(id); if let x { await self?.refreshSettingsExtras(x) } }
        }
        x.onPin = { [weak self, weak x] id, pin in
            Task { try? await self?.memory.setPinned(id, pin); if let x { await self?.refreshSettingsExtras(x) } }
        }
        x.onEditFact = { [weak self, weak x] id, text in
            Task {
                try? await self?.memory.editText(id, text)
                self?.memoryIndexer?.noteWrite()
                if let x { await self?.refreshSettingsExtras(x) }
            }
        }
        x.onCloseLoop = { [weak self, weak x] id in
            Task { try? await self?.memory.closeLoop(id); if let x { await self?.refreshSettingsExtras(x) } }
        }
    }

    /// Memory page groups: people, projects, preferences, about you, plans; facts about a person go under People.
    static func category(_ f: Fact) -> String {
        if f.subject?.hasPrefix("person:") == true || f.subject?.hasPrefix("contact:") == true { return "People" }
        switch f.type {
        case .profile: return "About you"
        case .relationship, .personInfo: return "People"
        case .project: return "Projects"
        case .preference, .opinion, .skillHint: return "Preferences"
        case .routine, .plan: return "Plans and routines"
        case .other: return f.isOwnerSaved ? "Noted" : "Other"
        }
    }
}

/// Provider keys fall back to a private config file when the Keychain can't be read (a self-signed app's Keychain
/// access is tied to one exact build, and macOS doesn't always ask again after an update).
/// File (created by the owner, mode 0600): ~/Library/Application Support/Omi/.env.local with OMI_GATEWAY_KEY=…
final class ProviderKeyFallbackStore: SecretStore, @unchecked Sendable {
    private let primary: any SecretStore
    init(primary: any SecretStore) { self.primary = primary }

    static var file: URL { AppPaths.standard.root.appendingPathComponent(".env.local") }

    func get(_ key: String) throws -> String? {
        if let v = try? primary.get(key), !v.isEmpty { return v }
        guard key.hasPrefix("provider."), key.hasSuffix(".apiKey"),
              let env = try? DotEnv.load(Self.file), let k = env["OMI_GATEWAY_KEY"], !k.isEmpty else {
            return try primary.get(key)
        }
        return k
    }
    func set(_ key: String, _ value: String) throws { try primary.set(key, value) }
    func delete(_ key: String) throws { try primary.delete(key) }
}
