import Foundation
import OmiResolve
import Testing
@testable import OmiAgent

enum RulesFixtures {
    static let repoRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    static let apps = AppResolver(apps: [
        AppCandidate(id: "com.tinyspeck.slackmacgap", name: "Slack"),
        AppCandidate(id: "com.google.Chrome", name: "Google Chrome"),
        AppCandidate(id: "net.whatsapp.WhatsApp", name: "WhatsApp"),
        AppCandidate(id: "com.apple.Music", name: "Music"),
        AppCandidate(id: "com.spotify.client", name: "Spotify"),
        AppCandidate(id: "com.microsoft.VSCode", name: "Visual Studio Code"),
        AppCandidate(id: "com.apple.Safari", name: "Safari"),
        AppCandidate(id: "com.cognition.devin", name: "Devin"),
        AppCandidate(id: "com.apple.Notes", name: "Notes"),
        AppCandidate(id: "com.apple.Terminal", name: "Terminal"),
        AppCandidate(id: "com.apple.finder", name: "Finder"),
        AppCandidate(id: "com.apple.systempreferences", name: "System Settings"),
        AppCandidate(id: "com.handy.app", name: "Handy"),
    ])

    static let engine: RulesEngine = {
        do {
            let yaml = try String(contentsOf: repoRoot.appendingPathComponent("App/Resources/rules.yaml"), encoding: .utf8)
            return try RulesEngine(yaml: yaml, appLookup: RulesEngine.appLookup(apps))
        } catch {
            fatalError("rules.yaml failed to load: \(error)")
        }
    }()
}

struct RuleCase: Sendable, CustomTestStringConvertible {
    let utterance: String
    let rule: String?
    let args: [String: String]
    let reply: String?

    init(_ utterance: String, _ rule: String?, _ args: [String: String] = [:], reply: String? = nil) {
        self.utterance = utterance
        self.rule = rule
        self.args = args
        self.reply = reply
    }

    var testDescription: String { "\"\(utterance)\"" }
}

