import Foundation
import NaturalLanguage
import CoreGraphics
import Security
import os

private let netLog = Logger(subsystem: "dev.computa.app", category: "Network")

/// Debug trace to stderr: message types and sizes, never audio.
func trace(_ message: @autoclosure () -> String) {
    // Do not persist raw provider messages, transcripts, or token-bearing errors.
}

private final class KeyCache: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    func get() -> String? { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ key: String?) { lock.lock(); defer { lock.unlock() }; value = key }
}

enum GeminiCredentials {
    private static let cache = KeyCache()
    static func invalidateCache() { cache.set(nil) }
    static func key() throws -> String {
        if let cached = cache.get() { return cached }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "dev.computa.gemini", kSecAttrAccount as String: "api-key", kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, let key = String(data: data, encoding: .utf8) else { throw GeminiError.credentials }
        cache.set(key)
        return key
    }
}
enum GeminiError: LocalizedError {
    case credentials, token(Int), protocolFailure, timeout, closed
    var errorDescription: String? {
        switch self {
        case .credentials: "Gemini key unavailable in Keychain. Run the key import script."
        case .token(let status): "Gemini token request failed (HTTP \(status))."
        case .protocolFailure: "Gemini session failed or returned an unexpected response."
        case .timeout: "Gemini did not finish before the timeout."
        case .closed: "Gemini session closed before use."
        }
    }
}

enum DictationLanguage: String, Sendable {
    case english, automatic

    var transcriptionConfig: [String: [String]] {
        self == .english ? ["languageCodes": ["en-US"]] : [:]
    }

    func accepts(_ text: String) -> Bool {
        guard self == .english else { return true }
        // Reject the whole result, including mixed-script guesses, before it can be saved or pasted.
        guard text.contains(where: { $0.isLetter || $0.isASCII && $0.isNumber }) else { return false }
        if text.range(of: #"[\p{L}&&[^\p{Latin}]]"#, options: .regularExpression) != nil { return false }
        // Short commands, names and acronyms are often ambiguous. Only reject a confident alternative.
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let language = recognizer.dominantLanguage, language != .english else { return true }
        return (recognizer.languageHypotheses(withMaximum: 1)[language] ?? 0) < 0.85
    }
}

/// Only explicitly configured recognition hints go to Gemini. Local replacements stay on the Mac.
struct RecognitionOptions: Equatable, Sendable {
    var language: DictationLanguage = .english
    var hints: [String] = []
    var cleanup: Bool = false

    static func parseHints(_ raw: String) -> [String] {
        var seen = Set<String>()
        return raw.split(separator: ",").compactMap { part -> String? in
            guard let term = Transcript.cleaned(String(part)), seen.insert(term.lowercased()).inserted else { return nil }
            return term
        }
    }

    var transcriptionConfig: [String: Any] {
        var config: [String: Any] = language.transcriptionConfig
        if !hints.isEmpty { config["customVocabulary"] = hints }
        // SMART uses the same activityStart/activityEnd pair to clean the whole utterance.
        if cleanup { config["mode"] = "SMART" }
        return config
    }
}

/// A silent turn can end with ACTIVITY_END but no text or generationComplete.
struct SpeechResponse {
    private(set) var sawText = false
    private(set) var ended = false
    var awaitingFirstWordAfterEnd: Bool { ended && !sawText }

    mutating func observe(_ message: [String: Any]) {
        if let activity = message["voiceActivity"] as? [String: Any], activity["type"] as? String == "ACTIVITY_END" {
            ended = true
        }
        guard !sawText, let content = message["serverContent"] as? [String: Any] else { return }
        for key in ["inputTranscription", "interimInputTranscription"] {
            if let segment = content[key] as? [String: Any], let text = segment["text"] as? String,
               Transcript.cleaned(text) != nil {
                sawText = true
                break
            }
        }
    }
}

/// Timeout policy for finalizing a transcription session after `activityEnd`.
/// Replay bursts can stream interim updates for 10-30+ seconds on long recordings, so finalization
/// must reset its stall timer on server progress while still enforcing a hard upper bound.
struct FinalizationPolicy: Equatable, Sendable {
    let stallSeconds: TimeInterval
    let maxSeconds: TimeInterval
    let allowSilentEmpty: Bool

    static func live(audioBytes: Int) -> Self {
        let audioSeconds = Double(audioBytes) / 32_000.0
        return Self(
            stallSeconds: 6.0,
            maxSeconds: min(30.0, max(15.0, audioSeconds * 0.35 + 10.0)),
            allowSilentEmpty: audioSeconds < 2.5
        )
    }

