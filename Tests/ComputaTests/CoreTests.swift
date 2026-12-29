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
    #expect(options.transcriptionConfig["customVocabulary"] as? [String] == hints)
    #expect(options.transcriptionConfig["languageCodes"] as? [String] == ["en-US"])
    #expect(RecognitionOptions(language: .automatic, hints: hints).transcriptionConfig as? [String: [String]] == ["customVocabulary": hints])
    #expect(options.language.accepts("wassup wassup wassup"))
    #expect(options.language.accepts("What's up with the server?"))
}

@Test func cleanupAddsOnlySmartModeToExistingConfig() throws {
    for language in [DictationLanguage.english, .automatic] {
        for hints in [[], ["wassup"]] {
            var options = RecognitionOptions(language: language, hints: hints)
            let original = options.transcriptionConfig
            #expect(original["mode"] == nil)
            options.cleanup = true
            let data = try JSONSerialization.data(withJSONObject: options.transcriptionConfig)
            var request = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(request.removeValue(forKey: "mode") as? String == "SMART")
            #expect(NSDictionary(dictionary: original).isEqual(to: request))
        }
    }
}

@Test @MainActor func cleanupAppliesToNextRecordingAndStaysWithReplay() async throws {
    let pool = GeminiWarmPool { _ in try Task.checkCancellation() }
    let first = await pool.take()
    pool.options.cleanup = true
    let dictation = Dictation(preRolled: false, options: pool.options)
    let second = await pool.take(for: dictation.options)
    pool.options.cleanup = false
    let replay = GeminiTranscriber(options: dictation.options)
    let third = await pool.take()
    pool.setSuspended(true)
    #expect(!first.session.options.cleanup)
    #expect(second.session.options.cleanup)
    #expect(replay.options.cleanup)
    #expect(!third.session.options.cleanup)
    for task in [first.ready, second.ready, third.ready] { try await task.value }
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

@Test @MainActor func silenceAndSeparatedClicksDoNotStartTranscription() {
    let dictation = Dictation(preRolled: true)
    let click = [Int16](repeating: 25000, count: 160).withUnsafeBytes { Data($0) }
    for _ in 0..<5 {
        dictation.pump(Data(count: 3200))
        dictation.pump(click)
    }
    dictation.finishSending()
    #expect(!dictation.hasSustainedAudio)
}

@Test @MainActor func shortSpeechAcrossUnevenChunksSurvivesOneQuietWindow() {
    let dictation = Dictation(preRolled: false)
    let voiced = [Int16](repeating: 500, count: 320).withUnsafeBytes { Data($0) }
    dictation.pump(voiced.prefix(222))
    dictation.pump(voiced.dropFirst(222))
    dictation.pump(Data(count: 320))
    #expect(!dictation.hasSustainedAudio)
    dictation.pump(voiced, flush: true)
    #expect(dictation.hasSustainedAudio)
}

@Test func emptyTurnRequiresServerEndAndNoWords() {
    let end: [String: Any] = ["voiceActivity": ["type": "ACTIVITY_END"]]
    for key in ["interimInputTranscription", "inputTranscription"] {
        var response = SpeechResponse()
        #expect(!response.awaitingFirstWordAfterEnd)
        response.observe(end)
        response.observe(["serverContent": [key: ["text": " "]]])
        #expect(response.awaitingFirstWordAfterEnd)
        response.observe(["serverContent": [key: ["text": "yes"]]])
        #expect(!response.awaitingFirstWordAfterEnd)
        response.observe(end)
        #expect(!response.awaitingFirstWordAfterEnd)
    }
}

@Test @MainActor func pureSilenceAndClicksYieldZeroStreamChunks() async {
    let dictation = Dictation(preRolled: false)
    let click = [Int16](repeating: 25_000, count: 160).withUnsafeBytes { Data($0) }
    for _ in 0..<40 {
        dictation.pump(Data(count: 3_200))
        dictation.pump(click)
    }
    dictation.finishSending()
    var received: [Data] = []
    for await part in dictation.chunks { received.append(part) }
    #expect(!dictation.hasSustainedAudio)
    #expect(received.isEmpty)
    #expect(dictation.audio.isEmpty)
    #expect(dictation.skippedSilenceBytes == 40 * (3_200 + 320))
}

@Test func speechGateSkipsLeadingSilenceAndKeepsHalfSecondPreRoll() {
    var gate = SpeechGate()
    // 2.0 s of quiet tagged windows (amplitude 10, below threshold 128), each uniquely numbered in sample 0.
    func taggedQuietWindow(_ id: Int16) -> Data {
        var samples = [Int16](repeating: 0, count: 160)
        samples[0] = id
        return samples.withUnsafeBytes { Data($0) }
    }
    func speechWindow(_ value: Int16) -> Data {
        [Int16](repeating: value, count: 160).withUnsafeBytes { Data($0) }
    }

    var emitted = Data()
    for i in Int16(1)...Int16(200) {
        let res = gate.push(taggedQuietWindow(i))
        #expect(res.emit.isEmpty)
        #expect(!gate.active)
    }
    // 4 active windows trigger speech; pre-roll must hold the last 46 quiet windows (155..200) + 4 speech windows = 50 windows (500 ms).
    for _ in 0..<4 {
        emitted.append(gate.push(speechWindow(500)).emit)
    }
    #expect(gate.active)
    #expect(gate.hasSustainedAudio)
    #expect(emitted.count == SpeechGate.preRollBytes)
    let firstKeptID = emitted.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: Int16.self) }
    #expect(firstKeptID == 155)
    let lastQuietID = emitted.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 45 * 320, as: Int16.self) }
    #expect(lastQuietID == 200)
    #expect(gate.skippedBytes == 154 * 320)
}

