import SwiftUI
import AVFoundation
import os
@preconcurrency import ApplicationServices

@main struct ComputaApp: App {
    @State private var model = AppModel()
    var body: some Scene {
        Window("Computa", id: "main") {
            SettingsView(model: model)
        }
        .defaultSize(width: 820, height: 600)
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.presented)
        MenuBarExtra {
            MenuContent(model: model)
        } label: {
            Image(nsImage: Self.quill).accessibilityLabel("Computa")
        }
    }

    private static let quill: NSImage = {
        let image = NSImage(size: NSSize(width: 20, height: 20), flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.scaleBy(x: 20.0 / 24, y: 20.0 / 24)
            context.move(to: CGPoint(x: 2, y: 22))
            context.addQuadCurve(to: CGPoint(x: 22, y: 1), control: CGPoint(x: 7, y: 4))
            context.addQuadCurve(to: CGPoint(x: 19, y: 10), control: CGPoint(x: 22, y: 6))
            context.addLine(to: CGPoint(x: 13, y: 12))
            context.addLine(to: CGPoint(x: 17, y: 12))
            context.addQuadCurve(to: CGPoint(x: 7, y: 17), control: CGPoint(x: 14, y: 17))
            context.addLine(to: CGPoint(x: 5, y: 17))
            context.addQuadCurve(to: CGPoint(x: 15, y: 6), control: CGPoint(x: 10, y: 10))
            context.addQuadCurve(to: CGPoint(x: 4.8, y: 22), control: CGPoint(x: 7, y: 10))
            context.closePath()
            context.setFillColor(NSColor.black.cgColor)
            context.fillPath()
            return true
        }
        image.isTemplate = true
        return image
    }()
}

private struct MenuContent: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let completed = model.history.items.filter { !$0.hasSavedAudio }
        let failed = model.history.items.filter(\.isFailed)
        let recent = Array(completed.prefix(12))
        Label(model.status, systemImage: model.recording ? "waveform" : !failed.isEmpty ? "exclamationmark.triangle" : "mic")
        if model.busy {
            Button("Cancel Dictation", systemImage: "xmark.circle") { model.cancel() }
        } else if !model.ready {
            Button("Set Up Permissions…", systemImage: "lock.shield") { open(.permissions) }
        }
        if let latestFailed = failed.first {
            Divider()
            Button(failed.count == 1 ? "Retry Failed Dictation" : "Retry Latest Failed (\(failed.count) saved)",
                   systemImage: "arrow.clockwise.circle") {
                model.retry(latestFailed)
            }
            .disabled(model.retryingIDs.contains(latestFailed.id))
            if failed.count > 1 {
                Button("View Saved Recordings…", systemImage: "exclamationmark.triangle") { open(.history) }
            }
        }
        Divider()
        Section("Copy recent") {
            if recent.isEmpty { Text("No dictations yet") }
            ForEach(recent.prefix(2)) { item in
                Button(item.preview(38), systemImage: "doc.on.doc") { model.copy(item) }
            }
            if recent.count > 2 {
                Menu("Earlier Dictations", systemImage: "clock.arrow.circlepath") {
                    ForEach(recent.dropFirst(2)) { item in
                        Button(item.preview()) { model.copy(item) }
                    }
                }
            }
        }
        Divider()
        Button("Open History", systemImage: "text.alignleft") { open(.history) }
        Button("Dictation Settings…", systemImage: "slider.horizontal.3") { open(.dictation) }
        Toggle("Clean up dictation", isOn: $model.cleanup)
        Toggle("Multilingual dictation", isOn: $model.multilingual)
        Menu("Visualizer", systemImage: "waveform") {
            Picker("Style", selection: $style) {
                ForEach(VisualizerStyle.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.inline)
        }
        Divider()
        Button("Restart Computa", systemImage: "arrow.clockwise") { AppModel.relaunch() }
        Button("Quit Computa", systemImage: "power") { NSApp.terminate(nil) }
    }

    @AppStorage("visualizerStyle") private var style = VisualizerStyle.midnight

    private func open(_ page: AppPage) {
        model.page = page
        openWindow(id: "main")
        NSApp.activate()
    }
}

