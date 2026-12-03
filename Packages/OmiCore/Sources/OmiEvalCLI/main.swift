import Foundation
import OmiEvalKit
import OmiFoundation

// omi-eval: runs Evals/cases/*.yaml through the real AgentRuntime and the real gateway LLM in a dry-run world
// (implementation.md Step 30). Nothing a case does reaches the Mac, the network (beyond the LLM) or another person.

let usage = """
    usage: omi-eval [--filter a,b,domain:x] [--concurrency 4] [--failed] [--verbose] [--list] [--report] [--repo PATH] [--out DIR]
      --filter       case ids (substring), domain:<name> or file:<name>, comma-separated
      --failed       only the cases that failed in the latest full run
      --report       print the latest full run's summary (with the diff vs the run before it) and exit
      --mode real    run as the shipped app: captured context + "What's open" only, Labs hidden, speculative turns
      --suite hard   Evals/hard: long background jobs (real workers), long conversations, messy speech (results in build/evals/hard)
    """

let args = Array(CommandLine.arguments.dropFirst())
func value(_ flag: String) -> String? {
    guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
    return args[i + 1]
}
if args.contains("--help") || args.contains("-h") {
    print(usage)
    exit(0)
}

func findRepo(_ start: URL) -> URL? {
    var dir = start
    for _ in 0..<10 {
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent("App/Resources/Prompts/system.md").path) { return dir }
        dir.deleteLastPathComponent()
    }
    return nil
}

guard let repo = value("--repo").map({ URL(fileURLWithPath: $0).standardizedFileURL })
    ?? findRepo(URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
else {
    FileHandle.standardError.write(Data("Can't find the repo root (App/Resources). Pass --repo.\n".utf8))
    exit(2)
}
let suite = value("--suite").flatMap { $0 == "main" ? nil : $0 }
let outDir = value("--out").map { URL(fileURLWithPath: $0) }
    ?? repo.appendingPathComponent(suite.map { "build/evals/\($0)" } ?? "build/evals")
let verbose = args.contains("--verbose")
let mode = value("--mode").flatMap(EvalMode.init(rawValue:)) ?? .classic
let modeTag = mode == .real ? "real" : nil

func loadRun(_ url: URL) -> EvalRun? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return try? JSONDecoder().decode(EvalRun.self, from: data)
}

if args.contains("--report") {
    let files = ((try? FileManager.default.contentsOfDirectory(at: outDir, includingPropertiesForKeys: nil)) ?? [])
        .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    let full = files.compactMap(loadRun).filter { $0.filter == nil && $0.mode == modeTag }
    guard let latest = full.first else {
        print("No full runs in \(outDir.path).")
        exit(1)
    }
    print(latest.summary(previous: full.dropFirst().first, verbose: verbose))
    exit(latest.gatesMet ? 0 : 1)
}

var cases: [EvalCase]
do {
    cases = try CaseLoader.load(directory: repo.appendingPathComponent(suite.map { "Evals/\($0)" } ?? "Evals/cases"))
} catch {
    FileHandle.standardError.write(Data("Couldn't load cases: \(error)\n".utf8))
    exit(2)
}

var filterLabel: String?
if let raw = value("--filter") {
    let terms = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
    cases = cases.filter { c in
        terms.contains { t in
            if t.hasPrefix("domain:") { return c.domain.lowercased() == t.dropFirst(7) }
            if t.hasPrefix("file:") { return c.file.lowercased().hasPrefix(String(t.dropFirst(5))) }
            return c.id.lowercased().contains(t)
        }
    }
    filterLabel = raw
}
if args.contains("--failed") {
    guard let latest = ReportStore.latest(in: outDir, mode: mode) else {
        print("No previous full run.")
        exit(1)
    }
    let failed = Set(latest.cases.filter { !$0.passed }.map(\.id))
    cases = cases.filter { failed.contains($0.id) }
    filterLabel = "failed of \(latest.startedAt)"
}

if args.contains("--list") {
    for c in cases { print("\(c.domain.padding(toLength: 12, withPad: " ", startingAt: 0)) \(c.id)  \"\(c.turns.last?.say ?? "")\"") }
    print("\(cases.count) cases")
    exit(0)
}
guard !cases.isEmpty else {
    print("No cases match.")
    exit(1)
}

let env: EvalEnvironment
do {
    env = try EvalEnvironment.load(repoRoot: repo)
} catch {
    FileHandle.standardError.write(Data("Setup failed: \(error)\n".utf8))
    exit(2)
}

func currentCommit() -> String? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    p.arguments = ["-C", repo.path, "rev-parse", "--short", "HEAD"]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return nil }
    p.waitUntilExit()
    let s = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return s.isEmpty ? nil : s
}

let concurrency = value("--concurrency").flatMap(Int.init) ?? 4
let started = Date()
let stamp = ReportStore.timestamp(started)
print("Running \(cases.count) cases (concurrency \(concurrency))...")
let plan = value("--plan").flatMap(Entitlements.Plan.init(rawValue:)) ?? .admin
let runner = EvalRunner(env: env, mode: mode, plan: plan)
let results = await runner.run(cases, concurrency: concurrency) { r, done, total in
    let mark = r.passed ? "ok  " : (r.infraError != nil ? "ERR " : "FAIL")
    var line = "[\(done)/\(total)] \(mark) \(r.domain)/\(r.id)  \(r.ms) ms  ₹" + String(format: "%.3f", r.costINR)
    if !r.passed, let first = r.failures.first { line += "\n      " + env.redact(first) }
    print(line)
}
let run = EvalRun(
    startedAt: started, gitCommit: currentCommit(), filter: filterLabel, duration: Date().timeIntervalSince(started), cases: results,
    mode: mode, suite: suite)
let previous = filterLabel == nil ? ReportStore.latest(in: outDir, excluding: stamp, mode: mode) : nil
let summary = run.summary(previous: previous, verbose: verbose)
print("")
print(env.redact(summary))
do {
    let url = try ReportStore.write(run, summary: summary, to: outDir, stamp: stamp, redact: env.redact)
    print("\nSaved \(url.path) (+ .txt)")
} catch {
    FileHandle.standardError.write(Data("Couldn't write results: \(error)\n".utf8))
}
exit(run.gatesMet ? 0 : 1)