    static func replay(audioBytes: Int) -> Self {
        let audioSeconds = Double(audioBytes) / 32_000.0
        return Self(
            stallSeconds: 10.0,
            maxSeconds: min(90.0, max(25.0, audioSeconds * 0.9 + 15.0)),
            allowSilentEmpty: false
        )
    }

    /// Outer deadline for the entire replay (connect + upload + finalize).
    static func replayDeadlineSeconds(audioBytes: Int) -> TimeInterval {
        let policy = replay(audioBytes: audioBytes)
        let uploadAllowance = min(20.0, max(8.0, Double(audioBytes) / 160_000.0 + 6.0))
        return policy.maxSeconds + uploadAllowance
    }
}

/// One Live session = one dictation. `connect()` does the slow part (token, TLS, setup) and can run
/// ahead of time; `begin()` marks the start of speech. A warmed session that the server closes
/// reports `state == .dead` so the caller can replace it instead of streaming into a dead socket.
actor GeminiTranscriber: StreamingTranscriber {
    nonisolated let options: RecognitionOptions
    private var allowSilentEmpty: Bool
    init(options: RecognitionOptions = .init(), allowSilentEmpty: Bool = true) {
        self.options = options
        self.allowSilentEmpty = allowSilentEmpty
    }

    static let tokenEndpoint = URL(string: "https://generativelanguage.googleapis.com/v1beta/auth_tokens")!
    static let socketEndpoint = URL(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContentConstrained")!
    static let sampleRate = 16_000
    private var socket: URLSessionWebSocketTask?
    private var reader: Task<String, Error>?
    private var speechResponse = SpeechResponse()
    private var silenceExpired = false
    private var finishTimedOut = false
    private var lastServerActivity = ContinuousClock.now
    enum State: Sendable { case connecting, ready, dead }
    private(set) var state = State.connecting
    nonisolated let createdAt = Date()

    func connect() async throws {
        do { try await open() } catch { state = .dead; throw error }
    }
    private func open() async throws {
        var request = URLRequest(url: Self.tokenEndpoint)
        request.httpMethod = "POST"; request.timeoutInterval = 15
        request.setValue(try GeminiCredentials.key(), forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // The default window to *start* a session with a fresh token is short; this token is used immediately.
        request.httpBody = try JSONSerialization.data(withJSONObject: ["uses": 1])
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            if status == 401 || status == 403 { GeminiCredentials.invalidateCache() }
            throw GeminiError.token(status)
        }
        struct Token: Decodable { let name: String }
        let token = try JSONDecoder().decode(Token.self, from: data)
        var components = URLComponents(url: Self.socketEndpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "access_token", value: token.name)]
        let socket = URLSession.shared.webSocketTask(with: URLRequest(url: components.url!))
        self.socket = socket; socket.resume()
        let setupTimeout = Task { try await Task.sleep(for: .seconds(15)); socket.cancel(with: .goingAway, reason: nil) }
        defer { setupTimeout.cancel() }
        try await write(["setup": ["model": "models/gemini-3.5-transcribe-live", "generationConfig": ["responseModalities": ["TEXT"]], "inputAudioTranscription": options.transcriptionConfig, "realtimeInputConfig": ["automaticActivityDetection": ["disabled": true]]]])
        let reply = try await Self.read(socket)
        trace("setup reply \(Self.describe(reply))")
        guard reply["setupComplete"] != nil else { throw GeminiError.protocolFailure }
        state = .ready
        lastServerActivity = .now
        // Read from the start so a server close or goAway while idle marks the session dead.
        reader = Task {
            do {
                var transcript = ""
                var silenceTimer: Task<Void, Never>?
                defer { silenceTimer?.cancel() }
                while !Task.isCancelled {
                    let message = try await Self.read(socket)
                    self.noteServerActivity()
                    trace("recv \(Self.describe(message))")
                    if message["error"] != nil {
                        netLog.error("Gemini Live returned server error payload")
                        throw GeminiError.closed
                    }
                    if message["goAway"] != nil {
                        netLog.notice("Gemini Live sent goAway")
                        throw GeminiError.closed
                    }
                    speechResponse.observe(message)
                    if self.allowSilentEmpty, speechResponse.awaitingFirstWordAfterEnd, silenceTimer == nil {
                        // Give a delayed first word time to arrive. An acknowledged empty turn on a
                        // short live utterance is a successful empty result, not a replay trigger.
                        silenceTimer = Task {
                            do { try await Task.sleep(for: .milliseconds(2000)) } catch { return }
                            guard self.allowSilentEmpty, self.speechResponse.awaitingFirstWordAfterEnd else { return }
                            self.silenceExpired = true
                            socket.cancel(with: .goingAway, reason: nil)
                        }
                    }
                    guard let content = message["serverContent"] as? [String: Any] else { continue }
                    if let input = content["inputTranscription"] as? [String: Any], let text = input["text"] as? String { transcript += text }
                    if content["turnComplete"] as? Bool == true || content["generationComplete"] as? Bool == true { return transcript }
                }
                throw CancellationError()
            } catch {
                self.markDead()
                if silenceExpired { return "" }
                if finishTimedOut { throw GeminiError.timeout }
                throw error
            }
        }
    }
    private func noteServerActivity() { lastServerActivity = .now }
    private func markDead() { state = .dead }
    func begin() async throws {
        trace("begin (state \(state))")
        guard state == .ready else { throw GeminiError.closed }
        try await write(["realtimeInput": ["activityStart": [:]]])
    }
    private static func describe(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object), var text = String(data: data, encoding: .utf8) else { return "?" }
        if text.count > 400 { text = String(text.prefix(400)) + "…" }
        return text
    }
    private static func read(_ socket: URLSessionWebSocketTask) async throws -> [String: Any] {
        let data: Data
        switch try await socket.receive() {
        case .data(let value): data = value
        case .string(let value): data = Data(value.utf8)
        @unknown default: throw GeminiError.protocolFailure
        }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw GeminiError.protocolFailure }
        return object
    }
    private func write(_ object: [String: Any]) async throws {
        guard let socket else { throw GeminiError.protocolFailure }
        let data = try JSONSerialization.data(withJSONObject: object)
        try await socket.send(.string(String(decoding: data, as: UTF8.self)))
    }
    func send(pcm: Data) async throws {
        guard !pcm.isEmpty else { return }
        try await write(["realtimeInput": ["audio": ["data": pcm.base64EncodedString(), "mimeType": "audio/pcm;rate=\(Self.sampleRate)"]]])
    }
    func finish() async throws -> Final {
        try await finish(policy: FinalizationPolicy(stallSeconds: 6.0, maxSeconds: 20.0, allowSilentEmpty: allowSilentEmpty))
    }
    func finish(policy: FinalizationPolicy) async throws -> Final {
        guard let socket, let reader else { throw GeminiError.protocolFailure }
        guard state == .ready else { throw GeminiError.closed }
        allowSilentEmpty = policy.allowSilentEmpty
        let started = ContinuousClock.now
        lastServerActivity = started
        let stallDuration = Duration.seconds(policy.stallSeconds)
        let maxDuration = Duration.seconds(policy.maxSeconds)
        // Watchdog resets on server progress (interim updates) while enforcing a hard cap.
        let timeout = Task {
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(250))
                let now = ContinuousClock.now
                let stalled = (now - self.lastServerActivity) >= stallDuration
                let expired = (now - started) >= maxDuration
                if stalled || expired {
                    netLog.error("Gemini finish timed out (stalled=\(stalled), expired=\(expired), stallLimit=\(policy.stallSeconds, format: .fixed(precision: 1))s, maxLimit=\(policy.maxSeconds, format: .fixed(precision: 1))s)")
                    self.finishTimedOut = true
                    socket.cancel(with: .goingAway, reason: nil)
                    return
                }
            }
        }
        defer { timeout.cancel(); socket.cancel(with: .normalClosure, reason: nil); state = .dead }
        trace("activityEnd sent")
        try await write(["realtimeInput": ["activityEnd": [:]]])
        return Final(text: try await reader.value)
    }
    func cancel() { reader?.cancel(); socket?.cancel(with: .goingAway, reason: nil); reader = nil; socket = nil; state = .dead }
}