let ruleCases: [RuleCase] = [
    // Volume set — English digits, words, Hindi words, Devanagari
    .init("volume 30", "volume.set", ["level": "30"], reply: "Volume 30."),
    .init("set volume to 30", "volume.set", ["level": "30"], reply: "Volume 30."),
    .init("Set the volume to 45%", "volume.set", ["level": "45"]),
    .init("set volume to thirty", "volume.set", ["level": "30"]),
    .init("volume twenty five percent", "volume.set", ["level": "25"]),
    .init("volume 100", "volume.set", ["level": "100"]),
    .init("volume 0", "volume.set", ["level": "0"]),
    .init("volume 30 kar do", "volume.set", ["level": "30"], reply: "वॉल्यूम 30 कर दिया।"),
    .init("awaaz tees karo", "volume.set", ["level": "30"], reply: "वॉल्यूम 30 कर दिया।"),
    .init("aawaz pachaas kar do", "volume.set", ["level": "50"]),
    .init("volume pachas pe karo", "volume.set", ["level": "50"]),
    .init("volume bees", "volume.set", ["level": "20"], reply: "वॉल्यूम 20 कर दिया।"),
    .init("आवाज़ तीस करो", "volume.set", ["level": "30"]),
    .init("um, volume 40 please", "volume.set", ["level": "40"]),
    .init("hey Omi set volume to 60", "volume.set", ["level": "60"]),
    .init("can you set the volume to 15", "volume.set", ["level": "15"]),
    .init("volume half", "volume.set", ["level": "50"]),
    .init("volume full", "volume.set", ["level": "100"]),
    .init("make the volume 70", "volume.set", ["level": "70"]),
    // Volume up / down / mute
    .init("volume up", "volume.up", ["delta": "10"], reply: "Volume up."),
    .init("turn the volume up", "volume.up"),
    .init("turn up the volume", "volume.up"),
    .init("louder", "volume.up"),
    .init("awaaz badhao", "volume.up", reply: "आवाज़ बढ़ा दी।"),
    .init("thoda volume badha do", "volume.up"),
    .init("volume down", "volume.down", ["delta": "-10"]),
    .init("lower the volume", "volume.down"),
    .init("awaaz kam karo", "volume.down", reply: "आवाज़ कम कर दी।"),
    .init("thoda awaaz dheere karo", "volume.down"),
    .init("mute", "volume.mute", ["mute": "true"], reply: "Muted."),
    .init("mute the sound", "volume.mute"),
    .init("mute kar do", "volume.mute", reply: "म्यूट कर दिया।"),
    .init("awaaz band karo", "volume.mute"),
    .init("unmute", "volume.unmute", ["mute": "false"]),
    // Brightness
    .init("brightness 70", "brightness.set", ["level": "70"], reply: "Brightness 70."),
    .init("set brightness to 40 percent", "brightness.set", ["level": "40"]),
    .init("brightness pachaas karo", "brightness.set", ["level": "50"]),
    .init("brightness up", "brightness.up"),
    .init("increase the brightness", "brightness.up"),
    .init("brightness badhao", "brightness.up"),
    .init("brightness down", "brightness.down"),
    .init("dim the screen", "brightness.down"),
    .init("brightness kam karo", "brightness.down", reply: "ब्राइटनेस कम कर दी।"),
    // Media
    .init("pause", "media.pause", ["action": "pause"]),
    .init("pause the music", "media.pause"),
    .init("stop the music", "media.pause"),
    .init("gaana band karo", "media.pause"),
    .init("music rok do", "media.pause"),
    .init("play", "media.play", ["action": "play"]),
    .init("resume", "media.play"),
    .init("resume the song", "media.play"),
    .init("gaana chalao", "media.play"),
    .init("music bajao", "media.play"),
    .init("next", "media.next", ["action": "next"]),
    .init("next song", "media.next"),
    .init("skip this song", "media.next"),
    .init("agla gaana", "media.next"),
    .init("agla gaana chalao", "media.next"),
    .init("previous song", "media.previous", ["action": "previous"]),
    .init("pichla gaana", "media.previous"),
    .init("go back a song", "media.previous"),
    // Wi-Fi / Bluetooth
    .init("turn off wifi", "wifi.set", ["on": "off"], reply: "Wi-Fi off."),
    .init("turn on Wi-Fi", "wifi.set", ["on": "on"]),
    .init("wifi off", "wifi.set", ["on": "off"]),
    .init("wifi band karo", "wifi.set", ["on": "off"], reply: "वाई-फ़ाई बंद कर दिया।"),
    .init("wifi chalu kar do", "wifi.set", ["on": "on"]),
    .init("disable wifi", "wifi.set", ["on": "off"]),
    .init("turn wi fi on", "wifi.set", ["on": "on"]),
    .init("bluetooth on", "bluetooth.set", ["on": "on"], reply: "Bluetooth on."),
    .init("turn off bluetooth", "bluetooth.set", ["on": "off"]),
    .init("bluetooth band kar do", "bluetooth.set", ["on": "off"]),
    .init("enable bluetooth", "bluetooth.set", ["on": "on"]),
    // Focus / DND / appearance
    .init("dnd on", "focus.dnd", ["on": "on", "mode": "do_not_disturb"]),
    .init("turn on do not disturb", "focus.dnd", ["on": "on"]),
    .init("do not disturb off", "focus.dnd", ["on": "off"]),
    .init("focus mode on karo", "focus.dnd", ["on": "on"]),
    .init("dark mode on", "appearance.dark_toggle", ["dark": "on"], reply: "Dark mode on."),
    .init("turn off dark mode", "appearance.dark_toggle", ["dark": "off"]),
    .init("dark mode band karo", "appearance.dark_toggle", ["dark": "off"]),
    .init("switch to dark mode", "appearance.dark", ["dark": "on"]),
    .init("dark mode kar do", "appearance.dark", ["dark": "on"]),
    .init("switch to light mode", "appearance.light", ["dark": "off"]),
    // Screen
    .init("lock the screen", "screen.lock"),
    .init("lock my mac", "screen.lock"),
    .init("screen lock karo", "screen.lock"),
    .init("sleep display", "screen.sleep_display"),
    .init("turn off the display", "screen.sleep_display"),
    .init("screen off karo", "screen.sleep_display"),
    .init("take a screenshot", "screen.screenshot", ["area": "full"], reply: "Screenshot saved."),
    .init("screenshot lo", "screen.screenshot", reply: "स्क्रीनशॉट ले लिया।"),
    .init("screenshot", "screen.screenshot"),
    .init("capture the screen", "screen.screenshot"),
    // Timer
    .init("set a timer for 5 minutes", "timer.set", ["seconds": "300"], reply: "Timer set for 5 minutes."),
    .init("timer for 10 min", "timer.set", ["seconds": "600"]),
    .init("set timer for five minutes", "timer.set", ["seconds": "300"]),
    .init("paanch minute ka timer lagao", "timer.set", ["seconds": "300"], reply: "5 मिनट का टाइमर लगा दिया।"),
    .init("das minute ka timer laga do", "timer.set", ["seconds": "600"]),
    .init("start a 25 minute timer", "timer.set", ["seconds": "1500"]),
    .init("timer for an hour", "timer.set", ["seconds": "3600"]),
    .init("set a timer for half an hour", "timer.set", ["seconds": "1800"]),
    .init("dedh ghante ka timer lagao", "timer.set", ["seconds": "5400"]),
    .init("set a timer for 1 hour 30 minutes", "timer.set", ["seconds": "5400"]),
    .init("timer 90 seconds", "timer.set", ["seconds": "90"]),
    .init("aadha ghanta timer", "timer.set", ["seconds": "1800"]),
    .init("set a timer for 5m", "timer.set", ["seconds": "300"]),
    // Time and date
    .init("what time is it", "time.now", ["what": "time"]),
    .init("what's the time", "time.now"),
    .init("time kya hai", "time.now"),
    .init("kitne baje hain", "time.now"),
    .init("abhi kitne baje hain", "time.now"),
    .init("aaj kya date hai", "time.date", ["what": "date"]),
    .init("what's the date today", "time.date"),
    .init("aaj kaun sa din hai", "time.date"),
    .init("what day is it today", "time.date"),
    // Stop / undo / quiet
    .init("stop", "agent.cancel"),
    .init("cancel", "agent.cancel"),
    .init("cancel that", "agent.cancel"),
    .init("never mind", "agent.cancel"),
    .init("ruko", "agent.cancel"),
    .init("rehne do", "agent.cancel"),
    .init("undo", "agent.undo", reply: "Undone."),
    .init("undo that", "agent.undo"),
    .init("undo kar do", "agent.undo", reply: "वापस कर दिया।"),
    .init("quiet mode on", "agent.quiet_mode", ["on": "on"], reply: "Quiet mode on."),
    .init("turn off quiet mode", "agent.quiet_mode", ["on": "off"]),
    .init("quiet mode band karo", "agent.quiet_mode", ["on": "off"]),
    // Apps
    .init("open Slack", "app.open", ["app": "com.tinyspeck.slackmacgap"], reply: ""),
    .init("open slack", "app.open", ["app": "com.tinyspeck.slackmacgap"]),
    .init("launch chrome", "app.open", ["app": "com.google.Chrome"]),
    .init("open vs code", "app.open", ["app": "com.microsoft.VSCode"]),
    .init("whatsapp kholo", "app.open", ["app": "net.whatsapp.WhatsApp"]),
    .init("spotify open karo", "app.open", ["app": "com.spotify.client"]),
    .init("devin khol do", "app.open", ["app": "com.cognition.devin"]),
    .init("please open the notes app", "app.open", ["app": "com.apple.Notes"]),
    .init("open system settings", "app.open", ["app": "com.apple.systempreferences"]),
    .init("quit Slack", "app.quit", ["app": "com.tinyspeck.slackmacgap"], reply: "Closed Slack."),
    .init("close chrome", "app.quit", ["app": "com.google.Chrome"]),
    .init("spotify band karo", "app.quit", ["app": "com.spotify.client"], reply: "Spotify बंद कर दिया।"),
    .init("quit handy", "app.quit", ["app": "com.handy.app"]),
    .init("hide slack", "app.hide", ["app": "com.tinyspeck.slackmacgap"]),
    .init("chrome hide karo", "app.hide", ["app": "com.google.Chrome"]),
    .init("switch to terminal", "app.switch", ["app": "com.apple.Terminal"]),
    .init("go to finder", "app.switch", ["app": "com.apple.finder"]),
    .init("safari pe jao", "app.switch", ["app": "com.apple.Safari"]),
    // No match → LLM (compound, unknown, extra words, negation, unsupported values)
    .init("open Slack and message Rahul", nil),
    .init("open slack aur rahul ko message karo", nil),
    .init("open photoshop", nil),
    .init("open the window", nil),
    .init("volume 150", nil),
    .init("set volume to 30 and open slack", nil),
    .init("play despacito", nil),
    .init("play lo-fi on spotify", nil),
    .init("what time is it in London", nil),
    .init("set a timer", nil),
    .init("set a timer for tomorrow", nil),
    .init("slack mat kholo", nil),
    .init("wifi mat band karo", nil),
    .init("turn off wifi at 10 pm", nil),
    .init("remind me in 5 minutes to call mom", nil),
    .init("message Rahul", nil),
    .init("maa ko call karo", nil),
    .init("why is the volume so low", nil),
    .init("open", nil),
    .init("", nil),
    .init("um", nil),
    .init("what is the volume", "volume.get"),
    .init("what's my current volume", "volume.get"),
    .init("how much battery do I have", "battery.get"),
    .init("what's my battery at", "battery.get"),
    .init("battery percentage", "battery.get"),
    .init("lock the door", nil),
    .init("next friday meeting", nil),
    .init("stop the build", nil),
    .init("turn off", nil),
    .init("volume", nil),
    .init("brightness 120", nil),
    .init("close the window", nil),
    .init("open slack and chrome", nil),
    // Rule order: media words beat the app slot; app words still reach the app rules.
    .init("stop music", "media.pause"),
    .init("music band karo", "media.pause"),
    .init("music kholo", "app.open", ["app": "com.apple.Music"]),
    .init("spotify band", "app.quit", ["app": "com.spotify.client"]),
    .init("okay omi, turn on bluetooth now", "bluetooth.set", ["on": "on"]),
    .init("acha wifi off kar do yaar", "wifi.set", ["on": "off"]),
    // Step 8 instant rules: timers and reminders.
    .init("cancel the timer", "timer.cancel"),
    .init("stop my timer", "timer.cancel"),
    .init("clear all timers", "timer.cancel"),
    .init("timer band karo", "timer.cancel"),
    .init("timer hata do", "timer.cancel"),
    .init("show my reminders", "reminders.list"),
    .init("what are my reminders for today", "reminders.list"),
    .init("what reminders do i have", "reminders.list"),
    .init("mere reminders dikhao", "reminders.list"),
    .init("stop the timer and play music", nil),
    .init("cancel the meeting", nil),
    .init("show my reminders from work", nil),
    .init("remind me to buy milk", nil),
    .init("delete my reminders", nil),
]