@MainActor @Observable final class AppModel {
    private let appLog = Logger(subsystem: "dev.computa.app", category: "App")
    var status = "Set up permissions before capturing" {
        didSet {
            appLog.info("status: \(self.status, privacy: .public)")
            FileHandle.standardError.write(Data("status: \(status)\n".utf8))
        }
    }
    var recording = false
    var hotkeyName = HotkeyBinding.load().name
    var recordingHotkey = false
    /// Press once to start, press again to stop (instead of hold-to-talk).
    var toggleMode = UserDefaults.standard.bool(forKey: "toggleMode") {
        didSet { UserDefaults.standard.set(toggleMode, forKey: "toggleMode"); if ready { status = idleStatus } }
    }
    var idleStatus: String { toggleMode ? "Press \(hotkeyName) to start, again to stop" : "Hold \(hotkeyName) to dictate" }
    var keyLog: [KeyEventRecord] = []
    var keyFeedEnabled = false {
        didSet {
            hotkey.recordEvents = keyFeedEnabled
            if !keyFeedEnabled { keyLog.removeAll() }
        }
    }
    var tapMode = Hotkey.TapMode.none
    var micGranted = false
    var accessibilityGranted = false
    var inputMonitoringGranted = false
    var setupFailed = false
    var ready = false
    let telemetry = Telemetry()
    /// Launch with `-measureOnly YES` to time capture without any network or insertion.
    let measureOnly = UserDefaults.standard.bool(forKey: "measureOnly")
    /// `-skipInsert YES` with `-dictateTest`: transcribe and store, but don't paste into the frontmost app.
    private let skipInsert = UserDefaults.standard.bool(forKey: "skipInsert")
    private let capture = AudioCapture()
    private let hotkey = Hotkey()
    private let pool = GeminiWarmPool()
    private let router = TranscriptionRouter()
    private let endgame = EndgameTranscriber()
    var endgameBackupEnabled = UserDefaults.standard.object(forKey: "endgameBackupEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(endgameBackupEnabled, forKey: "endgameBackupEnabled")
            if endgameBackupEnabled { refreshEndgameHealth() }
        }
    }
    var endgameHealth = EndgameTranscriber.Health.unavailable
    var checkingEndgame = false
    var cleanup = UserDefaults.standard.bool(forKey: "cleanup") {
        didSet {
            UserDefaults.standard.set(cleanup, forKey: "cleanup")
            pool.options.cleanup = cleanup
        }
    }
    var recognitionHints = UserDefaults.standard.string(forKey: "recognitionHints") ?? "" {
        didSet {
            UserDefaults.standard.set(recognitionHints, forKey: "recognitionHints")
            pool.options.hints = RecognitionOptions.parseHints(recognitionHints)
        }
    }
    var multilingual = UserDefaults.standard.bool(forKey: "multilingual") {
        didSet {
            UserDefaults.standard.set(multilingual, forKey: "multilingual")
            pool.options.language = multilingual ? .automatic : .english
        }
    }
    private var keyHost: UInt64 = 0
    private var eventToTapMS: Double?
    private var startReturnMS = 0.0
    private var used = false
    /// The dictation being recorded, if any.
    private var current: Dictation?
    /// Dictations still transcribing. A new one can start while these finish.
    private var finishingDictations: [Dictation] = []
    private var finishing: Bool { !finishingDictations.isEmpty }
    /// Recording or still transcribing: the menu offers Cancel.
    var busy = false
    /// Failed history entries currently being retried.
    var retryingIDs: Set<Transcript.ID> = []
    private var healingTask: Task<Void, Never>?
    var onOpenHistory: (() -> Void)?
    let history: TranscriptHistory
    var page = AppPage.history
    func copy(_ transcript: Transcript) {
        guard !transcript.hasSavedAudio else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(transcript.text, forType: .string)
        status = "Copied transcript"
    }
    func deleteTranscript(_ id: Transcript.ID) {
        history.delete(id)
    }
    func clearHistory() {
        healingTask?.cancel(); healingTask = nil
        history.clear()
    }
    private func openHistoryWindow() {
        page = .history
        if let onOpenHistory {
            onOpenHistory()
        } else {
            NSApp.activate()
            NSApp.windows.first { $0.title == "Computa" }?.makeKeyAndOrderFront(nil)
        }
    }
    private func updateBusy() { busy = current != nil || finishing }
    private var drainTask: Task<Void, Never>?
    private var reconfigureTask: Task<Void, Never>?
    private var poolStarted = false
    private var selfTesting = false
    private let overlay = OverlayController()
    /// After a dictation the mic stays on until this time, so the next one starts with pre-roll.
    private var warmUntil = Date.distantPast
    private var idleTask: Task<Void, Never>?
    var warmMic = UserDefaults.standard.object(forKey: "warmMic") as? Bool ?? true {
        didSet { UserDefaults.standard.set(warmMic, forKey: "warmMic"); if !warmMic { warmUntil = .distantPast; settleMic() } }
    }
    static let warmSeconds: TimeInterval = 30
    /// One entry per line: `Term` fixes its capitalisation; `Term: misheard, other misheard` also
    /// replaces those phrases with the term. Applied locally to the final text.
    var vocabularyText = UserDefaults.standard.string(forKey: "vocabulary") ?? "Computa\nGhostty: Ghosty, Ghostwriter" {
        didSet { UserDefaults.standard.set(vocabularyText, forKey: "vocabulary") }
    }
    var vocabulary: [VocabularyEntry] { VocabularyEntry.parse(vocabularyText) }

    init(history: TranscriptHistory = TranscriptHistory()) {
        self.history = history
        pool.options.cleanup = cleanup
        pool.options.hints = RecognitionOptions.parseHints(recognitionHints)
        pool.options.language = multilingual ? .automatic : .english
        capture.onConfigurationChanged = { [weak self] reason in
            self?.handleAudioConfigurationChange(reason: reason)
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if !self.measureOnly { self.pool.setSuspended(true) }
                guard self.current == nil else { return }
                self.idleTask?.cancel(); self.idleTask = nil
                self.warmUntil = .distantPast
                self.capture.pause()
                self.appLog.notice("Paused audio capture before sleep")
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.ready, !self.measureOnly {
                    self.pool.setSuspended(false)
                    self.refreshEndgameHealth()
                    self.scheduleSelfHealing(immediate: true)
                }
                if self.micGranted, self.current == nil {
                    self.idleTask?.cancel(); self.idleTask = nil
                    self.warmUntil = .distantPast
                    self.capture.invalidate(reason: "system wake")
                    self.scheduleAudioReconfigure(reason: "system wake", delayMS: 500, retries: [1500, 3500])
                }
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.measureOnly else { return }
                self.pool.setSuspended(true)
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.ready, !self.measureOnly else { return }
                self.pool.setSuspended(false)
            }
        }
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: nil) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.measureOnly else { return }
                self.pool.setSuspended(true)
            }
        }
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: nil) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.ready, !self.measureOnly else { return }
                self.pool.setSuspended(false)
            }
        }
        overlay.model.onCancel = { [weak self] in
            guard let self else { return }
            if self.current != nil || self.finishing { self.cancel() }
            else { self.overlay.hide() }
        }
        overlay.model.onErrorTap = { [weak self] in
            guard let self else { return }
            self.overlay.hide()
            self.openHistoryWindow()
        }
        hotkey.onEscape = { [weak self] in
            guard let self, self.current != nil || self.finishing else { return false }
            self.cancel(); return true
        }
        // The hotkey works (and the key feed shows events) independently of microphone setup.
        hotkey.onEvent = { [weak self] record in
            guard let self, self.keyFeedEnabled else { return }
            keyLog.insert(record, at: 0)
            if keyLog.count > 40 { keyLog.removeLast(keyLog.count - 40) }
        }
        hotkey.setHandler { [weak self] edge in
            guard let self else { return }
            if !self.ready && self.micGranted && edge.down { self.retrySetup() }
            guard self.ready else { if edge.down { self.status = "Hotkey detected, but the microphone isn't set up yet" }; return }
            if self.toggleMode {
                guard edge.down else { return }   // releases don't matter in toggle mode
                self.recording ? self.keyUp(edge) : self.keyDown(edge)
                return
            }
            guard self.recording != edge.down else { return }
            edge.down ? self.keyDown(edge) : self.keyUp(edge)
        }
        refreshPermissions()
        // Permissions change in System Settings while we run; poll so the window stays truthful
        // and the tap upgrades to active as soon as Accessibility is granted.
        Task {
            var tick = 0
            while true {
                try? await Task.sleep(for: .seconds(1))
                tick += 1
                hotkey.ensureEnabled()
                let allGood = micGranted && accessibilityGranted && inputMonitoringGranted && tapMode == .active && ready
                if !allGood || tick % 30 == 0 { refreshPermissions() }
            }
        }
    }

    func refreshPermissions() {
        micGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        accessibilityGranted = AXIsProcessTrusted()
        inputMonitoringGranted = CGPreflightListenEventAccess()
        if hotkey.mode != .active && (accessibilityGranted || (hotkey.mode == .none && inputMonitoringGranted)) { hotkey.install() }
        hotkey.ensureEnabled()
        tapMode = hotkey.mode
        if micGranted && !ready && !setupFailed { setUp() }
    }

    func requestMicrophone() {
        Task {
            if await AVCaptureDevice.requestAccess(for: .audio) { setUp() }
            else { Self.openPrivacyPane("Privacy_Microphone") }
        }
    }
    func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options) { Self.openPrivacyPane("Privacy_Accessibility") }
    }
    func requestInputMonitoring() {
        if !CGRequestListenEventAccess() { Self.openPrivacyPane("Privacy_ListenEvent") }
    }
    static func openPrivacyPane(_ anchor: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!)
    }
    func setHotkey(_ binding: HotkeyBinding) {
        hotkey.set(binding); hotkeyName = binding.name
        if ready { status = idleStatus }
    }
    func retrySetup() { setupFailed = false; setUp() }
    func reinstallTap() { hotkey.install(); tapMode = hotkey.mode }

    func permissions() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        _ = CGRequestListenEventAccess()
        Task {
            guard await AVCaptureDevice.requestAccess(for: .audio) else { status = "Microphone permission required"; return }
            setUp()
        }
    }

    private func setUp() {
        guard !ready else { return }
        do { try capture.prepare() } catch { setupFailed = true; status = "Microphone setup failed: \(error.localizedDescription) Pick a built-in or USB mic, then Retry."; return }
        if !poolStarted && !measureOnly {
            pool.start(); poolStarted = true
            refreshEndgameHealth()
            // Recover any recordings left pending/failed across an earlier crash or outage.
            scheduleSelfHealing(immediate: true)
        }
        ready = true
        status = idleStatus
        if hotkey.mode == .none && !hotkey.install() { status = "Microphone ready. Grant Input Monitoring for the hotkey." }
        tapMode = hotkey.mode
        if let path = UserDefaults.standard.string(forKey: "dictateTest") { Task { await dictateTest(path) } }
        if let path = UserDefaults.standard.string(forKey: "transcribeTest") { Task { await transcribeTest(path) } }
        if UserDefaults.standard.bool(forKey: "overlayDemo") { Task { await overlayDemo() } }
        let trials = UserDefaults.standard.integer(forKey: "selfTest")
        if trials > 0 { Task { await selfTest(trials) } }
    }

    private func handleAudioConfigurationChange(reason: String) {
        if current != nil {
            appLog.notice("Audio configuration changed during dictation (\(reason, privacy: .public)); rebuilding in-place")
            do {
                try capture.rebuildAndRestart(reason: reason)
            } catch {
                appLog.error("In-place rebuild failed: \(String(describing: error), privacy: .public)")
            }
            return
        }
        idleTask?.cancel(); idleTask = nil
        warmUntil = .distantPast
        capture.invalidate(reason: reason)
        scheduleAudioReconfigure(reason: reason, delayMS: 200, retries: [1200])
    }

    private func scheduleAudioReconfigure(reason: String, delayMS: Int, retries: [Int] = []) {
        reconfigureTask?.cancel()
        reconfigureTask = Task { [weak self] in
            let delays = [delayMS] + retries
            for (index, waitMS) in delays.enumerated() {
                do { try await Task.sleep(for: .milliseconds(waitMS)) } catch { return }
                guard let self, self.current == nil, self.micGranted else { return }
                do {
                    try self.capture.prepare()
                    self.setupFailed = false
                    let wasErrorStatus = !self.ready || self.status.hasPrefix("Microphone setup failed")
                        || self.status.hasPrefix("Bluetooth") || self.status.hasPrefix("No audio")
                        || self.status.hasPrefix("Start failed")
                    if !self.poolStarted && !self.measureOnly { self.pool.start(); self.poolStarted = true }
                    self.ready = true
                    if wasErrorStatus { self.status = self.idleStatus }
                    self.appLog.notice("Audio capture reconfigured (\(reason, privacy: .public))")
                    return
                } catch AudioCapture.CaptureError.bluetoothInput {
                    self.setupFailed = true
                    self.ready = false
                    self.status = "Bluetooth mic ignored. Switch to a built-in or USB mic."
                    self.appLog.notice("Audio reconfigure paused: Bluetooth input active")
                    return
                } catch {
                    self.appLog.error("Audio reconfigure attempt \(index + 1) failed (\(reason, privacy: .public)): \(String(describing: error), privacy: .public)")
                    if index == delays.count - 1 {
                        self.setupFailed = true
                        self.ready = false
                        self.status = "Microphone setup failed: \(error.localizedDescription)"
                    }
                }
            }
        }
    }

    /// While the mic runs between dictations, keep only the last half second, and pause it once
    /// the warm period is over.
    private func startIdleTrim() {
        guard idleTask == nil else { return }
        idleTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard current == nil else { continue }
                capture.trimIdle()
                if Date() >= warmUntil { capture.pause(); break }
            }
            idleTask = nil
        }
    }
    private func settleMic() {
        guard current == nil, capture.running else { return }
        if Date() >= warmUntil { capture.pause() } else { startIdleTrim() }
    }

    /// Key-down path. Capture starts first; nothing that can block (Accessibility IPC, actor hops,
    /// session handoff) runs before it.
    func keyDown(_ edge: KeyEdge?) {
        guard ready, current == nil else { return }
        reconfigureTask?.cancel(); reconfigureTask = nil
        keyHost = edge?.tapHost ?? mach_absolute_time()
        eventToTapMS = edge?.eventToTapMS
        let wasRunning = capture.running && capture.isConfigurationStale() == nil
        do { try capture.start() } catch { status = "Start failed: \(error.localizedDescription)"; return }
        capture.beginDictation(keepPreRoll: wasRunning)
        startReturnMS = Self.ms(since: keyHost)
        recording = true
        let dictation = Dictation(preRolled: wasRunning, options: pool.options)
        current = dictation
        updateBusy()
        overlay.show()
        telemetry.signposter.emitEvent("CaptureStarted")
        if !measureOnly {
            status = "Listening…"
            dictation.sendTask = Task {
                var session: GeminiTranscriber?
                do {
                    for await chunk in dictation.chunks {
                        try Task.checkCancellation()
                        if session == nil {
                            let taken = await pool.take(for: dictation.options)
                            if Task.isCancelled || dictation.cancelled {
                                taken.ready.cancel()
                                await taken.session.cancel()
                                throw CancellationError()
                            }
                            dictation.session = taken.session; dictation.wasWarm = taken.wasWarm
                            try await taken.ready.value
                            try await taken.session.begin()
                            session = taken.session
                        }
                        try await session!.send(pcm: chunk)
                    }
                } catch {
                    if !(error is CancellationError) && !dictation.cancelled {
                        dictation.streamBroken = true
                    }
                    throw error
                }
            }
        } else { status = "Measuring • audio discarded" }
        drainTask = Task {
            var watchdog = StallWatchdog(initialCallbacks: capture.callbacks, nowSeconds: ProcessInfo.processInfo.systemUptime)
            var loggedExhausted = false
            while !Task.isCancelled {
                let pcm = capture.drainPCM16()
                if !measureOnly { dictation.pump(pcm) }
                switch watchdog.tick(callbacks: capture.callbacks, nowSeconds: ProcessInfo.processInfo.systemUptime) {
                case .ok:
                    if watchdog.sawAudio { dictation.receivedCallbacks = true }
                case .recover(let attempt):
                    capture.resetLevel()
                    appLog.error("Audio capture stalled (0 callbacks for 400ms, attempt \(attempt)); rebuilding engine")
                    do {
                        try capture.rebuildAndRestart(reason: "stall watchdog attempt \(attempt)")
                        watchdog.noteRestarted(callbacks: capture.callbacks, nowSeconds: ProcessInfo.processInfo.systemUptime)
                    } catch {
                        appLog.error("Stall recovery failed: \(String(describing: error), privacy: .public)")
                    }
                case .exhausted:
                    capture.resetLevel()
                    if !loggedExhausted {
                        loggedExhausted = true
                        appLog.error("Audio capture stalled after max recovery attempts")
                    }
                }
                dictation.peak = max(dictation.peak, capture.level)
                overlay.model.push(capture.level)
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    /// Ends the recording. The mic stays warm (if enabled) for the next dictation.
    private func stopRecording() {
        drainTask?.cancel(); drainTask = nil
        if let current, !measureOnly {
            current.pump(capture.drainPCM16(final: true), flush: true)
            current.finishSending()
        }
        current = nil; recording = false
        updateBusy()
        if measureOnly || !warmMic || selfTesting { warmUntil = .distantPast; capture.pause() }
        else { warmUntil = Date().addingTimeInterval(Self.warmSeconds); settleMic() }
    }

    func keyUp(_ edge: KeyEdge?) {
        guard let dictation = current else { return }
        let releaseHost = edge?.tapHost ?? mach_absolute_time()
        let first = capture.firstHost
        let callbackCount = capture.callbacks
        stopRecording()
        appLog.notice("Dictation ended: callbacks=\(callbackCount) received=\(dictation.receivedCallbacks) bytes=\(dictation.audio.count) skipped=\(dictation.skippedSilenceBytes) peak=\(dictation.peak, format: .fixed(precision: 3))")
        var trial = Trial(source: edge != nil ? "key" : selfTesting ? "selftest" : "manual",
                          condition: dictation.preRolled ? "warm-mic" : used ? "paused" : "cold", sampleRate: capture.sampleRate,
                          eventToTapMS: eventToTapMS, startReturnMS: startReturnMS,
                          firstCallbackMS: !dictation.preRolled && first >= keyHost && first != 0 ? AVAudioTime.seconds(forHostTime: first - keyHost) * 1000 : nil,
                          droppedFrames: capture.dropped)
        used = true
        guard !measureOnly else { log(trial); status = "Saved capture timing"; overlay.hide(); return }
        if !dictation.receivedCallbacks && Date().timeIntervalSince(dictation.startedAt) >= 0.45 {
            dictation.discard()
            overlay.hide()
            status = "No audio from microphone — reconnecting"
            capture.invalidate(reason: "zero callbacks during dictation")
            scheduleAudioReconfigure(reason: "zero callbacks", delayMS: 200, retries: [1000])
            return
        }
        // Tap-tap with nothing said: don't wait on a server that has nothing to transcribe.
        // The former 350 ms cutoff included 180 ms of recording after release.
        if Date().timeIntervalSince(dictation.startedAt) < 0.17 || !dictation.hasSustainedAudio {
            dictation.discard()
            overlay.hide()
            status = "Nothing heard"
            return
        }
        finishingDictations.append(dictation)
        updateBusy()
        status = "Transcribing…"
        overlay.model.phase = .transcribing("Transcribing…")
        let vocabulary = vocabulary
        let audio = dictation.audio
        let audioSeconds = Double(audio.count) / 32_000.0
        // Write-ahead journal: persist audio to disk BEFORE any network call so crashes,
        // reboots, or outages can never discard a recording.
        let journalEntry = history.beginPending(audio: audio, durationSeconds: audioSeconds)
        dictation.journalID = journalEntry?.id
        let endgameEnabled = endgameBackupEnabled
        let primaryStreamHealthy = !dictation.streamBroken
        let livePolicy = FinalizationPolicy.live(audioBytes: audio.count)
        let sendTask = dictation.sendTask
        Task {
            var outcome: TranscriptionOutcome?
            var failureReason = "Connection or server error"
            do {
                outcome = try await router.transcribe(
                    audio: audio,
                    options: dictation.options,
                    endgameEnabled: endgameEnabled,
                    hedgeDelaySeconds: Self.hedgeDelaySeconds,
                    primaryStreamHealthy: primaryStreamHealthy,
                    primaryLive: {
                        try await Self.deadline(livePolicy.maxSeconds + 4.0, onTimeout: {
                            Task { await dictation.session?.cancel() }
                        }) {
                            try await sendTask?.value
                            guard let session = dictation.session else { throw GeminiError.protocolFailure }
                            dictation.releaseToFinishRequestMS = Self.ms(since: releaseHost)
                            return try await session.finish(policy: livePolicy).text
                        }
                    },
                    onCancelPrimary: {
                        Task { @MainActor in
                            sendTask?.cancel()
                            await dictation.session?.cancel()
                        }
                    },
                    onStatusChange: { [weak self] label in
                        Task { @MainActor [weak self] in
                            guard let self, self.finishingDictations.contains(where: { $0 === dictation }), !dictation.cancelled else { return }
                            self.status = label
                            if self.current == nil {
                                self.overlay.model.phase = .transcribing(label)
                            }
                        }
                    }
                )
            } catch {
                failureReason = Self.describeError(error)
                appLog.error("All transcription routes failed (\(failureReason, privacy: .public)) for \(audio.count) bytes (\(audioSeconds, format: .fixed(precision: 1))s)")
            }
            finishingDictations.removeAll { $0 === dictation }
            updateBusy()
            guard !dictation.cancelled else {
                if let id = dictation.journalID { history.discardPending(id) }
                if current == nil && !finishing { overlay.hide() }
                return
            }
            trial.cleanup = dictation.options.cleanup
            trial.warmSession = dictation.wasWarm
            trial.releaseToFinishRequestMS = dictation.releaseToFinishRequestMS
            trial.releaseToTextMS = Self.ms(since: releaseHost)
            if let outcome {
                trial.provider = outcome.provider.rawValue
                trial.hedged = outcome.hedged
                trial.fallback = outcome.fallback
                guard let cleaned = Transcript.cleaned(outcome.text) else {
                    if let id = dictation.journalID { history.discardPending(id) }
                    status = "Nothing heard"
                    if current == nil && !finishing {
                        if audioSeconds >= 2.5 { overlay.showError("Nothing transcribed", duration: 3.0) }
                        else { overlay.hide() }
                    }
                    log(trial)
                    return
                }
                guard dictation.options.language.accepts(cleaned) else {
                    if let id = dictation.journalID { history.discardPending(id) }
                    let message = dictation.options.language == .english ? "No clear English detected" : "No speech detected"
                    status = message
                    if current == nil && !finishing { overlay.showError(message, duration: 3.0) }
                    log(trial)
                    return
                }
                if current == nil && !finishing { overlay.hide() }
                let final = VocabularyEntry.apply(vocabulary, to: cleaned)
                if let id = dictation.journalID {
                    history.resolveFailed(id, with: final)
                } else {
                    history.add(final)
                }
                if skipInsert {
                    status = "Transcribed via \(outcome.provider.label) (insertion off)"
                } else {
                    let insertOutcome = Inserter.insert(final, into: nil)
                    if insertOutcome == "Inserted" { trial.releaseToPasteCommandMS = Self.ms(since: releaseHost) }
                    status = outcome.fallback && insertOutcome == "Inserted"
                        ? "Inserted via \(outcome.provider.label)"
                        : insertOutcome
                }
            } else {
                trial.fallback = true
                if let id = dictation.journalID {
                    history.markFailed(id, reason: failureReason)
                    status = "All backends offline — audio saved, auto-retrying"
                    if current == nil && !finishing { overlay.showError("Saved · Auto-retrying in background") }
                    scheduleSelfHealing(immediate: false)
                } else {
                    status = "Transcription failed. Check your connection."
                    if current == nil && !finishing { overlay.showError("Transcription failed") }
                }
            }
            log(trial)
        }
    }

    /// Probes the optional Endgame GPU backup server and updates router health accordingly.
    func refreshEndgameHealth() {
        guard !checkingEndgame else { return }
        checkingEndgame = true
        let client = endgame
        Task {
            let health = await client.checkHealth()
            endgameHealth = health
            checkingEndgame = false
            if health.ready {
                await router.markEndgameHealthy()
            } else {
                await router.markEndgameUnavailable()
            }
        }
    }

    /// Retries a saved failed/pending recording from History or the menu bar using the smart router.
    func retry(_ item: Transcript) {
        guard item.hasSavedAudio, !retryingIDs.contains(item.id) else { return }
        guard let audio = history.loadAudio(for: item) else {
            history.updateFailureReason(item.id, reason: "Saved recording file is missing")
            status = "Saved recording could not be loaded"
            return
        }
        retryingIDs.insert(item.id)
        status = "Retrying saved dictation…"
        let options = pool.options
        let vocabulary = vocabulary
        let endgameEnabled = endgameBackupEnabled
        Task {
            defer { retryingIDs.remove(item.id) }
            do {
                let outcome = try await router.transcribeSavedRecording(audio: audio, options: options, endgameEnabled: endgameEnabled)
                let final = VocabularyEntry.apply(vocabulary, to: outcome.text)
                if let resolved = history.resolveFailed(item.id, with: final) {
                    copy(resolved)
                    status = "Recovered via \(outcome.provider.label) & copied"
                }
            } catch {
                let reason = Self.describeError(error)
                history.updateFailureReason(item.id, reason: reason)
                appLog.error("Manual retry failed (\(reason, privacy: .public))")
                status = "Retry failed — audio still saved in History"
            }
        }
    }

    /// Continuous self-healing loop: whenever any saved recording exists in History (from a crash,
    /// reboot, or temporary outage), periodically checks Endgame & cloud and resolves them automatically.
    /// Stops completely when the queue is empty so idle CPU/network wakeups remain zero.
    private func scheduleSelfHealing(immediate: Bool) {
        guard !measureOnly else { return }
        if immediate {
            healingTask?.cancel(); healingTask = nil
        } else if healingTask != nil {
            return
        }
        healingTask = Task { [weak self] in
            var delaySeconds = immediate ? 3 : 10
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(delaySeconds)) } catch { return }
                guard let self else { return }
                let activeIDs = Set(self.finishingDictations.compactMap(\.journalID))
                let candidates = self.history.recoverableItems.filter { !activeIDs.contains($0.id) && !self.retryingIDs.contains($0.id) }
                guard !candidates.isEmpty else {
                    self.healingTask = nil
                    return
                }
                if self.endgameBackupEnabled {
                    let health = await self.endgame.checkHealth()
                    self.endgameHealth = health
                    if health.ready { await self.router.markEndgameHealthy() }
                    else { await self.router.markEndgameUnavailable() }
                }
                var recoveredAny = false
                for item in candidates.reversed() {
                    guard !Task.isCancelled else { return }
                    guard let audio = self.history.loadAudio(for: item) else {
                        self.history.updateFailureReason(item.id, reason: "Saved recording file is missing")
                        continue
                    }
                    self.retryingIDs.insert(item.id)
                    do {
                        let outcome = try await self.router.transcribeSavedRecording(
                            audio: audio,
                            options: self.pool.options,
                            endgameEnabled: self.endgameBackupEnabled
                        )
                        let final = VocabularyEntry.apply(self.vocabulary, to: outcome.text)
                        if self.history.resolveFailed(item.id, with: final) != nil {
                            recoveredAny = true
                            self.appLog.notice("Self-healed saved dictation via \(outcome.provider.rawValue, privacy: .public)")
                        }
                    } catch {
                        let reason = Self.describeError(error)
                        self.history.updateFailureReason(item.id, reason: reason)
                        self.appLog.error("Self-heal attempt failed (\(reason, privacy: .public))")
                        self.retryingIDs.remove(item.id)
                        break   // Still offline — back off and retry later.
                    }
                    self.retryingIDs.remove(item.id)
                }
                if recoveredAny {
                    self.status = "Recovered saved dictation in History"
                    if self.current == nil && !self.finishing {
                        self.overlay.showInfo("Recovered saved dictation")
                    }
                    delaySeconds = 5
                } else {
                    delaySeconds = min(60, max(15, delaySeconds * 2))
                }
            }
            self?.healingTask = nil
        }
    }

    private static func describeError(_ error: Error) -> String {
        if let backup = error as? BackupError {
            return backup.localizedDescription
        }
        if let gemini = error as? GeminiError {
            switch gemini {
            case .credentials: return "API key unavailable"
            case .token(let code): return "Auth token failed (HTTP \(code))"
            case .protocolFailure: return "Unexpected server response"
            case .timeout: return "Timed out waiting for Gemini"
            case .closed: return "Connection closed by server"
            }
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost: return "No internet connection"
            case NSURLErrorTimedOut: return "Network request timed out"
            default: return "Network error (\(ns.code))"
            }
        }
        return "Transcription error (\(ns.code))"
    }

    /// The next key, combination, or lone modifier pressed becomes the push-to-talk hotkey. Esc cancels.
    func changeHotkey() {
        guard !recording else { return }
        recordingHotkey = true
        status = "Press the new hotkey (Esc cancels)"
        hotkey.record { [weak self] binding in
            guard let self else { return }
            recordingHotkey = false
            if let binding {
                hotkeyName = binding.name
                guard ready else { status = "Hotkey set to \(binding.name). Set up the microphone to dictate."; return }
                status = !binding.isModifier && !hotkey.canSwallow
                    ? idleStatus + ". Grant Accessibility so it stops typing into apps."
                    : idleStatus
            } else { status = idleStatus }
        }
    }
    func cancelHotkeyChange() { hotkey.cancelRecording() }

    /// The overlay's X or Escape: drop the recording and anything still transcribing.
    func cancel() {
        if let current { stopRecording(); current.discard() }
        for dictation in finishingDictations {
            if let id = dictation.journalID { history.discardPending(id) }
            dictation.discard()
        }
        finishingDictations.removeAll()
        updateBusy()
        overlay.hide()
        status = "Cancelled"
    }

    /// Fallback: a fresh session fed the whole recording, so a dead stream does not lose the dictation.
    private static func replay(_ audio: Data, on session: GeminiTranscriber, policy: FinalizationPolicy? = nil) async throws -> String {
        try await session.connect()
        try await session.begin()
        var offset = 0
        while offset < audio.count {
            let end = min(offset + 32_000, audio.count)   // 1 s per message
            try await session.send(pcm: audio.subdata(in: offset..<end)); offset = end
        }
        return try await session.finish(policy: policy ?? FinalizationPolicy.replay(audioBytes: audio.count)).text
    }

    /// Seconds before starting the Endgame GPU backup in parallel to race a slow primary response.
    static let hedgeDelaySeconds = 1.0
    static let streamSeconds = 6.0
    static let replaySeconds = 12.0

    /// Returns `work`'s result, or throws `.timeout` after `seconds` without waiting for `work` to
    /// notice: some network awaits don't respond to task cancellation, so `onTimeout` closes them.
    private static func deadline<T: Sendable>(_ seconds: Double, onTimeout: @escaping @MainActor () -> Void,
                                              _ work: @escaping @MainActor () async throws -> T) async throws -> T {
        let once = DeadlineOnce()
        return try await withCheckedThrowingContinuation { continuation in
            let worker = Task { @MainActor in
                do { let value = try await work(); if !once.done { once.done = true; continuation.resume(returning: value) } }
                catch { if !once.done { once.done = true; continuation.resume(throwing: error) } }
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(seconds))
                guard !once.done else { return }
                once.done = true; worker.cancel(); onTimeout()
                continuation.resume(throwing: GeminiError.timeout)
            }
        }
    }

    /// Opens a fresh copy of the app, then quits this one.
    static func relaunch() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 0.5; /usr/bin/open -n \"$0\"", Bundle.main.bundlePath]
        try? task.run()
        NSApplication.shared.terminate(nil)
    }

    private func log(_ trial: Trial) {
        do { try telemetry.record(trial) } catch { status = "Log failed: \(error)" }
    }

    /// `-selfTest N`: N start/stop cycles through the same path as the hotkey, then quit.
    /// The first cycle after launch is the "cold" condition.
    private func selfTest(_ count: Int) async {
        selfTesting = true
        try? await Task.sleep(for: .seconds(1))
        for _ in 0..<count {
            keyDown(nil)
            try? await Task.sleep(for: .milliseconds(800))
            keyUp(nil)
            while finishing { try? await Task.sleep(for: .milliseconds(50)) }
            try? await Task.sleep(for: .milliseconds(400))
        }
        NSApplication.shared.terminate(nil)
    }

    /// `-dictateTest file.wav -dictateIdles "0,60"`: the full real path. For each idle gap: wait, start
    /// dictation, play the file out of the speakers so the real mic hears it, stop, insert into the
    /// frontmost app. Results go to stderr and the timing log.
    private func dictateTest(_ path: String) async {
        let idles = (UserDefaults.standard.string(forKey: "dictateIdles") ?? "0").split(separator: ",").compactMap { Double($0) }
        guard let sound = NSSound(contentsOfFile: path, byReference: true) else { trace("cannot load \(path)"); return }
        selfTesting = true
        for idle in idles {
            trace("— idle \(Int(idle)) s, then dictate")
            try? await Task.sleep(for: .seconds(max(idle, 1)))
            keyDown(nil)
            try? await Task.sleep(for: .milliseconds(300))
            sound.play()
            try? await Task.sleep(for: .seconds(sound.duration + 0.8))
            keyUp(nil)
            while finishing { try? await Task.sleep(for: .milliseconds(50)) }
            trace("result: \(status)")
        }
        NSApplication.shared.terminate(nil)
    }

    /// `-transcribeTest file.wav`: 16 kHz mono PCM16 WAV through the warm-session path
    /// (idle 3 s after connecting, like a real keypress), then the replay path. Prints results and quits.
    private func transcribeTest(_ path: String) async {
        guard let wav = FileManager.default.contents(atPath: path), wav.count > 44 else { trace("cannot read \(path)"); return }
        // Find the "data" chunk; `say` and afconvert write extra chunks before it.
        guard let marker = wav.range(of: Data("data".utf8)) else { trace("no data chunk"); return }
        let pcm = wav.subdata(in: (marker.upperBound + 4)..<wav.count)
        let session = GeminiTranscriber(options: pool.options)
        let started = Date()
        do {
            try await session.connect(); trace("connected in \(Int(Date().timeIntervalSince(started) * 1000)) ms; idling 3 s")
            try await Task.sleep(for: .seconds(3))
            try await session.begin()
            var offset = 0
            while offset < pcm.count {   // real-time pace, 20 ms chunks
                let end = min(offset + 640, pcm.count)
                try await session.send(pcm: pcm.subdata(in: offset..<end)); offset = end
                try await Task.sleep(for: .milliseconds(20))
            }
            let release = Date()
            let text = try await session.finish().text
            trace("STREAM OK in \(Int(Date().timeIntervalSince(release) * 1000)) ms: \(text)")
        } catch { trace("STREAM FAILED: \(error)") }
        let replayStart = Date()
        do { let text = try await Self.replay(pcm, on: GeminiTranscriber(options: pool.options)); trace("REPLAY OK in \(Int(Date().timeIntervalSince(replayStart) * 1000)) ms: \(text)") }
        catch { trace("REPLAY FAILED: \(error)") }
        NSApplication.shared.terminate(nil)
    }

    /// `-overlayDemo YES`: shows the pill with a synthetic voice-like level for visual checks, then quits.
    private func overlayDemo() async {
        overlay.show()
        for tick in 0..<150 {
            let t = Double(tick) * 0.02
            overlay.model.push(Float(max(0, sin(t * 7) * 0.5 + sin(t * 2.3) * 0.4 + 0.2)))
            if tick == 110 { overlay.model.phase = .transcribing("Transcribing…") }
            try? await Task.sleep(for: .milliseconds(20))
        }
        overlay.hide()
        try? await Task.sleep(for: .milliseconds(300))
        NSApplication.shared.terminate(nil)
    }

    private static func ms(since host: UInt64) -> Double {
        let now = mach_absolute_time()
        return now > host ? AVAudioTime.seconds(forHostTime: now - host) * 1000 : 0
    }
}