@Test @MainActor func silencePauseSkipsExtendedSilenceAndResumesWithPreRollWithoutDuplication() async {
    let dictation = Dictation(preRolled: false)
    let speech = [Int16](repeating: 600, count: 160).withUnsafeBytes { Data($0) }      // 10 ms speech
    let silence = Data(count: 320)                                                     // 10 ms silence
    let click = [Int16](repeating: 25_000, count: 160).withUnsafeBytes { Data($0) }    // 10 ms click

    // 1) 0.5 s of speech (50 windows)
    for _ in 0..<50 { dictation.pump(speech) }
    #expect(dictation.hasSustainedAudio)
    #expect(!dictation.isStreamingPaused)

    // 2) 6.0 s of silence with isolated clicks every 500 ms — must pause at ~3.0 s and ignore clicks.
    for i in 0..<600 {
        dictation.pump(i % 50 == 25 ? click : silence)
    }
    #expect(dictation.isStreamingPaused)

    // 3) 0.5 s of resumed speech (50 windows)
    for _ in 0..<50 { dictation.pump(speech) }
    #expect(!dictation.isStreamingPaused)

    // 4) 4.0 s of trailing silence — pauses again at ~3.0 s, final 1.0 s skipped when finishing while paused.
    for _ in 0..<400 { dictation.pump(silence) }
    #expect(dictation.isStreamingPaused)
    dictation.finishSending()

    var streamed = Data()
    for await part in dictation.chunks { streamed.append(part) }

    let totalInputBytes = (50 + 600 + 50 + 400) * 320
    #expect(streamed == dictation.audio)
    #expect(dictation.audio.count + dictation.skippedSilenceBytes == totalInputBytes)
    // Expect roughly 2.5 s skipped from the 6.0 s gap (3.0 s trailing + 0.5 s pre-roll streamed) + ~1.0 s from the 4.0 s tail = ~3.5 s (~112 KB).
    #expect(dictation.skippedSilenceBytes >= 105_000 && dictation.skippedSilenceBytes <= 118_000)
}