/// Keeps one connected session ready so a keypress never waits for token + TLS + setup.
/// The idle session is replaced before the server's 60 s idle cutoff, after wake, and when it dies,
/// and pauses automatically when the Mac sleeps, locks, or sits idle.
@MainActor final class GeminiWarmPool {
    private var next: (session: GeminiTranscriber, ready: Task<Void, Error>)?
    private let connect: @MainActor (GeminiTranscriber) async throws -> Void

    init(connect: @escaping @MainActor (GeminiTranscriber) async throws -> Void = { try await $0.connect() }) {
        self.connect = connect
    }

    var options = RecognitionOptions() {
        didSet {
            if oldValue != options, next != nil { warm() }
        }
    }

    private var refresher: Task<Void, Never>?
    private var suspended = false
    private var consecutiveFailures = 0
    private var nextRetryAt = Date.distantPast
    /// Google closes an idle Live session 60 s after setup (measured 2026-11-14: "Socket is not connected"
    /// at +60.0 s every time), so the idle session is replaced well before that.
    static let maxAge: TimeInterval = 45
    nonisolated static let idlePauseSeconds: TimeInterval = 300

    nonisolated static func retryDelay(failures: Int) -> TimeInterval {
        guard failures > 0 else { return 0 }
        return min(60, 5 * pow(2.0, Double(failures - 1)))
    }