struct StallWatchdog {
    let stallThresholdSeconds: Double
    let maxAttempts: Int
    private(set) var attempts = 0
    private(set) var lastCallbacks: UInt64
    private(set) var lastProgressSeconds: Double
    private(set) var sawAudio = false
    enum Action: Equatable { case ok, recover(attempt: Int), exhausted }

    init(initialCallbacks: UInt64, nowSeconds: Double, stallThresholdSeconds: Double = 0.40, maxAttempts: Int = 2) {
        self.stallThresholdSeconds = stallThresholdSeconds
        self.maxAttempts = maxAttempts
        self.lastCallbacks = initialCallbacks
        self.lastProgressSeconds = nowSeconds
    }

    mutating func tick(callbacks: UInt64, nowSeconds: Double) -> Action {
        if callbacks > lastCallbacks {
            lastCallbacks = callbacks
            lastProgressSeconds = nowSeconds
            sawAudio = true
            return .ok
        }
        if nowSeconds - lastProgressSeconds + 1e-9 >= stallThresholdSeconds {
            if attempts < maxAttempts {
                attempts += 1
                lastProgressSeconds = nowSeconds
                return .recover(attempt: attempts)
            }
            return .exhausted
        }
        return .ok
    }

    mutating func noteRestarted(callbacks: UInt64, nowSeconds: Double) {
        lastCallbacks = callbacks
        lastProgressSeconds = nowSeconds
    }
}