@Suite("Rules engine table")
struct RulesEngineTableTests {
    @Test(arguments: ruleCases)
    func matches(_ c: RuleCase) {
        let m = RulesFixtures.engine.match(c.utterance)
        #expect(m?.ruleID == c.rule, "got \(String(describing: m?.ruleID)) \(String(describing: m?.args))")
        guard let m, c.rule != nil else { return }
        for (k, v) in c.args { #expect(m.args[k] == v, "arg \(k): \(String(describing: m.args[k]))") }
        if let reply = c.reply { #expect(m.reply == reply) }
    }

    @Test func enoughCases() {
        #expect(ruleCases.count >= 120)
        #expect(ruleCases.filter { $0.rule == nil }.count >= 20)
    }

    @Test func coversRuleSetV1() {
        let ids = Set(RulesFixtures.engine.ruleIDs)
        for id in ["app.open", "app.quit", "app.hide", "app.switch", "volume.set", "volume.up", "volume.down", "volume.mute",
                   "brightness.set", "media.play", "media.pause", "media.next", "media.previous", "wifi.set",
                   "bluetooth.set", "focus.dnd", "appearance.dark_toggle", "screen.lock", "screen.sleep_display",
                   "timer.set", "time.now", "time.date", "agent.cancel", "agent.undo", "agent.quiet_mode",
                   "screen.screenshot"] {
            #expect(ids.contains(id), "missing \(id)")
        }
        // Every exercised rule has at least one test phrase.
        let tested = Set(ruleCases.compactMap(\.rule))
        #expect(ids.isSubset(of: tested), "untested: \(ids.subtracting(tested))")
    }
}

@Suite("Rules engine behaviour")
struct RulesEngineBehaviourTests {
    @Test func languageHintOverrides() {
        let m = RulesFixtures.engine.match("volume 30", language: .hi)
        #expect(m?.reply == "वॉल्यूम 30 कर दिया।")
    }

    @Test func fast() {
        let clock = ContinuousClock()
        let engine = RulesFixtures.engine
        _ = engine.match("warm up")
        var worst = Duration.zero
        for c in ruleCases {
            let d = clock.measure { _ = engine.match(c.utterance) }
            worst = max(worst, d)
        }
        // Budget: rules ≤ 20 ms (Step 13.1). Debug builds are much slower, so this is a loose ceiling.
        #expect(worst < .milliseconds(400), "worst \(worst)")  // parallel debug runs; release budget is 20 ms
    }

    @Test func invalidYAMLThrows() {
        #expect(throws: RulesError.self) { try RulesEngine(yaml: "- id: x\n  patterns: [", appLookup: { _ in nil }) }
    }

    @Test func undefinedSlotThrows() {
        let yaml = """
        - id: bad
          patterns: ["volume {n:percent}"]
          tool: system.set_volume
          args: { level: "{x}" }
        """
        #expect(throws: RulesError.undefinedSlot(rule: "bad", slot: "x")) {
            try RulesEngine(yaml: yaml, appLookup: { _ in nil })
        }
    }

    @Test func unknownSlotTypeThrows() {
        let yaml = """
        - id: bad
          patterns: ["call {p:person}"]
          tool: x
        """
        #expect(throws: RulesError.unknownSlotType(rule: "bad", type: "person")) {
            try RulesEngine(yaml: yaml, appLookup: { _ in nil })
        }
    }