@Test func briefResumeAfterPauseDoesNotDuplicateAudio() {
    var gate = SpeechGate()
    let speech = [Int16](repeating: 600, count: 160).withUnsafeBytes { Data($0) }
    let silence = Data(count: 320)

    var emitted = Data()
    for _ in 0..<10 { emitted.append(gate.push(speech).emit) }
    var pausedAt = -1
    for i in 0..<320 {
        let res = gate.push(silence)
        emitted.append(res.emit)
        if !gate.active { pausedAt = i; break }
    }
    #expect(pausedAt >= 299 && pausedAt <= 305)
    let beforeResumeBytes = emitted.count
    // Only 10 silent windows (100 ms) after pause, then 4 speech windows (40 ms).
    for _ in 0..<10 { emitted.append(gate.push(silence).emit) }
    for _ in 0..<4 { emitted.append(gate.push(speech).emit) }
    #expect(gate.active)
    // Must emit exactly the 14 new windows (10 silent + 4 speech), zero overlap with pre-pause audio!
    #expect(emitted.count - beforeResumeBytes == 14 * 320)
    #expect(gate.skippedBytes == 0)
}

@Test func finalizationPolicyScalesForLongReplaysAndDisablesSilentEmpty() {
    let shortLive = FinalizationPolicy.live(audioBytes: 32_000)       // 1 s
    #expect(shortLive.allowSilentEmpty)
    #expect(shortLive.stallSeconds >= 5.0)
    #expect(shortLive.maxSeconds >= 15.0)

    let longLive = FinalizationPolicy.live(audioBytes: 1_600_000)     // 50 s
    #expect(!longLive.allowSilentEmpty)
    #expect(longLive.maxSeconds >= 25.0)

    let longReplay = FinalizationPolicy.replay(audioBytes: 1_600_000) // 50 s
    #expect(!longReplay.allowSilentEmpty)
    #expect(longReplay.stallSeconds >= 10.0)
    #expect(longReplay.maxSeconds >= 55.0)
    #expect(FinalizationPolicy.replayDeadlineSeconds(audioBytes: 1_600_000) > longReplay.maxSeconds)
}

@Test func pcmWaveRoundTrips16kMonoAudio() {
    let pcm = Data((0..<6_400).map { UInt8($0 & 0xFF) })
    let wav = PCMWave.encode(pcm16: pcm)
    #expect(wav.count == pcm.count + PCMWave.headerBytes)
    #expect(String(decoding: wav.prefix(4), as: UTF8.self) == "RIFF")
    #expect(PCMWave.decodePCM16(from: wav) == pcm)
}

@Test @MainActor func failedRecordingsSurviveRelaunchAndResolveCleanly() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("computa-failed-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("transcripts.jsonl")
    let history = TranscriptHistory(url: url)
    let pcm = Data(repeating: 0x3C, count: 64_000)

    let failed = try #require(history.addFailed(audio: pcm, durationSeconds: 50.4, reason: "Timed out"))
    #expect(failed.isFailed)
    #expect(failed.preview() == "Failed dictation (50s)")
    let audioURL = try #require(history.audioURL(for: failed))
    #expect(FileManager.default.fileExists(atPath: audioURL.path))
    #expect(try FileManager.default.attributesOfItem(atPath: audioURL.path)[.posixPermissions] as? Int == 0o600)
    #expect(history.loadAudio(for: failed) == pcm)

    // Survives relaunch and preserves failed item alongside normal entries.
    let reopened = TranscriptHistory(url: url)
    #expect(reopened.items == [failed])
    #expect(reopened.loadAudio(for: failed) == pcm)

    // Resolving replaces the entry in place and removes the WAV file.
    let resolved = try #require(reopened.resolveFailed(failed.id, with: "Recovered thoughts."))
    #expect(!resolved.isFailed)
    #expect(resolved.id == failed.id)
    #expect(resolved.text == "Recovered thoughts.")
    #expect(!FileManager.default.fileExists(atPath: audioURL.path))
    #expect(TranscriptHistory(url: url).items == [resolved])

    // Deleting a failed entry also cleans up its WAV file.
    let failed2 = try #require(reopened.addFailed(audio: pcm, durationSeconds: 12.0, reason: "Offline"))
    let audioURL2 = try #require(reopened.audioURL(for: failed2))
    #expect(FileManager.default.fileExists(atPath: audioURL2.path))
    reopened.delete(failed2.id)
    #expect(!FileManager.default.fileExists(atPath: audioURL2.path))

    // Write-ahead pending journal survives relaunch as recoverable, and discardPending cleans up on cancel.
    let pending = try #require(reopened.beginPending(audio: pcm, durationSeconds: 8.0))
    #expect(pending.isPending)
    #expect(reopened.recoverableItems.map(\.id) == [pending.id])
    let afterCrash = TranscriptHistory(url: url)
    #expect(afterCrash.recoverableItems.map(\.id) == [pending.id])
    afterCrash.discardPending(pending.id)
    #expect(afterCrash.recoverableItems.isEmpty)
}