@MainActor private final class DeadlineOnce { var done = false }

/// Local voice activity gate on 16 kHz mono PCM16 (32 kB/s).
/// Starts paused so silence and stray clicks never stream. Once sustained speech is detected
/// (4 active 10 ms windows out of 5), emits up to 500 ms of buffered pre-roll and streams normally.
/// After 3 seconds without sustained speech, pauses streaming and buffers locally until speech resumes.
struct SpeechGate {
    static let windowBytes = 320            // 10 ms = 160 Int16 samples
    static let preRollBytes = 16_000        // 500 ms rolling buffer while paused (exact multiple of windowBytes)
    static let silencePauseWindows = 300    // 3.0 s without sustained speech before pausing
    // RMS of 128 in signed PCM16 is about −48 dBFS.
    private static let energyThreshold: Int64 = 160 * 128 * 128

    private(set) var active = false
    private(set) var hasSustainedAudio = false
    private(set) var skippedBytes = 0
    private var tail = Data()
    private var preRoll = [UInt8](repeating: 0, count: preRollBytes)
    private var preRollWrite = 0
    private var preRollCount = 0
    private var recentActivity: UInt8 = 0
    private var quietWindows = 0

    mutating func push(_ pcm: Data) -> (emit: Data, flushNow: Bool) {
        guard !pcm.isEmpty else { return (Data(), false) }
        tail.append(pcm)
        var emitted = Data()
        var flushNow = false
        var offset = 0
        let count = tail.count

        while offset + Self.windowBytes <= count {
            var energy: Int64 = 0
            tail.withUnsafeBytes { raw in
                for i in 0..<160 {
                    let sample = Int64(raw.loadUnaligned(fromByteOffset: offset + i * 2, as: Int16.self))
                    energy += sample * sample
                }
            }
            let start = tail.startIndex + offset
            let window = tail[start..<(start + Self.windowBytes)]
            offset += Self.windowBytes

            recentActivity = (recentActivity << 1) & 0b11111
            if energy >= Self.energyThreshold { recentActivity |= 1 }
            let speech = recentActivity.nonzeroBitCount >= 4

            if active {
                emitted.append(window)
                if speech {
                    quietWindows = 0
                } else {
                    quietWindows += 1
                    if quietWindows >= Self.silencePauseWindows {
                        active = false
                        quietWindows = 0
                        preRollWrite = 0
                        preRollCount = 0
                        flushNow = true
                    }
                }
            } else {
                if preRollCount == Self.preRollBytes {
                    skippedBytes += Self.windowBytes
                }
                window.copyBytes(to: &preRoll[preRollWrite], count: Self.windowBytes)
                preRollWrite = (preRollWrite + Self.windowBytes) % Self.preRollBytes
                preRollCount = min(Self.preRollBytes, preRollCount + Self.windowBytes)

                if speech {
                    active = true
                    hasSustainedAudio = true
                    quietWindows = 0
                    if preRollCount < Self.preRollBytes {
                        emitted.append(contentsOf: preRoll[0..<preRollCount])
                    } else {
                        emitted.append(contentsOf: preRoll[preRollWrite..<Self.preRollBytes])
                        emitted.append(contentsOf: preRoll[0..<preRollWrite])
                    }
                    preRollWrite = 0
                    preRollCount = 0
                }
            }
        }

        if offset > 0 {
            tail = Data(tail.dropFirst(offset))
        }
        return (emitted, flushNow)
    }

