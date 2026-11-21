import AppKit
import OmiASR
import OmiAudio
import OmiAX
import OmiBridge
import OmiFoundation
import OmiAgent
import OmiInput
import OmiMemory
import OmiStore
import OmiUI
import OmiWake
import OmiVoiceID
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var bridge: BridgeServer?
    private var meetings: MeetingCoordinator?
    private var panel: PanelController?
    private let gestures = GestureTap()
    private lazy var settingsStore = SettingsStore()
    private lazy var settingsWindow = SettingsWindowController(store: settingsStore)
    private lazy var onboarding = OnboardingWindowController()
    private var gesturesRunning = false
    private var env: AppEnvironment?
    private var voice: VoiceCoordinator?
    private var runtime: AgentRuntime?
    private lazy var capsule = CapsuleController()
    private var voiceID: VoiceIDService?
    private var proactive: ProactiveCoordinator?
    private var errorReporting: ErrorReporting?
    private var demoTour: DemoTour?
    private var lastDictationTap = Date.distantPast
    private var enrollClips: [[Float]] = [[], [], []]

    func applicationDidFinishLaunching(_ notification: Notification) {
        // One Omi at a time (e.g. the installed app and a dev build): hand over to the running one.
        let me = ProcessInfo.processInfo.processIdentifier
        if let other = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "com.voicely.omi")
            .first(where: { $0.processIdentifier != me }), ProcessInfo.processInfo.environment["OMI_ALLOW_SECOND"] == nil {
            Log.app.notice("another Omi is running; exiting")
            other.activate()
            NSApp.terminate(nil)
            return
        }
        // Local log file (~/Library/Logs/Omi/omi.log, rotating, masked): unified logging drops info lines.
        Log.installFileSink(FileLogSink(directory: AppPaths.standard.logs))
        Log.event(.app, "app_launched")
        NSApp.setActivationPolicy(.accessory)
        OmiTheme.registerFonts()

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = Self.barsImage()
        item.button?.target = self
        item.button?.action = #selector(statusClicked(_:))
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem = item

        let panel = PanelController(statusButton: item.button)
        panel.model.state = .idle(greeting: greeting(), recent: [],
                                  suggestions: Self.suggestions(),
                                  openLoops: [])
        panel.model.onCancel = { [weak panel] in panel?.hide() }
        panel.model.onOpenSettings = { [weak self, weak panel] in panel?.hide(); self?.settingsWindow.show() }
        panel.model.onResultAction = { [weak self, weak panel] action in
            guard let panel else { return }
            switch action {
            case "playpause":
                let playing = panel.model.result?.playing ?? false
                panel.model.result?.playing = !playing
                self?.voice?.submitTyped(playing ? "pause the music" : "resume the music")
            case "next": self?.voice?.submitTyped("next song")
            default: break
            }
        }
        self.panel = panel

        settingsWindow.chromeProfiles = { [weak self] in self?.bridge?.sessions.map(\.profile.email) ?? [] }
        settingsWindow.onReport = { [weak self] in self?.reportProblem(note: nil) }
        settingsWindow.onReteachVoice = { [weak self] in self?.reteachVoice() }
        let wsCenter = NSWorkspace.shared.notificationCenter
        wsCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.voice?.systemWillSleep() }
        }
        wsCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard OnboardingWindowController.isComplete else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self?.voice?.systemDidWake() }
            }
        }
        // Live demo tours: the real UI with scripted content. Nothing else starts (no mic, wake word, audio or network).
        if let demo = ProcessInfo.processInfo.environment["OMI_DEMO_STATE"], demo.hasPrefix("tour") {
            if let look = ProcessInfo.processInfo.environment["OMI_DEMO_APPEARANCE"] {
                NSApp.appearance = NSAppearance(named: look == "light" ? .aqua : .darkAqua)
            }
            if demo == "tour-coach" {
                // Wait until the status item has its place in the menu bar.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { CoachMark.show(under: item.button) }
                return
            }
            if demo == "tour-onboarding" {
                onboarding.startDemo()
                if let raw = ProcessInfo.processInfo.environment["OMI_ONBOARDING_STEP"].flatMap(Int.init),
                   let step = OnboardingModel.Step(rawValue: raw) { onboarding.model.step = step }
            } else {
                let tour = DemoTour(panel: panel)
                demoTour = tour
                tour.start()
            }
            return
        }
        ChromeSetup.registerNativeHost()
        ChromeSetup.installExtensionFolder()
        startBridge()
        do {
            let env = try AppEnvironment()
            env.start(settings: settingsStore.snapshot)
            // Providers first: dictation polish and meeting notes build their AI clients before the agent does.
            Brain.seedProvidersIfNeeded(secrets: env.secrets)
            settingsWindow.onShow = { [weak env] model in
                guard let env else { return }
                ProviderSettings.wire(model.extras, secrets: env.secrets, setRows: { [weak model] in model?.providers = $0 },
                                      onChanged: { [weak env] in env?.onProvidersChanged() })
                Task { await env.refreshSettingsExtras(model.extras) }
            }
            self.env = env
            let reporting = ErrorReporting(database: env.database, memory: env.memory) { [weak self] in
                self?.settingsStore.snapshot ?? SettingsSnapshot()
            }
            reporting.start()
            errorReporting = reporting
            settingsWindow.onExportErrorReports = { [weak self] in self?.exportErrorReports() }
            if let panel = self.panel {
                let voice = VoiceCoordinator(panel: panel, capsule: capsule)
                voice.wakeEnabled = settingsStore.snapshot.wakeHeyEnabled || settingsStore.snapshot.wakePlainEnabled
                voice.polisher = DictationPolisher(llm: try? Brain.makeLLM(secrets: env.secrets, database: env.database),
                                                   resources: Bundle.main.resourceURL ?? URL(fileURLWithPath: "."))
                let prefsStore = settingsStore
                if let sample = ProcessInfo.processInfo.environment["OMI_POLISH"], var polisher = voice.polisher {
                    polisher.deadline = .seconds(20)
                    Task.detached { [polisher] in
                        let t0 = Date()
                        let p = polisher
                        _ = await p.polish("warm up the connection please now okay", style: .casualChat, appName: "WhatsApp", script: .roman)
                        let t0b = Date()
                        let out = await p.polish(DictationCleanup.clean(sample), style: .casualChat, appName: "WhatsApp", script: .roman)
                        print("POLISH cold+warm \(Int(Date().timeIntervalSince(t0) * 1000)) ms, warm \(Int(Date().timeIntervalSince(t0b) * 1000)) ms")
                        print("POLISH \(Int(Date().timeIntervalSince(t0) * 1000)) ms: \(out ?? "(fallback)")"); fflush(stdout)
                    }
                }
                voice.settingsSnapshot = { prefsStore.snapshot }
                voice.vocabulary = { [weak env] in
                    guard let env else { return [] }
                    let connectorNames = await env.connectors.servers().map(\.name)
                    return await Vocabulary.build(database: env.database, connectorNames: connectorNames)
                }
                voice.voiceLabEnabled = { prefsStore.snapshot.voiceLabEnabled }
                voice.listening.mode = { prefsStore.snapshot.listeningMode }
                voice.onReport = { [weak self] said in self?.reportProblem(note: said) }
                settingsWindow.onSettingsChanged = { [weak self, weak voice] snap in
                    voice?.applySettings(snap)
                    if let runtime = self?.runtime { Task { await runtime.setOwnerName(snap.ownerName) } }
                    AppDelegate.applyLaunchAtLogin(snap.launchAtLogin)
                    self?.env?.recorder.timelineEnabled = snap.timelineEnabled
                    self?.env?.recorder.clipboardEnabled = snap.clipboardEnabled
                    self?.applyGestureKeys(snap)
                    self?.proactive?.apply(snap)
                }
                AppDelegate.applyLaunchAtLogin(settingsStore.snapshot.launchAtLogin)
                settingsWindow.model.onPreviewVoice = { [weak voice] id, hinglish in voice?.previewVoice(id: id, hinglish: hinglish) }
                voice.polishSettings = { (prefsStore.snapshot.dictationPolish, prefsStore.snapshot.dictationHindiScript) }
                do {
                    if let bridge = self.bridge {
                        let mc = MeetingCoordinator(database: env.database, memory: env.memory, bridge: bridge, timeline: env.recorder,
                                                    micRing: voice.micRing, llm: try? Brain.makeLLM(secrets: env.secrets, database: env.database))
                        let store = settingsStore
                        mc.mode = { store.snapshot.meetingsMode }
                        mc.ask = { [weak voice] title in
                            await voice?.askYesNo(badge: "Google Meet", question: "Take notes for \(title)?",
                                                  body: "Omi transcribes on this Mac and writes a summary with your action items. Audio is deleted after the call.",
                                                  primary: "Take notes") ?? false
                        }
                        mc.notify = { [weak voice] text in voice?.showNotice(text) }
                        self.meetings = mc
                        voice.inCall = { [weak mc] in
                            mc?.callActive == true || NSWorkspace.shared.runningApplications.contains {
                                $0.bundleIdentifier == "us.zoom.CptHost" || $0.localizedName == "CptHost"   // Zoom meeting window
                            }
                        }
                        for session in bridge.sessions { mc.handle(.connected(session)) }  // profiles that connected before us
                    }
                    let runtime = try Brain.makeRuntime(env: env, ownerName: settingsStore.snapshot.ownerName, confirmations: voice.confirmationsHandler,
                                                        bridge: self.bridge, meetings: self.meetings?.store, google: env.google)
                    voice.attach(runtime: runtime)
                    env.onProvidersChanged = { [weak self, weak voice, weak env] in
                        guard let self, let voice, let env else { return }
                        // LLM clients copy the provider list when built: rebuild them so a new provider works now.
                        voice.polisher = DictationPolisher(llm: try? Brain.makeLLM(secrets: env.secrets, database: env.database),
                                                           resources: Bundle.main.resourceURL ?? URL(fileURLWithPath: "."))
                        if let rebuilt = try? Brain.makeRuntime(env: env, ownerName: self.settingsStore.snapshot.ownerName,
                                                                confirmations: voice.confirmationsHandler, bridge: self.bridge,
                                                                meetings: self.meetings?.store, google: env.google) {
                            voice.attach(runtime: rebuilt)
                            self.runtime = rebuilt
                        }
                    }
                    self.runtime = runtime
                    // Memory for past conversations whose extraction never ran (quit, crash, offline), oldest first.
                    Task.detached(priority: .utility) {
                        try? await Task.sleep(for: .seconds(20))
                        await runtime.extractPendingSessions(limit: 20, spacing: .seconds(6))
                    }
                } catch {
                    Log.app.error("agent runtime failed to start")
                }
                if OnboardingWindowController.isComplete { voice.start() }
                self.voice = voice
                // Fresh install: the voice ships inside the app; the hearing model downloads in the background.
                ModelProvisioner.ensurePhonon()
                if !ModelProvisioner.qwenInstalled {
                    Task { @MainActor [weak voice] in
                        voice?.showNotice("Downloading Omi's speech model (850 MB) so I hear you better. You can keep using me.")
                        let ok = await ModelProvisioner.downloadQwen()
                        if ok { voice?.qwenModelInstalled(); voice?.showNotice("Speech model ready. I'll hear you much better now.") }
                        else { voice?.showNotice("I couldn't download my speech model. I'll try again next time you open me.") }
                    }
                }
                let vid = VoiceIDService.live(secrets: env.secrets)
                self.voiceID = vid
                voice.voiceID = vid
                if let json = try? env.secrets.get("wake.calibration"), let cal = try? JSONDecoder().decode(WakeCalibration.self, from: Data(json.utf8)) {
                    voice.applyWakeCalibration(cal)
                }
                voice.applySettings(settingsStore.snapshot)
                let proactive = ProactiveCoordinator.make(env: env, panel: panel, settings: settingsStore.snapshot)
                proactive.isBusy = { [weak voice] in voice.map { $0.mode != .idle || $0.isSpeaking || $0.inCall() } ?? true }
                proactive.speak = { [weak voice] line in voice?.speakNotice(line) }
                voice.onActivity = { [weak proactive] in proactive?.noteActivity() }
                voice.interceptUtterance = { [weak proactive] said in proactive?.interceptUtterance(said) }
                if OnboardingWindowController.isComplete { proactive.start() }
                self.proactive = proactive
                if let raw = ProcessInfo.processInfo.environment["OMI_QWEN_PROBE"] { voice.probeASR(rawFile: raw) }
                voice.listenTestAudioIfRequested()
                if let ask = ProcessInfo.processInfo.environment["OMI_ASK_VOICE"] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { panel.show(); voice.submitAsVoice(ask) }
                }
                if let ask = ProcessInfo.processInfo.environment["OMI_ASK"] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { panel.show(); voice.submitTyped(ask) }
                }
            }
        } catch {
            Log.app.error("environment failed to start")
        }
        if OnboardingWindowController.isComplete {
            startGestures()
        } else {
            configureOnboarding()
            onboarding.onNameKnown = { [weak self] name in self?.saveOwnerName(name) }
            onboarding.onFinished = { [weak self] rawName in
                guard let self else { return }
                let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty { self.saveOwnerName(name) }
                if self.onboarding.model.sendErrorReports {
                    self.settingsStore.update { $0.privacyErrorReports = true }
                    self.settingsWindow.model.errorReports = true
                }
                self.startGestures()
                self.voice?.start()
                self.proactive?.start()
                CoachMark.showOnce(under: self.statusItem?.button)
            }
            onboarding.show()
            // Start the tap as soon as Input Monitoring is granted, so "Try it" works inside onboarding.
            Task { [weak self] in
                while let self, !self.gesturesRunning {
                    if GestureTap.hasPermission { self.startGestures() }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
        if let demo = ProcessInfo.processInfo.environment["OMI_DEMO_STATE"] {
            // OMI_DEMO_APPEARANCE=light|dark forces the look for mock screenshots.
            if let look = ProcessInfo.processInfo.environment["OMI_DEMO_APPEARANCE"] {
                NSApp.appearance = NSAppearance(named: look == "light" ? .aqua : .darkAqua)
            }
            if demo == "settings" { settingsWindow.show(page: ProcessInfo.processInfo.environment["OMI_SETTINGS_PAGE"].flatMap(SettingsPage.init(rawValue:))) } else if demo == "onboarding" { configureOnboarding(); if let raw = ProcessInfo.processInfo.environment["OMI_ONBOARDING_STEP"].flatMap(Int.init), let st = OnboardingModel.Step(rawValue: raw) { onboarding.model.step = st }; onboarding.show() } else if demo == "capsule" { capsule.model.level = 0.7; capsule.model.preview = "Shipping the build tonight, QA signed off"; capsule.show() } else { showDemo(demo) }
        }
    }

    // MARK: menu bar

    /// One place for the owner's name: settings, the open Settings window, the agent and the proactive engine.
    private func saveOwnerName(_ name: String) {
        guard !name.isEmpty, settingsStore.snapshot.ownerName != name else { return }
        settingsStore.update { $0.ownerName = name }
        settingsWindow.model.ownerName = name
        if let runtime { Task { await runtime.setOwnerName(name) } }
        proactive?.apply(settingsStore.snapshot)
    }

    @objc private func finishSetupFromMenu() { onboarding.show() }

    @objc private func pauseListeningHour() { pauseListening(until: Date().addingTimeInterval(3600)) }
    @objc private func pauseListeningTomorrow() {
        let cal = Calendar.current
        let morning = cal.date(bySettingHour: 8, minute: 0, second: 0, of: cal.date(byAdding: .day, value: 1, to: Date()) ?? Date()) ?? Date()
        pauseListening(until: morning)
    }
    @objc private func resumeListening() { pauseListening(until: nil) }
    private func pauseListening(until: Date?) {
        voice?.listening.pausedUntil = until
        voice?.applyListeningPolicy()
    }

    @objc private func statusClicked(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            let menu = NSMenu()
            for line in statusLines() {
                let item = NSMenuItem(title: line, action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            }
            menu.addItem(.separator())
            menu.addItem(withTitle: "Talk to Omi  (tap ⌥)", action: #selector(talk), keyEquivalent: "").target = self
            menu.addItem(withTitle: "What can I say?", action: #selector(openSkills), keyEquivalent: "").target = self
            if let last = voice?.lastDictation {
                let preview = last.count > 40 ? String(last.prefix(40)) + "…" : last
                menu.addItem(withTitle: "Copy last dictation: \u{201C}\(preview)\u{201D}", action: #selector(copyLastDictation), keyEquivalent: "").target = self
            }
            if let until = voice?.listening.pausedUntil, until > Date() {
                menu.addItem(withTitle: "Resume listening for \u{201C}Hey Omi\u{201D}", action: #selector(resumeListening), keyEquivalent: "").target = self
            } else {
                menu.addItem(withTitle: "Pause listening for 1 hour", action: #selector(pauseListeningHour), keyEquivalent: "").target = self
                menu.addItem(withTitle: "Pause listening until tomorrow", action: #selector(pauseListeningTomorrow), keyEquivalent: "").target = self
            }
            if !OnboardingWindowController.isComplete {
                menu.addItem(withTitle: "Finish setting up Omi…", action: #selector(finishSetupFromMenu), keyEquivalent: "").target = self
            }
            menu.addItem(withTitle: "Report a problem…", action: #selector(reportProblemFromMenu), keyEquivalent: "").target = self
            menu.addItem(withTitle: "Export error reports…", action: #selector(exportErrorReportsFromMenu), keyEquivalent: "").target = self
            menu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",").target = self
            let debug = NSMenuItem(title: "Debug: save app UI maps", action: #selector(dumpAXMaps), keyEquivalent: "")
            debug.target = self
            debug.isAlternate = true
            debug.keyEquivalentModifierMask = [.option]
            menu.addItem(debug)
            menu.addItem(.separator())
            menu.addItem(withTitle: "Quit Omi", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            statusItem?.menu = menu
            sender.performClick(nil)
            statusItem?.menu = nil
        } else if let panel {
            if panel.isVisible { panel.hide() } else { showHome() }
        }
    }

    @objc private func talk() { voice?.toggleOmi() }

    /// At-a-glance health for the menu.
    func statusLines() -> [String] {
        let s = settingsStore.snapshot
        var lines: [String] = []
        let wake = s.wakeHeyEnabled || s.wakePlainEnabled
        lines.append(wake ? "● Listening for “Hey Omi”" : "○ Wake word off (tap ⌥ to talk)")
        lines.append(Brain.isConfigured ? "● AI ready" : "○ AI not set up (Settings → Providers)")
        let profiles = bridge?.sessions.count ?? 0
        lines.append(profiles > 0 ? "● Chrome connected (\(profiles) profile\(profiles == 1 ? "" : "s"))" : "○ Chrome not connected")
        if let mic = AudioDevices.defaultInputDevice()?.name { lines.append("Mic: \(mic)") }
        if let health = env?.health { lines += health.statusLines }
        env?.refreshHealth()   // counts for the next time the menu opens
        return lines
    }

    @objc private func exportErrorReportsFromMenu() { exportErrorReports() }

    func exportErrorReports() {
        guard let reporting = errorReporting else { return }
        Task { @MainActor in
            if await reporting.export() != nil {
                voice?.showNotice("Saved your error reports as a zip on the Desktop.")
            } else {
                let on = settingsStore.snapshot.privacyErrorReports
                voice?.showNotice(on ? "No error reports yet." : "No error reports. Turn them on in Settings, Privacy.")
            }
        }
    }

    @objc private func reportProblemFromMenu() { reportProblem(note: nil) }

    func reportProblem(note: String?) {
        let db = env?.database, snap = settingsStore.snapshot, status = statusLines()
        Task { @MainActor in
            _ = await ProblemReporter.save(note: note, database: db, settings: snap, status: status)
            voice?.showNotice("Saved a report in “Omi reports” on your Desktop.")
        }
    }
    @objc private func openSettings() { settingsWindow.show() }
    @objc private func openSkills() { settingsWindow.show(page: .skills) }
    @objc private func copyLastDictation() {
        if voice?.copyLastDictation() == true { voice?.showNotice("Last dictation copied. Press ⌘V to paste.") }
    }

    /// Writes accessibility maps of the owner's main apps (values truncated to 20 chars) for building tools (Step 2.9).
    @objc private func dumpAXMaps() {
        guard AXIsProcessTrusted() else { onboarding.show(); return }
        let apps = ["net.whatsapp.WhatsApp": "whatsapp", "com.google.Chrome": "chrome", "com.spotify.client": "spotify",
                    "com.apple.Terminal": "terminal", "com.apple.Preview": "preview", "com.apple.Notes": "notes"]
        let dir = AppPaths.standard.debug.appendingPathComponent("ax-maps", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var saved: [String] = []
        for app in NSWorkspace.shared.runningApplications {
            guard let id = app.bundleIdentifier else { continue }
            let name = apps[id] ?? (app.localizedName?.lowercased() == "devin" ? "devin" : nil)
            guard let name else { continue }
            let text = AXDump.dump(AXNode.app(pid: app.processIdentifier))
            try? text.write(to: dir.appendingPathComponent("\(name).txt"), atomically: true, encoding: .utf8)
            saved.append(name)
        }
        Log.app.info("saved AX maps: \(saved.joined(separator: ","), privacy: .public)")
        NSWorkspace.shared.activateFileViewerSelecting([dir])
    }

    // MARK: gestures (Control tap = Omi, double tap = dictation)

    /// "Option" accepts either Option key; the others are exact.
    static func matches(_ key: ModifierKey, _ setting: GestureKey) -> Bool {
        switch setting {
        case .option: key == .option || key == .rightOption
        case .rightOption: key == .rightOption
        case .control: key == .control
        case .rightCommand: key == .rightCommand
        case .fn: key == .function
        }
    }

    static func modifier(_ setting: GestureKey) -> [ModifierKey] {
        switch setting {
        case .option: [.option, .rightOption]
        case .rightOption: [.rightOption]
        case .control: [.control]
        case .rightCommand: [.rightCommand]
        case .fn: [.function]
        }
    }

    /// Recognizers for exactly the two keys in Settings.
    func applyGestureKeys(_ s: SettingsSnapshot) {
        let keys = Self.modifier(s.omiKey) + Self.modifier(s.gestureKey)
        gestures.update { $0 = keys.map { GestureRecognizer(key: $0, fasterSingleTap: true) } }
    }

    private func startGestures() {
        guard !gesturesRunning else { return }
        applyGestureKeys(settingsStore.snapshot)
        guard GestureTap.hasPermission, gestures.start() else {
            Log.app.info("input monitoring not granted yet; Control-tap disabled")
            return
        }
        gesturesRunning = true
        Task { [weak self] in
            guard let signals = self?.gestures.signals else { return }
            for await signal in signals {
                guard let self else { return }
                let keys = self.settingsStore.snapshot
                switch signal {
                // Omi key tap = Omi (tap again to close). Dictation key tap = dictation (tap again to insert). Esc cancels both.
                case .gesture(.singleTap, let key) where Self.matches(key, keys.omiKey):
                    self.onboarding.markTried()
                    self.voice?.toggleOmi()
                case .gesture(.singleTap, let key) where Self.matches(key, keys.gestureKey):
                    self.onboarding.markTried()
                    // Quick second tap right after starting dictation = paste the last dictation instead.
                    if Date().timeIntervalSince(self.lastDictationTap) < 0.45, self.voice?.pasteLastDictationFromDoubleTap() == true {
                        self.lastDictationTap = .distantPast
                    } else {
                        self.lastDictationTap = Date()
                        self.voice?.toggleDictation()
                    }
                case .gesture: break
                case .escape: self.voice?.cancelAll()
                case .stop: break
                }
            }
        }
    }

    private func startDictation() {
        panel?.hide()
        capsule.model.phase = .listening
        capsule.model.preview = ""
        capsule.show()
    }

    /// Dictation insert is wired to speech-to-text in Step 23; for now it closes the capsule.
    private func finishDictation() {
        capsule.model.phase = .finishing
        capsule.hide(after: 0.25)
    }

    private func showListening() {
        guard let panel else { return }
        panel.model.state = .listening(final: "", interim: "")
        panel.show()
        panel.reposition()
    }

    /// Debug: OMI_DEMO_STATE=idle|wake|listening|thinking|speaking|followup|result|chip|folder|conversation|working|confirm|email|
    /// critical|done|report|choice|
    /// problem|unsupported|permission|offline|brief|nudge opens the panel with sample content.
    private func showDemo(_ name: String) {
        guard let panel else { return }
        switch name {
        case "listening": panel.model.state = .listening(final: "Reply to Rahul and send him last week’s invoices", interim: "from Downloads"); panel.model.level = 0.6
        case "working": panel.model.state = .working(said: "Reply to Rahul and send him last week’s invoices from Downloads", steps: [
            StepItem("Found 4 invoices from 10–16 Nov", .done, ms: "120 ms"), StepItem("Opened Rahul’s thread “Q4 invoices”", .done, ms: "80 ms"),
            StepItem("Writing the reply…", .running, ms: "0.9 s"), StepItem("Attach 4 PDFs and ask before sending", .pending)], footer: "gpt-6-luna · ₹0.03")
        case "confirm": panel.model.state = .confirm(ConfirmInfo(badge: "WhatsApp · needs OK", question: "Send this to Rahul?",
            fields: [("To", "Rahul Mehta")], bodyText: "Running 10 minutes late, start without me.", primary: "Send"))
        case "email": panel.model.state = .confirm(ConfirmInfo(badge: "Send email · needs OK", question: "Send this reply to Rahul?",
            fields: [("To", "Rahul Mehta"), ("Subject", "Re: Q4 invoices")], bodyText: "Hi Rahul, attaching last week’s four invoices (10–16 Nov). Let me know if finance needs anything else before Monday.", attachment: "4 invoices · 1.2 MB"))
        case "wake": panel.model.state = .listening(final: "", interim: ""); panel.model.level = 0.35
        case "result", "chip": panel.model.state = .answer(said: "Play Anuv Jain on Spotify", reply: "Playing Tu Keh De Toh.", details: nil)
            panel.model.result = PanelResult(kind: .media, title: "Tu Keh De Toh", subtitle: "Anuv Jain", chip: "Now playing", playing: true,
                                             actions: [CardInfo.Action(id: "next", label: "Next"), CardInfo.Action(id: "more", label: "More like this")])
        case "folder": panel.model.state = .done(summary: "Done, it’s on your Desktop.", steps: [], undoLabel: "Undo", cost: nil)
            panel.model.result = PanelResult(kind: .folder, title: "Invoices", subtitle: "Desktop · just now", actions: [CardInfo.Action(id: "reveal", label: "Show in Finder")])
        case "conversation": panel.model.state = .answer(said: "What did we talk about yesterday?", reply: "You planned the Goa trip and asked me to remind you about the bike service.", details: nil)
            panel.model.earlier = [EarlierExchange(said: "When is the bike service due?", reply: "Next Saturday, 10 am at Bajaj Auto, Sector 18.")]
        case "done": panel.model.state = .done(summary: "Sent to Rahul, with 4 invoices attached.", steps: [StepItem("Found 4 invoices", .done, ms: "120 ms"), StepItem("Sent, and checked it’s in Sent", .done, ms: "210 ms")], undoLabel: "Undo · 9 s", cost: "₹0.04")
        case "answer", "speaking": panel.model.state = .answer(said: "how far is the moon?", reply: "About 384,400 km on average. Light makes the trip in a little over a second.", details: nil); panel.model.speaking = true; panel.model.level = 0.3
        case "followup": panel.model.state = .answer(said: "how are you?", reply: "Pretty good, thanks! Quiet afternoon on my side. How's yours going?", details: nil); panel.model.followUp = true; panel.model.level = 0.45
        case "thinking": panel.model.state = .thinking(said: "What's on my calendar this afternoon?")
        case "critical": panel.model.state = .confirm(ConfirmInfo(badge: "Delete files", question: "Move 38 files in Downloads to the Bin?",
            fields: [("From", "~/Downloads"), ("Older than", "30 days")], bodyText: "Installers, zips and screenshots. Nothing in Documents or Desktop is touched.", primary: "Move to Bin", critical: true))
        case "problem": panel.model.state = .problem(title: "I can't reach the AI right now.", detail: "Check your internet and try again.", options: ["Try again"])
        case "report": panel.model.state = .done(summary: "Got it, I saved a report so this gets fixed.", steps: [], undoLabel: nil, cost: nil)
        case "choice": panel.model.state = .choice(question: "Which Rahul?", options: [ChoiceOption("Rahul Mehta", detail: "WhatsApp · chatted yesterday"), ChoiceOption("Rahul (Office)", detail: "Work email")])
        case "unsupported": panel.model.state = .unsupported(message: "I can't book cabs yet.", alternative: "Open Uber in Chrome so you can book it yourself.")
        case "permission": panel.model.state = .permission(title: "Add your AI provider.", why: "Settings → Providers. Simple commands and dictation still work.")
        case "offline": panel.model.state = .offline(abilities: ["Open apps and change volume", "Dictation", "Timers and reminders"])
        case "brief": panel.model.state = .card(CardInfo(id: "brief", badge: "Morning brief", title: "Good morning. Three things today.", rows: [
            .init(id: "e1", glyph: "◷", text: "Design review with Priya", detail: "11:30 · Google Meet"),
            .init(id: "m1", glyph: "✉", text: "Q4 invoices: Rahul replied", detail: "Important"),
            .init(id: "l1", glyph: "☐", text: "Send the deck to Ankit", detail: "Due today")],
            actions: [.init(id: "later", label: "Later"), .init(id: "read", label: "Read it to me", primary: true)]))
        case "nudge": panel.model.state = .card(CardInfo(id: "nudge", badge: "Reminder", title: "Standup in 5 minutes", rows: [
            .init(id: "e", glyph: "◷", text: "Daily standup", detail: "10:00 · Zoom", actions: [.init(id: "join", label: "Join")])],
            actions: [.init(id: "snooze", label: "Snooze"), .init(id: "ok", label: "Got it", primary: true)]))
        default: panel.model.state = .idle(greeting: greeting(), recent: [RecentItem(glyph: "✉︎", text: "Emailed Q4 invoices to Rahul", time: "11:48"), RecentItem(glyph: "⌘", text: "Started dev mode for nument", time: "10:02")], suggestions: ["Summarize my inbox", "What's next today?", "Play lo-fi", "Clean up Downloads"], openLoops: ["Rahul, invoices, due Monday"])
        }
        panel.show()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { panel.reposition() }
        if name == "chip" { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { panel.collapse(after: 600) } }
    }

    /// Things that work out of the box (no extra setup), rotated by time of day.
    static func suggestions() -> [String] {
        let h = Calendar.current.component(.hour, from: Date())
        let base = ["Play lo-fi on Spotify", "Any unread on WhatsApp?", "Summarize this page", "What did I copy earlier?",
                    "Clean up my Downloads", "Open nument in Terminal", "What's my battery at?", "Make a note: call the bank"]
        let start = (h * 3) % base.count
        return (0..<4).map { base[(start + $0) % base.count] }
    }

    /// The panel's home: greeting, recent requests, open loops, suggestions (fresh every time it opens idle).
    func showHome() {
        guard let panel else { return }
        if voice?.mode == .idle {
            panel.model.state = .idle(greeting: greeting(), recent: [], suggestions: Self.suggestions(), openLoops: [])
        }
        panel.show()
        panel.reposition()
        guard let env else { return }
        let db = env.database, memory = env.memory
        Task { @MainActor [weak self] in
            let tasks = ((try? await TaskRepository(db).recent(limit: 6)) ?? []).filter { $0.status == .done }.prefix(3)
            let loops = ((try? await memory.openLoops()) ?? []).prefix(2).map(\.text)
            let tf = DateFormatter(); tf.dateFormat = "HH:mm"
            let recent = tasks.map { RecentItem(glyph: "✓", text: String($0.title.prefix(60)), time: tf.string(from: $0.startedAt)) }
            guard let self, let panel = self.panel, case .idle = panel.model.state else { return }
            panel.model.state = .idle(greeting: self.greeting(), recent: Array(recent), suggestions: Self.suggestions(), openLoops: Array(loops))
            panel.reposition()
        }
    }

    private func greeting() -> String {
        let h = Calendar.current.component(.hour, from: Date())
        let part = h < 12 ? "Good morning" : h < 17 ? "Good afternoon" : "Good evening"
        let name = settingsStore.snapshot.ownerName
        return name.isEmpty ? "\(part)." : "\(part), \(name)."
    }

    /// Voice, Chrome and Voice ID steps of onboarding talk to the running app.
    private func configureOnboarding() {
        let m = onboarding.model
        m.voices = [
            .init(id: "phonon:Juniper", name: "Juniper", detail: "Warm, natural"),
            .init(id: "phonon:Harper", name: "Harper", detail: "Bright, friendly"),
            .init(id: "phonon:Miles", name: "Miles", detail: "Calm, lower"),
        ]
        let current = settingsStore.snapshot.ttsVoiceEnglish
        m.chosenVoice = current.isEmpty ? "phonon:Juniper" : current
        m.chooseVoice = { [weak self] id in
            guard let self else { return }
            self.settingsStore.update { $0.ttsVoiceEnglish = id }
            self.voice?.applySettings(self.settingsStore.snapshot)
        }
        let hindi = settingsStore.snapshot.ttsVoiceHinglish
        if hindi.hasPrefix("supertonic:") { m.speaksHindi = true; m.chosenHindiVoice = hindi }
        m.chooseHindiVoice = { [weak self] id in
            guard let self else { return }
            self.settingsStore.update { $0.ttsVoiceHinglish = id }
            self.voice?.applySettings(self.settingsStore.snapshot)
        }
        // The guide and previews speak through the app's own engine (voices load once).
        onboarding.speechEngine = { [weak self] in self?.voice?.tts }
        m.enrollAvailable = true
        m.recordPhrase = { [weak self] i in self?.recordEnrollment(i) }
        m.openChromeExtensions = { ChromeSetup.openExtensionsPage() }
        m.revealExtension = { ChromeSetup.revealExtension() }
        Task { [weak self] in
            while let self, !OnboardingWindowController.isComplete {
                self.onboarding.model.chromeConnected = (self.bridge?.sessions.count ?? 0) > 0
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Onboarding / Settings: record phrase i; after all three, build the voice print.
    func recordEnrollment(_ i: Int) {
        guard let voice, let voiceID else { return }
        let m = onboarding.model
        m.recordingIndex = i
        m.enrollMessage = "Say it now…"
        Task { @MainActor in
            let clip = await voice.recordPhrase()
            m.recordingIndex = nil
            do {
                try VoiceIDService.validateEnrollmentClip(clip)
            } catch let e as VoiceIDError {
                m.enrollMessage = e.userMessage
                return
            } catch { m.enrollMessage = "That didn't record. Try again."; return }
            enrollClips[i] = clip
            m.enrolled[i] = true
            m.enrollMessage = ""
            guard m.enrolled.allSatisfy({ $0 }) else { return }
            m.enrollMessage = "Learning your voice…"
            do {
                _ = try await voiceID.enroll(enrollClips, mic: VoiceCoordinator.currentMicKind())
                // The same recordings tune the wake word to how the owner says "Omi".
                if let cal = voice.calibrateWake(with: enrollClips), let data = try? JSONEncoder().encode(cal) {
                    try? env?.secrets.set("wake.calibration", String(decoding: data, as: UTF8.self))
                }
                m.enrollMessage = "Done. Only you can wake Omi now."
                settingsStore.update { $0.voiceIDEnabled = true }
                voice.applySettings(settingsStore.snapshot)
            } catch let e as VoiceIDError {
                m.enrolled = [false, false, false]
                enrollClips = [[], [], []]
                m.enrollMessage = e.userMessage
            } catch {
                m.enrolled = [false, false, false]
                m.enrollMessage = "Something went wrong. Please record the three lines again."
            }
        }
    }

    /// Settings → Voice → "Teach Omi my voice again".
    func reteachVoice() {
        configureOnboarding()
        onboarding.model.enrolled = [false, false, false]
        enrollClips = [[], [], []]
        onboarding.model.step = .teach
        onboarding.show()
    }

    // MARK: Lifecycle

    /// Opening Omi again (Spotlight, Launchpad, Finder) while it runs shows the panel.
    /// Quitting: end the open conversation and extract its memory, waiting at most 3 s. Whatever doesn't finish is
    /// picked up from the stored turns at the next launch.
    func applicationWillTerminate(_ notification: Notification) {
        Log.event(.app, "app_quitting")
        if let runtime {
            let done = DispatchSemaphore(value: 0)
            Task.detached(priority: .userInitiated) {
                await runtime.extractNow()
                done.signal()
            }
            if done.wait(timeout: .now() + 3) == .timedOut { Log.event(.memory, "memory_extract_on_quit_timed_out") }
        }
        env?.stop()
        // The speech-recognition library's static destructors abort during exit() (Metal teardown), which showed
        // up as a crash on every Quit. Everything is saved by now, so leave without running them.
        OmiIdentifiers.defaults.synchronize()
        _exit(0)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if OnboardingWindowController.isComplete { showHome() } else { onboarding.show() }
        return false
    }

    /// Start at login (Settings → General). Only the installed copy registers, never dev builds.
    static func applyLaunchAtLogin(_ enabled: Bool) {
        guard Bundle.main.bundlePath.hasPrefix("/Applications/") else { return }
        // A launch agent (not a plain login item) so launchd also restarts Omi if it ever crashes.
        let service = SMAppService.agent(plistName: "com.voicely.omi.agent.plist")
        do {
            if SMAppService.mainApp.status == .enabled { try? SMAppService.mainApp.unregister() }
            if enabled, service.status != .enabled { try service.register() }
            if !enabled, service.status == .enabled { try service.unregister() }
        } catch {
            Log.app.error("login item update failed")
        }
    }

    // MARK: Chrome bridge

    /// Chrome extensions connect here through omi-native-host (implementation.md Step 18).
    private func startBridge() {
        let server = BridgeServer(socketPath: AppPaths.standard.bridgeSocket.path)
        do {
            try server.start()
            bridge = server
            Task {
                for await event in server.events {
                    if case .connected(let s) = event { Log.bridge.info("Chrome profile connected: \(s.profile.email, privacy: .private)") }
                    self.meetings?.handle(event)
                }
            }
        } catch {
            Log.bridge.error("bridge failed to start")
        }
    }

    /// Three rounded bars (short / tall / short), drawn as a template image.
    static func barsImage() -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            let w: CGFloat = 3, gap: CGFloat = 3, heights: [CGFloat] = [6, 12, 6]
            var x = (rect.width - (w * 3 + gap * 2)) / 2
            for h in heights {
                NSBezierPath(roundedRect: NSRect(x: x, y: (rect.height - h) / 2, width: w, height: h),
                             xRadius: w / 2, yRadius: w / 2).fill()
                x += w + gap
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
