import Foundation
import OmiFoundation
import Synchronization
import Testing
@testable import OmiASR

/// Records what the wrapper asks of the engine; scripted results per run.
final class FakeQwenLog: Sendable {
    struct State {
        var loads = 0
        var unloads = 0
        var requests: [QwenRunRequest] = []
        var sampleCounts: [Int] = []
        var results: [QwenRunResult] = []
        var failLoad = false
        var failRun = false
        var abortDuringRun = false
    }
    let state = Mutex(State())
    func with<T>(_ body: (inout State) -> T) -> T { state.withLock { body(&$0) } }
}

final class FakeQwenEngine: QwenEngine {
    let log: FakeQwenLog
    let abort: QwenAbortFlag
    init(log: FakeQwenLog, abort: QwenAbortFlag) {
        self.log = log
        self.abort = abort
    }

    struct Boom: Error {}

    func load() throws -> String {
        let ok = log.with { s -> Bool in
            if s.failLoad { return false }
            s.loads += 1
            return true
        }
        if !ok { throw Boom() }
        return "Fake"
    }

    func run(_ samples: [Float], _ request: QwenRunRequest) throws -> QwenRunResult {
        let (fail, abortNow, result) = log.with { s -> (Bool, Bool, QwenRunResult) in
            s.requests.append(request)
            s.sampleCounts.append(samples.count)
            let r = s.results.isEmpty ? QwenRunResult(text: "hello", detectedLanguage: "en") : s.results.removeFirst()
            return (s.failRun, s.abortDuringRun, r)
        }
        if fail { throw Boom() }
        if abortNow { abort.set(true) }  // what cancel() from another thread does mid-run
        return result
    }

    func unload() { log.with { $0.unloads += 1 } }
}

@Suite struct QwenGGUFTests {
    let log = FakeQwenLog()

    func make(_ config: QwenGGUF.Configuration = .init(modelURL: URL(filePath: "/dev/null"))) -> QwenGGUF {
        let log = self.log
        return QwenGGUF(configuration: config) { FakeQwenEngine(log: log, abort: $0) }
    }

    static let oneSecond = [Float](repeating: 0.01, count: 16_000)

    @Test func loadsLazilyOnceAndBuildsTranscript() async throws {
        log.with { $0.results = [QwenRunResult(text: "  माँ को WhatsApp पे बोलो \n", detectedLanguage: "hi")] }
        let asr = make()
        #expect(await asr.isLoaded == false)
        #expect(log.with { $0.loads } == 0)

        let t = try await asr.transcribe(Self.oneSecond + Self.oneSecond, hints: .none)
        #expect(t.text == "माँ को WhatsApp पे बोलो")
        #expect(t.romanized == "maa ko WhatsApp pe bolo")
        #expect(t.language == .hinglish)
        #expect(t.durationMs == 2_000)
        #expect(t.engine == QwenGGUF.defaultEngineName)

        _ = try await asr.transcribe(Self.oneSecond, hints: .none)
        #expect(log.with { $0.loads } == 1)
        let stats = await asr.stats
        #expect(stats.runs == 2 && stats.loads == 1 && stats.backend == "Fake")
    }

    @Test func unloadFreesAndNextCallReloads() async throws {
        let asr = make()
        try await asr.load()
        try await asr.load()  // idempotent
        await asr.unload()
        #expect(await asr.isLoaded == false)
        #expect(await asr.stats.backend == nil)
        _ = try await asr.transcribe(Self.oneSecond, hints: .none)
        #expect(log.with { ($0.loads, $0.unloads) } == (2, 1))
    }

    @Test func prewarmLoadsAndRunsSilenceAndNeverThrows() async throws {
        let asr = make()
        await asr.prewarm()
        #expect(await asr.isLoaded)
        #expect(await asr.stats.prewarms == 1)
        #expect(log.with { ($0.loads, $0.sampleCounts, $0.requests.map(\.language)) } == (1, [8_000], ["en"]))
        log.with { $0.failRun = true }
        await asr.prewarm()  // swallowed
        #expect(await asr.stats.prewarms == 1)
    }

    @Test func tooShortClipSkipsTheModel() async throws {
        let asr = make()
        let t = try await asr.transcribe([Float](repeating: 0, count: 800), hints: .none)
        #expect(t.text.isEmpty && t.language == .unknown && t.durationMs == 50)
        #expect(log.with { $0.loads } == 0)
    }