    nonisolated static func shouldWarm(suspended: Bool, idleSeconds: TimeInterval, now: Date, nextRetryAt: Date) -> Bool {
        !suspended && idleSeconds < idlePauseSeconds && now >= nextRetryAt
    }

    private static func userIdleSeconds() -> TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    func start() {
        refresher?.cancel()
        warm()
        refresher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                await self?.refreshIfNeeded()
            }
        }
    }

    func setSuspended(_ value: Bool) {
        guard suspended != value else { return }
        suspended = value
        if value {
            if let old = next {
                old.ready.cancel()
                Task { await old.session.cancel() }
                next = nil
            }
            netLog.notice("Paused warm session pool")
        } else {
            consecutiveFailures = 0
            nextRetryAt = .distantPast
            warm()
            netLog.notice("Resumed warm session pool")
        }
    }

    private func warm() {
        guard !suspended else { return }
        if let old = next {
            old.ready.cancel()
            Task { await old.session.cancel() }
        }
        next = makeSession()
    }

    private func makeSession(for requested: RecognitionOptions? = nil) -> (session: GeminiTranscriber, ready: Task<Void, Error>) {
        let session = GeminiTranscriber(options: requested ?? options)
        let ready = Task { [weak self, connect] in
            do {
                try await connect(session)
                self?.noteWarmSuccess()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                self?.noteWarmFailure(error)
                throw error
            }
        }
        return (session, ready)
    }

    private func noteWarmSuccess() {
        consecutiveFailures = 0
        nextRetryAt = .distantPast
    }

    private func noteWarmFailure(_ error: Error) {
        consecutiveFailures += 1
        let delay = Self.retryDelay(failures: consecutiveFailures)
        nextRetryAt = Date().addingTimeInterval(delay)
        netLog.notice("Warm session connect failed (\(String(describing: error), privacy: .public)); next retry in \(Int(delay)) s")
    }

    private func refreshIfNeeded() async {
        let idle = Self.userIdleSeconds()
        guard Self.shouldWarm(suspended: suspended, idleSeconds: idle, now: Date(), nextRetryAt: nextRetryAt) else {
            if (suspended || idle >= Self.idlePauseSeconds), let current = next {
                let state = await current.session.state
                if next?.session === current.session, state == .dead || Date().timeIntervalSince(current.session.createdAt) > Self.maxAge {
                    next = nil
                    current.ready.cancel()
                    await current.session.cancel()
                }
            }
            return
        }
        guard let next else { return warm() }
        let state = await next.session.state
        guard self.next?.session === next.session else { return }
        if state == .dead || Date().timeIntervalSince(next.session.createdAt) > Self.maxAge { warm() }
    }

    /// Hands out the idle session (still connecting is fine: audio queues behind `ready`) and warms a replacement.
    /// `wasWarm` reports whether it was already connected at the keypress.
    func take(for requested: RecognitionOptions? = nil) async -> (session: GeminiTranscriber, ready: Task<Void, Error>, wasWarm: Bool) {
        consecutiveFailures = 0
        nextRetryAt = .distantPast
        // Claim the session before yielding. Sleep, lock and other callers can only touch its replacement.
        let mode = requested ?? options
        let current: (session: GeminiTranscriber, ready: Task<Void, Error>)
        if mode == options {
            current = next ?? makeSession()
            next = nil
            warm()
        } else {
            current = makeSession(for: mode)
        }
        let state = await current.session.state
        if state == .dead || Date().timeIntervalSince(current.session.createdAt) > Self.maxAge {
            current.ready.cancel()
            await current.session.cancel()
            let replacement = makeSession(for: mode)
            return (replacement.session, replacement.ready, false)
        }
        return (current.session, current.ready, state == .ready)
    }
}