@Test func providerHealthCircuitBreakerOpensAndRecovers() {
    var tracker = ProviderHealthTracker()
    let t0 = Date()
    #expect(tracker.isHealthy(.geminiLive, now: t0))
    tracker.recordFailure(.geminiLive, now: t0)
    #expect(tracker.isHealthy(.geminiLive, now: t0))
    tracker.recordFailure(.geminiLive, now: t0)
    #expect(!tracker.isHealthy(.geminiLive, now: t0.addingTimeInterval(5)))
    #expect(tracker.isHealthy(.geminiLive, now: t0.addingTimeInterval(ProviderHealthTracker.cooldownSeconds + 1)))
    tracker.recordFailure(.geminiLive, now: t0)
    tracker.recordSuccess(.geminiLive, latencyMS: 320)
    #expect(tracker.isHealthy(.geminiLive, now: t0))
}

@Test func routerFastPrimaryDoesNotTouchBackup() async throws {
    let endgameCalled = LockedFlag()
    let router = TranscriptionRouter(
        endgame: { _, _ in endgameCalled.set(); return "Backup text" },
        geminiRest: { _, _ in "Rest text" },
        geminiReplay: { _, _ in "Replay text" }
    )
    let outcome = try await router.transcribe(
        audio: Data(repeating: 1, count: 32_000),
        options: RecognitionOptions(),
        endgameEnabled: true,
        hedgeDelaySeconds: 0.25,
        primaryLive: { "Fast primary text." }
    )
    #expect(outcome.provider == .geminiLive)
    #expect(outcome.text == "Fast primary text.")
    #expect(!outcome.hedged)
    #expect(!endgameCalled.get())
}

@Test func routerRacesEndgameWhenPrimaryLagsAndCancelsPrimary() async throws {
    let primaryCancelled = LockedFlag()
    let router = TranscriptionRouter(
        endgame: { _, _ in
            try await Task.sleep(for: .milliseconds(20))
            return "Endgame won the race."
        },
        geminiRest: { _, _ in "Rest text" },
        geminiReplay: { _, _ in "Replay text" }
    )
    let outcome = try await router.transcribe(
        audio: Data(repeating: 1, count: 64_000),
        options: RecognitionOptions(),
        endgameEnabled: true,
        hedgeDelaySeconds: 0.08,
        primaryLive: {
            try await Task.sleep(for: .seconds(5))
            return "Too slow."
        },
        onCancelPrimary: { primaryCancelled.set() }
    )
    #expect(outcome.provider == .endgame)
    #expect(outcome.text == "Endgame won the race.")
    #expect(outcome.hedged)
    #expect(outcome.fallback)
    #expect(primaryCancelled.get())
}