    @Test func hintsBecomeVocabularyAndPrompt() async throws {
        let asr = make()
        let terms = ["Sukku", " sukku ", "nument", ""] + (0..<80).map { "term\($0)" }
        _ = try await asr.transcribe(Self.oneSecond, hints: VocabularyHints(terms: terms, context: "Deploy talk"))
        let req = try #require(log.with { $0.requests.first })
        #expect(req.vocabulary.count == 50)
        #expect(Array(req.vocabulary.prefix(3)) == ["Sukku", "nument", "term0"])
        #expect(req.prompt == "Deploy talk")
        #expect(req.language == nil)  // auto-detect, like Handy
    }

    @Test func nonFiniteSamplesAreZeroed() async throws {
        let asr = make()
        var pcm = Self.oneSecond
        pcm[10] = .nan
        pcm[11] = .infinity
        _ = try await asr.transcribe(pcm, hints: .none)
        #expect(log.with { $0.sampleCounts } == [16_000])
    }

    @Test func foreignScriptIsRerunWithHindiHint() async throws {
        log.with {
            $0.results = [
                QwenRunResult(text: "ماں کو بولو", detectedLanguage: "ar"),
                QwenRunResult(text: "माँ को बोलो", detectedLanguage: ""),
            ]
        }
        let asr = make()
        let t = try await asr.transcribe(Self.oneSecond, hints: .none)
        #expect(t.text == "माँ को बोलो")
        #expect(log.with { $0.requests.map(\.language) } == [nil, "hi"])
        #expect(await asr.stats.languageReruns == 1)
    }

    @Test func latinDriftIsKept() {
        let r = QwenRunResult(text: "Maa ko bolo main aa raha hoon", detectedLanguage: "ms")
        #expect(QwenGGUF.languageHint(for: r, allowed: ["en", "hi"]) == nil)
        #expect(QwenGGUF.languageHint(for: QwenRunResult(text: "Привет", detectedLanguage: "ru"), allowed: ["en"]) == "en")
        #expect(QwenGGUF.languageHint(for: QwenRunResult(text: "ok", detectedLanguage: "en"), allowed: ["en", "hi"]) == nil)
    }

    @Test func loadFailureIsASR001AndRunFailureIsASR002() async throws {
        log.with { $0.failLoad = true }
        let asr = make()
        let loadError = await #expect(throws: OmiError.self) { _ = try await asr.transcribe(Self.oneSecond, hints: .none) }
        #expect(loadError?.code == .asrModelLoadFailed)
        #expect(await asr.isLoaded == false)
        log.with {
            $0.failLoad = false
            $0.failRun = true
        }
        let error = await #expect(throws: OmiError.self) { _ = try await asr.transcribe(Self.oneSecond, hints: .none) }
        #expect(error?.code == .transcriptionFailed)
    }

    @Test func abortedRunThrowsCancellation() async throws {
        log.with { $0.abortDuringRun = true }
        let asr = make()
        await #expect(throws: CancellationError.self) { _ = try await asr.transcribe(Self.oneSecond, hints: .none) }
        // The flag is reset for the next run.
        log.with { $0.abortDuringRun = false }
        #expect(try await asr.transcribe(Self.oneSecond, hints: .none).text == "hello")
    }

    @Test func worksAsModelLoadingUnderLeasedModelManager() async throws {
        let asr = make()
        let manager = LeasedModelManager(loader: asr, idleTimeout: .seconds(3_600))
        let lease = try await manager.acquire(.qwenASR)
        #expect(await asr.isLoaded)
        await lease.release()
        await manager.handleMemoryPressure(.warning)
        #expect(await asr.isLoaded == false)
        #expect(log.with { ($0.loads, $0.unloads) } == (1, 1))
    }

    @Test func realEngineWithoutLibraryOrModelFailsCleanly() async throws {
        let asr = QwenGGUF(
            configuration: .init(
                modelURL: URL(filePath: "/nonexistent/model.gguf"), libraryURL: URL(filePath: "/nonexistent/lib.dylib")))
        let error = await #expect(throws: OmiError.self) { _ = try await asr.transcribe(Self.oneSecond, hints: .none) }
        #expect(error?.code == .asrModelLoadFailed)
        #expect(await asr.isLoaded == false)
    }

    @Test(arguments: [
        ("Open Slack and set volume to 30.", "en", SpokenLanguage.english),
        ("कल सुबह 9 बजे का Reminder लगा दो।", "hi", .hinglish),
        ("आज का दिन काफ़ी व्यस्त रहा।", "hi", .hindi),
        ("Maa ko bolo main aa raha hoon.", "en", .hinglish),
        ("The main thing is the build.", "en", .english),
        ("Kal subah reminder laga do", "hi", .hinglish),
        ("", "", .unknown),
    ])
    func classifiesLanguage(_ text: String, _ detected: String, _ expected: SpokenLanguage) {
        #expect(SpokenLanguage.classify(text: text, detected: detected) == expected)
    }
}
