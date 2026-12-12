import Testing
import Foundation
import AppKit
import AVFoundation
import CoreAudio
import CaptureRing
@testable import Computa
@Test func ringPreservesOrderAndReportsOverflow() {
    let ring = ring_create(4)!
    defer { ring_destroy(ring) }
    #expect(ring_callbacks(ring) == 0)
    let input: [Float] = [1,2,3,4,5]
    #expect(ring_write(ring, input, 0, 10) == 0)
    #expect(ring_callbacks(ring) == 0)
    #expect(ring_write(ring, input, 5, 42) == 4)
    #expect(ring_callbacks(ring) == 1)
    #expect(ring_dropped(ring) == 1)
    var output = [Float](repeating: 0, count: 3)
    #expect(ring_read(ring, &output, 3) == 3)
    #expect(output == [1,2,3])
    #expect(ring_write(ring, input, 3, 50) == 3)
    #expect(ring_callbacks(ring) == 2)
    var wrapped = [Float](repeating: 0, count: 4)
    #expect(ring_read(ring, &wrapped, 4) == 4)
    #expect(wrapped == [4,1,2,3])
    #expect(ring_first_host(ring) == 42)
    ring_reset(ring)
    #expect(ring_first_host(ring) == 0)
    #expect(ring_callbacks(ring) == 0)
}
@Test func distribution() {
    #expect(Statistics.percentile([], 0.5) == nil)
    #expect(Statistics.percentile(Array(1...20).map(Double.init), 0.9) == 19)
}
@Test func resamplerConverts48kTo16kPCM16() {
    let resampler = Resampler(inputRate: 48_000)!
    // 1 s of a 440 Hz sine at half scale, fed in 20 ms chunks like the drain loop.
    let sine = (0..<48_000).map { Float(0.5 * sin(2 * Double.pi * 440 * Double($0) / 48_000)) }
    var out = Data()
    for start in stride(from: 0, to: sine.count, by: 960) { out.append(resampler.convert(Array(sine[start..<min(start + 960, sine.count)]))) }
    out.append(resampler.flush())
    let samples = out.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
    #expect(abs(samples.count - 16_000) <= 64)
    let peak = samples.map { abs(Int($0)) }.max() ?? 0
    #expect(peak > 15_000 && peak < 18_000)   // ≈ 0.5 × 32767
}
@Test func vocabularyReplacesMishearingsAndFixesCase() {
    let entries = VocabularyEntry.parse("Computa: computer\nGhostty: Ghosty, ghost tea, Ghostwriter\n\nAPI")
    #expect(entries.count == 3)
    #expect(VocabularyEntry.apply(entries, to: "Open computer and start dictating into Ghosty.") == "Open Computa and start dictating into Ghostty.")
    #expect(VocabularyEntry.apply(entries, to: "use the api in ghost tea") == "use the API in Ghostty")
    // Whole words only: no replacement inside other words.
    #expect(VocabularyEntry.apply(entries, to: "computers and Ghostwriters") == "computers and Ghostwriters")
}
@Test func resamplerConverts44_1kTo16kPCM16() {
    let resampler = Resampler(inputRate: 44_100)!
    let sine = (0..<44_100).map { Float(0.5 * sin(2 * Double.pi * 440 * Double($0) / 44_100)) }
    var out = Data()
    for start in stride(from: 0, to: sine.count, by: 882) { out.append(resampler.convert(Array(sine[start..<min(start + 882, sine.count)]))) }
    out.append(resampler.flush())
    let samples = out.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
    #expect(abs(samples.count - 16_000) <= 64)
    let peak = samples.map { abs(Int($0)) }.max() ?? 0
    #expect(peak > 15_000 && peak < 18_000)
}
@Test func audioCaptureStalenessDetection() {
    let live44k = InputDeviceSnapshot(deviceID: 100, sampleRate: 44_100, transport: kAudioDeviceTransportTypeUSB, isAlive: true, name: "USB Mic")
    #expect(AudioCapture.stalenessReason(boundDeviceID: 100, boundNominalRate: 44_100, boundEngineRate: 44_100, engineInputRate: 44_100, engineChannels: 1, needsRebuild: false, sinkPrepared: true, live: live44k) == nil)
    let live48k = InputDeviceSnapshot(deviceID: 100, sampleRate: 48_000, transport: kAudioDeviceTransportTypeUSB, isAlive: true, name: "USB Mic")
    #expect(AudioCapture.stalenessReason(boundDeviceID: 100, boundNominalRate: 44_100, boundEngineRate: 44_100, engineInputRate: 44_100, engineChannels: 1, needsRebuild: false, sinkPrepared: true, live: live48k) != nil)
    let otherDevice = InputDeviceSnapshot(deviceID: 200, sampleRate: 44_100, transport: kAudioDeviceTransportTypeBuiltIn, isAlive: true, name: "Built-in")
    #expect(AudioCapture.stalenessReason(boundDeviceID: 100, boundNominalRate: 44_100, boundEngineRate: 44_100, engineInputRate: 44_100, engineChannels: 1, needsRebuild: false, sinkPrepared: true, live: otherDevice) != nil)
    let offline = InputDeviceSnapshot(deviceID: 100, sampleRate: 44_100, transport: kAudioDeviceTransportTypeUSB, isAlive: false, name: "USB Mic")
    #expect(AudioCapture.stalenessReason(boundDeviceID: 100, boundNominalRate: 44_100, boundEngineRate: 44_100, engineInputRate: 44_100, engineChannels: 1, needsRebuild: false, sinkPrepared: true, live: offline) != nil)
    #expect(AudioCapture.stalenessReason(boundDeviceID: 100, boundNominalRate: 44_100, boundEngineRate: 44_100, engineInputRate: 44_100, engineChannels: 1, needsRebuild: true, sinkPrepared: true, live: live44k) != nil)
    #expect(AudioCapture.stalenessReason(boundDeviceID: 100, boundNominalRate: 44_100, boundEngineRate: 44_100, engineInputRate: 44_100, engineChannels: 1, needsRebuild: false, sinkPrepared: false, live: live44k) != nil)
    #expect(AudioCapture.stalenessReason(boundDeviceID: 100, boundNominalRate: 44_100, boundEngineRate: 44_100, engineInputRate: 48_000, engineChannels: 1, needsRebuild: false, sinkPrepared: true, live: live44k) != nil)
    #expect(AudioCapture.stalenessReason(boundDeviceID: 100, boundNominalRate: 44_100, boundEngineRate: 44_100, engineInputRate: 44_100, engineChannels: 0, needsRebuild: false, sinkPrepared: true, live: live44k) != nil)
}
@Test func stallWatchdogRecoversAndBoundsAttempts() {
    var watchdog = StallWatchdog(initialCallbacks: 0, nowSeconds: 10.0)
    #expect(watchdog.tick(callbacks: 0, nowSeconds: 10.2) == .ok)
    #expect(watchdog.tick(callbacks: 0, nowSeconds: 10.4) == .recover(attempt: 1))
    watchdog.noteRestarted(callbacks: 0, nowSeconds: 10.4)
    #expect(watchdog.tick(callbacks: 0, nowSeconds: 10.6) == .ok)
    #expect(watchdog.tick(callbacks: 0, nowSeconds: 10.8) == .recover(attempt: 2))
    watchdog.noteRestarted(callbacks: 0, nowSeconds: 10.8)
    #expect(watchdog.tick(callbacks: 0, nowSeconds: 11.2) == .exhausted)
    #expect(!watchdog.sawAudio)
    #expect(watchdog.tick(callbacks: 1, nowSeconds: 11.22) == .ok)
    #expect(watchdog.sawAudio)
}
@Test func warmPoolBackoffAndIdlePolicy() {
    #expect(GeminiWarmPool.retryDelay(failures: 0) == 0)
    #expect(GeminiWarmPool.retryDelay(failures: 1) == 5)
    #expect(GeminiWarmPool.retryDelay(failures: 2) == 10)
    #expect(GeminiWarmPool.retryDelay(failures: 3) == 20)
    #expect(GeminiWarmPool.retryDelay(failures: 4) == 40)
    #expect(GeminiWarmPool.retryDelay(failures: 5) == 60)
    #expect(GeminiWarmPool.retryDelay(failures: 10) == 60)

    let now = Date()
    #expect(GeminiWarmPool.shouldWarm(suspended: false, idleSeconds: 10, now: now, nextRetryAt: .distantPast))
    #expect(!GeminiWarmPool.shouldWarm(suspended: true, idleSeconds: 10, now: now, nextRetryAt: .distantPast))
    #expect(!GeminiWarmPool.shouldWarm(suspended: false, idleSeconds: GeminiWarmPool.idlePauseSeconds, now: now, nextRetryAt: .distantPast))
    #expect(!GeminiWarmPool.shouldWarm(suspended: false, idleSeconds: 10, now: now, nextRetryAt: now.addingTimeInterval(5)))
}
@Test func preRollPeakLevelDetectsShortBurst() {
    #expect(AudioCapture.peakLevel(of: [], sampleRate: 48_000) == 0)
    let silence = [Float](repeating: 0, count: 24_000)
    #expect(AudioCapture.peakLevel(of: silence, sampleRate: 48_000) == 0)
    var burst = silence
    // 100 ms tone at amplitude 0.1 inside 500 ms of silence
    for i in 0..<4_800 {
        burst[i] = Float(0.1 * sin(2 * Double.pi * 440 * Double(i) / 48_000))
    }
    let level = AudioCapture.peakLevel(of: burst, sampleRate: 48_000)
    #expect(level > 0.5)
}
@Test @MainActor func dictationBatchesAndFlushesStream() async {
    let dictation = Dictation(preRolled: false)
    let chunk = Data(repeating: 0x2A, count: 640)
    for _ in 0..<6 { dictation.pump(chunk) }   // 3840 bytes -> 1 full 3200-byte batch + 640 pending
    dictation.finishSending()
    var received: [Data] = []
    for await part in dictation.chunks { received.append(part) }
    #expect(received.count == 2)
    #expect(received[0].count == 3_200)
    #expect(received[1].count == 640)
    #expect(dictation.audio.count == 3_840)
}
@Test func inserterFiltersHeavyAndPromisedTypes() {
    let jpeg = NSPasteboard.PasteboardType("public.jpeg")
    let dyn = NSPasteboard.PasteboardType("dyn.ah62d4rv4ge80c6x")
    let promised = NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-url")
    let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    let filtered = Inserter.typesToSnapshot(from: [.tiff, .png, dyn, promised, transient, .html, .string])
    #expect(!filtered.contains(.tiff))
    #expect(!filtered.contains(dyn))
    #expect(!filtered.contains(promised))
    #expect(!filtered.contains(transient))
    #expect(filtered == [.string, .html, .png])

    let tiffOnly = Inserter.typesToSnapshot(from: [.tiff, jpeg])
    #expect(!tiffOnly.contains(.tiff))
    #expect(tiffOnly == [jpeg])

    let justTiff = Inserter.typesToSnapshot(from: [.tiff, .string])
    #expect(justTiff == [.string, .tiff])
}
@Test func blankTranscriptsAreRejected() {
    for blank in ["", " ", "   ", "\n", "\r\n", " \n\t ", "\u{00A0}", "\u{200B}", "\u{FEFF}\n", "\u{2028}"] {
        #expect(Transcript.cleaned(blank) == nil)
    }
    #expect(Transcript.cleaned(" \n Hello there.\n") == "Hello there.")
    #expect(Transcript.cleaned("\u{200B}ok\u{200B} ") == "ok")
    #expect(Transcript.cleaned("?") == "?")
}
@Test @MainActor func historyKeepsOrderAndSurvivesRelaunch() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("computa-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("transcripts.jsonl")
    let history = TranscriptHistory(url: url)
    history.add("first"); history.add(" \n "); history.add("second\nline "); history.add("third")
    #expect(history.items.map(\.text) == ["third", "second\nline", "first"])
    #expect(history.items[1].preview() == "second line")
    #expect(!history.storageProblem)
    #expect(TranscriptHistory(url: url).items == history.items)
    #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)

    // A write cut short must not damage its neighbours.
    let handle = try FileHandle(forWritingTo: url)
    try handle.seekToEnd(); try handle.write(contentsOf: Data("{\"id\":\"".utf8)); try handle.close()
    let reopened = TranscriptHistory(url: url)
    reopened.add("fourth")
    #expect(TranscriptHistory(url: url).items.map(\.text) == ["fourth", "third", "second\nline", "first"])

    reopened.delete(reopened.items[0].id)
    #expect(TranscriptHistory(url: url).items.map(\.text) == ["third", "second\nline", "first"])
    reopened.clear()
    #expect(TranscriptHistory(url: url).items.isEmpty)
}