    mutating func finish() -> Data {
        defer {
            tail.removeAll()
            preRollWrite = 0
            preRollCount = 0
        }
        if active {
            return tail
        } else {
            skippedBytes += preRollCount + tail.count
            return Data()
        }
    }
}

/// One press-to-release (or press-to-press) recording and its streaming session.
@MainActor final class Dictation {
    static let streamBatchBytes = 3_200   // 100 ms of 16 kHz mono PCM16
    let startedAt = Date()
    let options: RecognitionOptions
    let preRolled: Bool
    var session: GeminiTranscriber?
    var wasWarm: Bool?
    var sendTask: Task<Void, Error>?
    let chunks: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private var pending = Data()
    private var finishedSending = false
    /// 16 kHz PCM16 (32 kB/s) of streamed audio only (skipped silence omitted), kept for replay if streaming fails.
    private(set) var audio = Data()
    private var gate = SpeechGate()
    var hasSustainedAudio: Bool { gate.hasSustainedAudio }
    var isStreamingPaused: Bool { !gate.active }
    var skippedSilenceBytes: Int { gate.skippedBytes }

    var peak: Float = 0
    var receivedCallbacks = false
    var streamBroken = false
    var journalID: Transcript.ID?
    var releaseToFinishRequestMS: Double?
    private(set) var cancelled = false