@Test func routerFailsOverImmediatelyWhenPrimaryErrorsAndCascadesToRest() async throws {
    let router = TranscriptionRouter(
        endgame: { _, _ in throw BackupError.httpStatus(provider: .endgame, status: 503) },
        geminiRest: { _, _ in "Recovered by Gemini REST." },
        geminiReplay: { _, _ in "Replay text" }
    )
    let started = ContinuousClock.now
    let outcome = try await router.transcribe(
        audio: Data(repeating: 1, count: 64_000),
        options: RecognitionOptions(),
        endgameEnabled: true,
        hedgeDelaySeconds: 2.0,   // Must NOT wait 2s when primary fails immediately!
        primaryLive: { throw GeminiError.closed }
    )
    let elapsed = started.duration(to: .now)
    #expect(outcome.provider == .geminiRest)
    #expect(outcome.text == "Recovered by Gemini REST.")
    #expect(elapsed < .seconds(1))
}

@Test func routerSkipsPrimaryAfterConsecutiveFailures() async throws {
    let primaryCalls = LockedCounter()
    let router = TranscriptionRouter(
        endgame: { _, _ in "Endgame direct." },
        geminiRest: { _, _ in "Rest" },
        geminiReplay: { _, _ in "Replay" }
    )
    for _ in 0..<2 {
        _ = try await router.transcribe(
            audio: Data(repeating: 1, count: 32_000),
            options: RecognitionOptions(),
            endgameEnabled: true,
            hedgeDelaySeconds: 1.0,
            primaryLive: {
                primaryCalls.increment()
                throw GeminiError.closed
            }
        )
    }
    #expect(primaryCalls.get() == 2)
    // 3rd call must bypass primary completely while in circuit-breaker cooldown!
    let third = try await router.transcribe(
        audio: Data(repeating: 1, count: 32_000),
        options: RecognitionOptions(),
        endgameEnabled: true,
        hedgeDelaySeconds: 1.0,
        primaryLive: {
            primaryCalls.increment()
            return "Should not be called"
        }
    )
    #expect(third.provider == .endgame)
    #expect(!third.hedged)
    #expect(primaryCalls.get() == 2)
}

@Test func routerRunsCleanlyWithoutEndgameWhenEndgameIsDown() async throws {
    let endgameCalls = LockedCounter()
    let router = TranscriptionRouter(
        endgame: { _, _ in
            endgameCalls.increment()
            throw BackupError.httpStatus(provider: .endgame, status: 503)
        },
        geminiRest: { _, _ in "Cloud REST recovered cleanly." },
        geminiReplay: { _, _ in "Replay text" }
    )
    await router.markEndgameUnavailable()

    // Happy path: fast Gemini Live works with zero Endgame calls.
    let fast = try await router.transcribe(
        audio: Data(repeating: 1, count: 32_000),
        options: RecognitionOptions(),
        endgameEnabled: true,
        hedgeDelaySeconds: 0.05,
        cloudHedgeDelaySeconds: 0.25,
        primaryLive: { "Direct cloud success." }
    )
    #expect(fast.provider == .geminiLive)
    #expect(!fast.hedged)
    #expect(endgameCalls.get() == 0)

    // Lagging primary with Endgame down: races Gemini REST instead, still zero Endgame calls!
    let lagged = try await router.transcribe(
        audio: Data(repeating: 1, count: 64_000),
        options: RecognitionOptions(),
        endgameEnabled: true,
        hedgeDelaySeconds: 0.05,
        cloudHedgeDelaySeconds: 0.05,
        primaryLive: {
            try await Task.sleep(for: .seconds(5))
            return "Too slow"
        }
    )
    #expect(lagged.provider == .geminiRest)
    #expect(lagged.hedged)
    #expect(endgameCalls.get() == 0)
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.lock(); value += 1; lock.unlock() }
    func get() -> Int { lock.lock(); defer { lock.unlock() }; return value }
}