@Test @MainActor func historyLimitsExistingAndNewTranscriptsOnDisk() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("computa-test-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent("transcripts.jsonl")
    let limit = TranscriptHistory.limit
    let encoder = JSONEncoder()
    var data = Data()
    for index in 0..<(limit + 2) {
        data.append(try encoder.encode(Transcript(id: UUID(), date: .now, text: String(index))))
        data.append(10)
    }
    try data.write(to: url)

    let history = TranscriptHistory(url: url)
    func checkHistory(oldest: Int) throws {
        let lines = try Data(contentsOf: url).split(separator: 10)
        let saved = try lines.map { try JSONDecoder().decode(Transcript.self, from: $0) }
        #expect(saved.map(\.text) == (oldest..<(oldest + limit)).map(String.init))
        #expect(history.items == Array(saved.reversed()))
        #expect(!history.storageProblem)
    }
    try checkHistory(oldest: 2)
    history.add(" ")
    try checkHistory(oldest: 2)
    history.add(String(limit + 2))
    try checkHistory(oldest: 3)
    #expect(TranscriptHistory(url: url).items == history.items)
}

@Test @MainActor func clipboardRequiresCompletePublicSnapshot() throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.clearContents()
    #expect(Inserter.snapshot(board) != nil)
    for name in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"] {
        board.clearContents()
        board.setString("private", forType: .string)
        board.setData(Data(), forType: .init(name))
        #expect(Inserter.snapshot(board) == nil)
        #expect(board.string(forType: .string) == "private")
    }
    board.clearContents()
    let items = ["one", "two"].map { text in
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        return item
    }
    #expect(board.writeObjects(items))
    #expect(Inserter.snapshot(board, maxTotalBytes: 5) == nil)
    #expect(Inserter.snapshot(board)?.count == 2)
    #expect(board.pasteboardItems?.count == 2)
}