    init(preRolled: Bool, options: RecognitionOptions = .init()) {
        self.options = options
        self.preRolled = preRolled
        (self.chunks, self.continuation) = AsyncStream.makeStream(of: Data.self)
    }

    func pump(_ pcm: Data, flush: Bool = false) {
        guard !cancelled, !finishedSending else { return }
        var shouldFlush = flush
        if !pcm.isEmpty {
            let result = gate.push(pcm)
            if !result.emit.isEmpty {
                audio.append(result.emit)
                pending.append(result.emit)
            }
            if result.flushNow { shouldFlush = true }
        }
        if pending.count >= Self.streamBatchBytes || (shouldFlush && !pending.isEmpty) {
            continuation.yield(pending)
            pending.removeAll(keepingCapacity: true)
        }
    }

    func finishSending() {
        guard !finishedSending else { return }
        finishedSending = true
        let trailing = gate.finish()
        if !trailing.isEmpty && !cancelled {
            audio.append(trailing)
            pending.append(trailing)
        }
        if !pending.isEmpty && !cancelled {
            continuation.yield(pending)
            pending.removeAll()
        }
        continuation.finish()
    }

    func discard() {
        cancelled = true
        finishedSending = true
        pending.removeAll()
        continuation.finish()
        sendTask?.cancel()
        let session = session
        Task { await session?.cancel() }
    }
}
