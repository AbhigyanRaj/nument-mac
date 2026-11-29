import AppKit
import Foundation
import OSLog
import OmiFoundation
import OmiStore

/// "Report a problem" (menu, panel, or saying "that was wrong"): saves what just happened into a folder on the
/// Desktop so it can be shared during testing. Contains the recent conversation, timings and Omi's own logs;
/// never API keys or Keychain contents.
@MainActor
enum ProblemReporter {
    static var folder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop/Omi reports", isDirectory: true)
    }

    @discardableResult
    static func save(note: String?, database: OmiDatabase?, settings: SettingsSnapshot, status: [String]) async -> URL? {
        let stamp = { () -> String in let f = DateFormatter(); f.dateFormat = "d MMM HH.mm.ss"; return f.string(from: Date()) }()
        let dir = folder.appendingPathComponent(stamp, isDirectory: true)
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) } catch { return nil }

        var md = "# Omi problem report, \(stamp)\n\n"
        if let note, !note.isEmpty { md += "**What happened (owner):** \(note)\n\n" }
        let info = Bundle.main.infoDictionary
        md += "- Omi \(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?")), "
        md += "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)\n"
        md += "- Memory in use: \(Self.footprintMB()) MB\n"
        for line in status { md += "- \(line)\n" }
        md += "- Settings: reply=\(settings.replyStyle.rawValue) wake(hey=\(settings.wakeHeyEnabled), plain=\(settings.wakePlainEnabled), "
        md += "sens=\(settings.wakeHeySensitivity)) voiceID=\(settings.voiceIDEnabled) followUp=\(settings.followUpSeconds)s "
        md += "voice=\(settings.ttsVoiceEnglish.isEmpty ? "auto" : settings.ttsVoiceEnglish) speed=\(settings.voiceRate) dictation=\(settings.effectiveDictationLevel.rawValue)/\(settings.dictationTone.rawValue)\n\n"

        if let db = database {
            let tasks = (try? await TaskRepository(db).recent(limit: 12)) ?? []
            let tf = DateFormatter(); tf.dateFormat = "HH:mm:ss"
            md += "## Recent requests\n\n| Time | Request | Status | ms | ₹ |\n|---|---|---|---|---|\n"
            for t in tasks {
                md += "| \(tf.string(from: t.startedAt)) | \(t.title.replacingOccurrences(of: "|", with: "/").prefix(80)) | \(t.status.rawValue) | \(t.totalMs.map(String.init) ?? "-") | \(String(format: "%.3f", t.costINR)) |\n"
            }
            let sessions = (try? await SessionRepository(db).recent(limit: 1)) ?? []
            if let s = sessions.first {
                let turns = (try? await TurnRepository(db).turns(sessionID: s.id)) ?? []
                md += "\n## Last conversation\n\n"
                for turn in turns.suffix(16) { md += "- **\(turn.role.rawValue)**: \(turn.text ?? "")\n" }
            }
            let calls = (try? await LLMCallRepository(db).recent(limit: 12)) ?? []
            md += "\n## AI calls\n\n| Job | Model | First token ms | Total ms | In/cached/out tokens | Status |\n|---|---|---|---|---|---|\n"
            for c in calls {
                md += "| \(c.job) | \(c.model) | \(c.ttftMs.map(String.init) ?? "-") | \(c.totalMs.map(String.init) ?? "-") | "
                md += "\(c.inputTokens ?? 0)/\(c.cachedTokens ?? 0)/\(c.outputTokens ?? 0) | \(c.status) |\n"
            }
        }
        try? md.write(to: dir.appendingPathComponent("report.md"), atomically: true, encoding: .utf8)
        try? Self.recentLogs().write(to: dir.appendingPathComponent("logs.txt"), atomically: true, encoding: .utf8)
        NSWorkspace.shared.activateFileViewerSelecting([dir.appendingPathComponent("report.md")])
        return dir
    }

    /// Omi's own log lines since launch (this process only).
    static func recentLogs(limit: Int = 3_000) -> String {
        guard let store = try? OSLogStore(scope: .currentProcessIdentifier) else { return "(logs unavailable)" }
        let since = store.position(timeIntervalSinceLatestBoot: max(0, ProcessInfo.processInfo.systemUptime - 6 * 3600))
        let entries = (try? store.getEntries(at: since).compactMap { $0 as? OSLogEntryLog }
            .filter { $0.subsystem == Log.subsystem }) ?? []
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"
        return entries.suffix(limit).map { "\(f.string(from: $0.date)) [\($0.category)] \($0.composedMessage)" }.joined(separator: "\n")
    }

    static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : -1
    }

    /// Spoken triggers: "that was wrong", "report a problem", "galat tha".
    static func isReportPhrase(_ said: String) -> Bool {
        let t = said.lowercased()
        return ["that was wrong", "that's wrong", "thats wrong", "report a problem", "report problem", "report this", "galat tha", "ye galat hai", "yeh galat hai", "that's not right", "that is wrong"]
            .contains { t.contains($0) }
    }
}