@Test @MainActor func lockingDoesNotCancelClaimedSessions() async throws {
    let pool = GeminiWarmPool { _ in try Task.checkCancellation() }
    let first = await pool.take()
    let second = Task { await pool.take() }
    await Task.yield()
    pool.setSuspended(true)
    let claimed = await second.value
    try await first.ready.value
    try await claimed.ready.value
    #expect(first.session !== claimed.session)
    #expect(!first.ready.isCancelled)
    #expect(!claimed.ready.isCancelled)
}

@Test func englishDictationRejectsForeignGuesses() {
    #expect(DictationLanguage.english.transcriptionConfig["languageCodes"] == ["en-US"])
    #expect(DictationLanguage.automatic.transcriptionConfig.isEmpty)
    for text in ["。", "।", "नमस्ते", "こんにちは", "你好", "Hello 世界", "ありがとうございます。", "Esta es una frase escrita completamente en español."] {
        #expect(!DictationLanguage.english.accepts(text))
        #expect(DictationLanguage.automatic.accepts(text))
    }
    for text in ["Yes", "No.", "Hello!", "OK", "Computa", "Stop", "Thanks", "123", "Please meet José at the café.", "Let’s go with Quill."] {
        #expect(DictationLanguage.english.accepts(text))
    }
}

@Test @MainActor func languageChangeReplacesOnlyIdleSession() async throws {
    let pool = GeminiWarmPool { _ in try Task.checkCancellation() }
    let first = await pool.take()
    pool.options.language = .automatic
    let second = await pool.take()
    pool.options.language = .english
    let third = await pool.take()
    pool.setSuspended(true)
    #expect(first.session.options.language == .english)
    #expect(second.session.options.language == .automatic)
    #expect(third.session.options.language == .english)
    for task in [first.ready, second.ready, third.ready] { try await task.value }
}