    @Test func duplicateRuleThrows() {
        let yaml = """
        - id: a
          patterns: ["stop"]
          tool: x
        - id: a
          patterns: ["cancel"]
          tool: x
        """
        #expect(throws: RulesError.duplicateRule("a")) { try RulesEngine(yaml: yaml, appLookup: { _ in nil }) }
    }

    @Test func patternGrammar() throws {
        let yaml = """
        - id: t
          patterns: ["[please] (turn|switch) [the] (wi fi|wifi) {s:onoff} [karo|kar do]"]
          tool: system.wifi
          args: { on: "{s}" }
          reply: { en: "Wi-Fi {s}.", hi: "वाई-फ़ाई {s} कर दिया।" }
        """
        let e = try RulesEngine(yaml: yaml, appLookup: { _ in nil })
        #expect(e.match("turn the wifi off")?.args["on"] == "off")
        #expect(e.match("switch wi fi on kar do")?.reply == "वाई-फ़ाई चालू कर दिया।")
        #expect(e.match("turn the wifi") == nil)
    }
}

@Suite("Number words")
struct NumberWordsTests {
    @Test(arguments: [
        ("tees", 30), ("pachaas", 50), ("pachas", 50), ("bees", 20), ("paanch", 5), ("das", 10), ("sau", 100),
        ("saat", 7), ("saath", 60), ("assi", 80), ("nabbe", 90), ("pachees", 25), ("chaalees", 40), ("sattar", 70),
    ])
    func hindi(_ word: String, _ value: Int) {
        #expect(NumberWords.parse([word]) == Double(value))
    }

    @Test func english() {
        #expect(NumberWords.parse(["thirty"]) == 30)
        #expect(NumberWords.parse(["thirty", "five"]) == 35)
        #expect(NumberWords.parse(["a", "hundred"]) == 100)
        #expect(NumberWords.parse(["ek", "sau"]) == 100)
        #expect(NumberWords.parse(["banana"]) == nil)
    }

    @Test func lexiconFileMatchesBuiltinTable() throws {
        let url = RulesFixtures.repoRoot.appendingPathComponent("App/Resources/Lexicons/numbers-hi.json")
        let file = try JSONDecoder().decode([String: Int].self, from: Data(contentsOf: url))
        #expect(file == NumberWords.hindi)
    }
}