@Test func recognitionHintsSuggestSpellingsWithoutChangingFinishedText() {
    let hints = RecognitionOptions.parseHints(" wassup, , WASSUP, Ghostty ")
    #expect(hints == ["wassup", "Ghostty"])
    #expect(RecognitionOptions().transcriptionConfig["customVocabulary"] == nil)
    let options = RecognitionOptions(hints: hints)
    #expect(options.transcriptionConfig["customVocabulary"] == hints)
    #expect(options.transcriptionConfig["languageCodes"] == ["en-US"])
    #expect(RecognitionOptions(language: .automatic, hints: hints).transcriptionConfig == ["customVocabulary": hints])
    #expect(options.language.accepts("wassup wassup wassup"))
    #expect(options.language.accepts("What's up with the server?"))
}

@Test @MainActor func changingHintsRefreshesTheNextSession() async throws {
    let pool = GeminiWarmPool { _ in try Task.checkCancellation() }
    let first = await pool.take()
    pool.options.hints = ["wassup"]
    let second = await pool.take()
    pool.options.hints = []
    let third = await pool.take()
    pool.setSuspended(true)
    #expect(first.session.options.hints.isEmpty)
    #expect(second.session.options.hints == ["wassup"])
    #expect(third.session.options.hints.isEmpty)
    for task in [first.ready, second.ready, third.ready] { try await task.value }
}
